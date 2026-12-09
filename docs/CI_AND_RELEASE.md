# CI, Automated Tagging & Release Pipeline

Nexus Droid uses three GitHub Actions workflows on Apple Silicon (`macos-15`):

| Workflow | File | Trigger | Purpose |
|---|---|---|---|
| **CI** | `.github/workflows/ci.yml` | `push` / `pull_request` on `main` | Fresh-clone build, `swift test --enable-code-coverage`, secret/binary hygiene scan, packaging & `PROVENANCE.json` / `--release-sign` fail-closed verification |
| **Auto Release** | `.github/workflows/auto-release.yml` | `push` to `main` (skips `chore(release):` / `[skip release]`) & `workflow_dispatch` | Reads merged PR labels (or Conventional Commits fallback), bumps version files, pushes annotated `vX.Y.Z` tag, and invokes `release.yml` |
| **Release** | `.github/workflows/release.yml` | Called by `auto-release.yml`, `push: tags: ["v*"]`, or `workflow_dispatch` | Runs `swift test`, signs/notarizes (when Secrets are configured), packages `.zip` / `.dmg` / CLI `.tar.gz` / `PROVENANCE.json` / `SHA256SUMS.txt`, and publishes the GitHub Release |

---

## PR Labels Controlling Automatic Versioning

Apply one of the repository labels below to a PR before merging into `main`:

| PR Label | Effect |
|---|---|
| `skip-release` | Skip version bump, tagging, and Release creation (use for CI/docs/infra PRs) |
| `release:patch` | Bump patch version (`0.1.1` → `0.1.2`) and publish `v0.1.2` |
| `release:minor` | Bump minor version (`0.1.1` → `0.2.0`) and publish `v0.2.0` |
| `release:major` | Bump major version (`0.1.1` → `1.0.0`) and publish `v1.0.0` |

**Governance Labels (informational / audit gate):** `audit:pending`, `audit:pass`, `audit:block`, `draft-feature`.

**Fallback when no release label is set:** `scripts/auto-version.py` inspects the merged commit message using Conventional Commits:
- `BREAKING CHANGE:` or `<type>!:` → `major`
- `feat:` → `minor`
- `fix:` / `perf:` → `patch`
- `ci:` / `docs:` / `chore:` / `test:` / `style:` / `refactor:` / `build:` → `skip`

---

## Optional Repository Secrets (Apple Signing & Notarization)

The Release workflow works out of the box with **zero Secrets configured** (producing an ad-hoc signed `.app`/`.dmg`/CLI build with honest release notes). Configure the Secrets below under **Settings → Secrets and variables → Actions** to upgrade automatically to Apple Developer ID Hardened Runtime signing and notarization:

| Secret Name | Required For | Description |
|---|---|---|
| `APPLE_CERT_P12_BASE64` | Developer ID signing | Base64-encoded `.p12` Developer ID Application certificate (`base64 -i cert.p12 \| pbcopy`) |
| `APPLE_CERT_PASSWORD` | Developer ID signing | Export password protecting the `.p12` archive |
| `APPLE_SIGNING_IDENTITY` | Developer ID signing | Exact signing identity name or SHA-1 (e.g. `Developer ID Application: Your Team (TEAMID)`) |
| `APPLE_KEYCHAIN_PASSWORD` | Optional | Password for the temporary CI Keychain (auto-generated via `uuidgen` if omitted) |
| `APPLE_ID` | Apple Notarization | Apple ID email enrolled in the Apple Developer Program |
| `APPLE_TEAM_ID` | Apple Notarization | 10-character Apple Developer Team ID |
| `APPLE_APP_SPECIFIC_PASSWORD` | Apple Notarization | App-specific password created at `appleid.apple.com` for `xcrun notarytool` |

> Never commit certificates, `.p12` files, or credentials into Git. All signing materials are decoded into `/tmp` on ephemeral runners and purged in an `if: always()` cleanup step.

---

## Manual Triggers

- **Manual version bump + release**: Actions → **Auto Release** → Run workflow → choose `bump` (`auto`, `patch`, `minor`, `major`) and optional `force=true`.
- **Re-publish an existing tag**: Actions → **Release** → Run workflow → provide `tag` (e.g. `v0.1.1`).
