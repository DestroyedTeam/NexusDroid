# Open-Source Signing & Supply-Chain Verification Policy

Nexus Droid is an open-source project and does **not** require maintainers to purchase a paid Apple Developer Program membership (`$99/year`) to build, sign, distribute, and verify macOS releases.

This policy aligns with [`DestroyedTeam/NemessixPaste`](https://github.com/DestroyedTeam/NemessixPaste) (`OpenSourceSigningPolicy.md`) and modern GitHub Sigstore/SLSA provenance tooling, while preserving Nexus Droid's stricter **inside-out code signing** discipline (signing embedded binaries first and outer bundles last, never relying on Apple's deprecated `codesign --deep` shortcut).

---

## 1. Three-Layer Cryptographic Supply-Chain Integrity

Every official GitHub Release ships with three independent verification layers:

1. **Release-Wide SHA-256 Checksums (`SHA256SUMS.txt`)**
   - Covers every downloadable release artifact: `.zip`, `.dmg`, standalone CLI `.tar.gz`, and `PROVENANCE.json`.
   - Verify locally before unpacking or running:
     ```bash
     shasum -a 256 -c SHA256SUMS.txt
     ```
2. **Immutable Build Manifest (`PROVENANCE.json`)**
   - Emitted directly from the signed on-disk bundle bytes in `scripts/build-and-install.sh` (and embedded as metadata inside `Contents/Resources/PROVENANCE.json` prior to outer bundle sealing).
   - Truthfully binds:
     - `version`, `build`, `arch` (`arm64`), `built_at_utc`
     - `git_commit`, `git_dirty` (`false` on clean CI builds), `git_commit_source`
     - `signing_identity`, `signing_mode` (`"ad-hoc"`, `"developer-id"`, or `"local-development"`), `hardened_runtime` (`false` / `true`), `notarized` (`false` / `true`)
     - SHA-256 digests of the signed main GUI executable and embedded `nexus-droid` CLI binary
3. **GitHub Artifact Build Provenance Attestations (SLSA v1.0 / Sigstore OIDC)**
   - Emitted in `.github/workflows/release.yml` via `actions/attest-build-provenance@v2` using GitHub's ephemeral OIDC identity (zero stored private keys, zero paid accounts).
   - Any user can cryptographically verify that a downloaded `.zip`, `.dmg`, CLI `.tar.gz`, `PROVENANCE.json`, or `SHA256SUMS.txt` was built directly from this repository's exact source commit on GitHub Actions:
     ```bash
     gh attestation verify Nexus-Droid-v0.1.3-arm64-macos.zip \
       --repo DestroyedTeam/NexusDroid
     ```

---

## 2. macOS Signing Standards

| Mode | Trigger | Technical Details | End-User First-Run Notes |
|---|---|---|---|
| **Zero-Cost Open-Source Default (`ad-hoc`)** | Default CI release when no paid Apple secrets are configured | Inside-out ad-hoc signature (`codesign --force --sign "-"`) applied to `nexus-droid` CLI → `NexusDroid` GUI → `Nexus Droid.app`, verified strictly via `codesign --verify --strict --verbose=2`. Required for Apple Silicon execution. `PROVENANCE.json` records `"signing_mode": "ad-hoc"` and `"notarized": false`. | Because ad-hoc builds are not Apple-notarized, macOS Gatekeeper may block browser-downloaded bundles tagged with `com.apple.quarantine`. Install via Homebrew (`--no-quarantine`), run the verified `scripts/install.sh` installer, or verify SHA-256 / SLSA attestation first and clear quarantine only on the installed app: `xattr -dr com.apple.quarantine "/Applications/Nexus Droid.app"`. |
| **Optional Paid Upgrade (`developer-id`)** | Only when repository Secrets (`APPLE_CERT_P12_BASE64`, `APPLE_CERT_PASSWORD`, `APPLE_SIGNING_IDENTITY`, and optional `APPLE_ID` / `APPLE_TEAM_ID` / `APPLE_APP_SPECIFIC_PASSWORD`) are configured | Inside-out Developer ID Application signature with Hardened Runtime (`--options runtime`), plus optional `xcrun notarytool submit --wait` and `xcrun stapler staple`. `PROVENANCE.json` records `"signing_mode": "developer-id"` and `"notarized": true` only after `stapler validate` succeeds. | Passes macOS Gatekeeper directly without clearing quarantine. Never required for open-source contributors or releases. |
| **Local Maintainer Build (`local-development`)** | Local macOS build with a personal / `Local Development` keychain identity | Inside-out signing with the local identity; `--release-sign` fails closed if only ad-hoc `"-"` is available. | Intended for local development and testing on the maintainer's own Mac. |

---

## 3. Hard Security Guardrails

1. **Truthful Declaration — Zero Misrepresentation**: `PROVENANCE.json`, GitHub Release Notes, Homebrew Cask `caveats`, DMG `First-Run-Guide.txt`, and documentation MUST always truthfully declare `signing_mode` and `notarized`. Ad-hoc signatures and SHA-256 checksums are never misrepresented as Apple Notarization.
2. **Verify Before Clearing Quarantine**: Neither `scripts/install.sh` nor user instructions may blindly clear `com.apple.quarantine` on untrusted downloads or broad directories (such as `~/Downloads` or `/Applications`). Quarantine removal is permitted **only** after SHA-256 checksum verification and `codesign --verify --strict` succeed, and **only** targeting the exact installed `Nexus Droid.app` path.
3. **Zero Committed Secrets & Strict Hygiene**: Signing certificates (`.p12`), passwords, and tokens must never be committed to Git (enforced by `.github/workflows/ci.yml` Secret & Binary Hygiene Scan). Ephemeral CI keychains are always purged in an `if: always()` step.
4. **Inside-Out Signing Only**: All bundle assembly uses `scripts/build-and-install.sh` inside-out signing (`nexus-droid` CLI → `NexusDroid` GUI → `Nexus Droid.app`) with strict verification, avoiding deprecated `--deep` signing.
