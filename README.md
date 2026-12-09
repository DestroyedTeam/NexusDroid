# Nexus Droid

A native macOS (Apple Silicon `arm64`) Android emulator workstation powered by official Google **Android Virtual Device (AVD)** — designed as a clean, zero-bloat replacement for third-party Android emulators with built-in multi-instance orchestration, 134 real phone hardware profiles across 19 brands, custom instance naming & brand icons, device identity spoofing, Magisk/Zygisk root tooling, per-instance residential proxy/VPN isolation, floating per-emulator companion controls, native macOS keyboard/shortcut passthrough, and Mac ↔ Android clipboard sync.

---

## Requirements

- **macOS 15 (Sequoia) or newer** on **Apple Silicon (`arm64`)**
- Android SDK (`platform-tools`, `emulator`, `cmdline-tools`) & Java 17+ runtime *(zero-Android-Studio automatic bootstrap is planned for `v0.2.0`; see [`docs/V0_2_0_BOOTSTRAP_AND_DISTRIBUTION.md`](docs/V0_2_0_BOOTSTRAP_AND_DISTRIBUTION.md))*

---

## Installation

Nexus Droid is distributed under our zero-cost **[Open-Source Signing & Supply-Chain Verification Policy](docs/OpenSourceSigningPolicy.md)** (inside-out ad-hoc signature + `SHA256SUMS.txt` + `PROVENANCE.json` + GitHub SLSA v1.0 / Sigstore OIDC Attestation — no paid Apple notarization required).

### Option 1: Homebrew Cask (Recommended)

Installs `/Applications/Nexus Droid.app` and links the `nexus-droid` CLI into your `PATH`:

```bash
brew install --cask destroyedteam/tap/nexus-droid --no-quarantine
```

### Option 2: Verified One-Click Install Script

Downloads the signed release archive and `SHA256SUMS.txt` into a private `0700` temp directory, **strictly verifies SHA-256 and `codesign --verify --strict` before touching `/Applications`**, atomically swaps `/Applications/Nexus Droid.app`, clears quarantine only on that verified app bundle, and symlinks `~/.local/bin/nexus-droid`:

```bash
curl -fsSL https://raw.githubusercontent.com/DestroyedTeam/NexusDroid/main/scripts/install.sh | bash
```

To pin a specific release tag and also verify the SLSA v1.0 GitHub attestation (requires `gh` CLI):

```bash
curl -fsSL https://raw.githubusercontent.com/DestroyedTeam/NexusDroid/v0.1.3/scripts/install.sh \
  | bash -s -- --version v0.1.3 --verify-attestation
```

### Option 3: Manual `.dmg` / `.zip` Download

1. Download `Nexus-Droid-vX.Y.Z-arm64-macos.dmg` (or `.zip`) and `SHA256SUMS.txt` from [GitHub Releases](https://github.com/DestroyedTeam/NexusDroid/releases).
2. Verify integrity & build provenance before opening:
   ```bash
   shasum -a 256 -c SHA256SUMS.txt --ignore-missing
   gh attestation verify Nexus-Droid-vX.Y.Z-arm64-macos.dmg --repo DestroyedTeam/NexusDroid
   ```
3. Drag `Nexus Droid.app` into `/Applications`.
4. **First-Launch Gatekeeper Guide (EN / 中文)**:
   - **English**: Because open-source releases default to an ad-hoc signature (not Apple-notarized), macOS may display *"Nexus Droid is damaged / cannot verify developer"* on first launch after a browser download. Once you have verified `SHA256SUMS.txt` or `gh attestation verify` above, clear the quarantine attribute on the installed app only:
     ```bash
     xattr -dr com.apple.quarantine "/Applications/Nexus Droid.app"
     ```
   - **中文**：本开源项目默认采用零成本 ad-hoc 内部逐层签名 + SLSA 溯源证明（非付费 Apple 公证）。若通过浏览器下载 `.dmg`/`.zip` 拖入 `/Applications` 后首次打开遇到 macOS 提示“已损坏”或“无法验证开发者”，请先核验 `SHA256SUMS.txt` / `gh attestation verify`，再仅对已安装 App 放行：
     ```bash
     xattr -dr com.apple.quarantine "/Applications/Nexus Droid.app"
     ```

---

## Supply-Chain Verification

Every official release publishes:

- `SHA256SUMS.txt` — SHA-256 digests for `.zip`, `.dmg`, CLI `.tar.gz`, and `PROVENANCE.json`
- `PROVENANCE.json` — exact Git commit SHA, `git_dirty` flag, `signing_mode` (`ad-hoc` or `developer-id`), `notarized` (`false` or `true`), and signed binary SHA-256 hashes
- **SLSA v1.0 Build Provenance Attestations** via `actions/attest-build-provenance@v2`

Verify any release artifact locally with:

```bash
gh attestation verify Nexus-Droid-vX.Y.Z-arm64-macos.zip \
  --repo DestroyedTeam/NexusDroid
```

---

## Build from Source

Nexus Droid is pure **Swift 6** with **zero external SwiftPM dependencies**.

```bash
swift test
./scripts/build-and-install.sh          # builds, signs inside-out, verifies SHA-256, installs to /Applications
./scripts/build-and-install.sh --no-install  # assembles into dist/ only
```

---

## Documentation

- [`docs/PROJECT_BRIEF.md`](docs/PROJECT_BRIEF.md) — Product vision, environment facts, and engineering notes
- [`docs/OpenSourceSigningPolicy.md`](docs/OpenSourceSigningPolicy.md) — Zero-cost open-source signing & SLSA verification policy
- [`docs/CI_AND_RELEASE.md`](docs/CI_AND_RELEASE.md) — Automated PR-label versioning, CI gates, SLSA attestations, and optional Apple signing Secrets
- [`docs/V0_2_0_BOOTSTRAP_AND_DISTRIBUTION.md`](docs/V0_2_0_BOOTSTRAP_AND_DISTRIBUTION.md) — `v0.2.0` Zero-Android-Studio bare-metal bootstrap & distribution blueprint
