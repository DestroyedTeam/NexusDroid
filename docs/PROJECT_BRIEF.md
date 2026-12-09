# Nexus Droid — Project Context & Engineering Handoff

## 1. Origin & Product Goal
The user previously hit repeated `错误码 22000（安卓设备进程无响应）` crashes on MuMuPlayer macOS (Apple Silicon) caused by buggy `virtio-balloon` memory reclamation and an outdated MoltenVK/WebView stack. We uninstalled MuMuPlayer and proved that **official Google ARM64 AVD + Magisk Root + Clash Meta fixed residential IP VPN** runs smoothly with genuine Google Play Services, Gmail, YouTube, and real Google Sign-In.

The user now wants a dedicated **native macOS App named `Nexus Droid`** (part of the local `Nexus` app family alongside `Nexus.app`, `Nexus Menu Bar.app`, `Nexus Memory System.app`, and `Nexus Memory Migrate.app`) that wraps Google's official Android SDK / AVD engine with a MuMuPlayer Pro + Genymotion-grade UX.

## 2. Core User Requirements
1. **AVD Engine Under the Hood**: Manage official Android Studio ARM64 AVDs (`avdmanager`, `sdkmanager`, `emulator`, `adb`, Emulator Console/gRPC) cleanly with zero third-party emulator bloat.
2. **Scenario-Driven Creation Wizard ("按用途选配")**:
   - **Lightweight Google / Multi-Account Preset** (default sweet spot): Android 13 (API 33) `google_apis_playstore;arm64-v8a`, 2 vCPU, 3 GB RAM, 720×1600 @ 320dpi, animations off, virtual cameras off.
   - **Packet Capture / Reverse-Engineering Preset**: Android 13 + Magisk Root + Zygisk + LSPosed + System CA certificate injection (Charles / Proxyman / Reqable / mitmproxy) + host proxy routing (`10.0.2.2:<port>`) + optional Frida-server.
   - **Minimal Automation Preset**: Android 11/13, 2 vCPU, 2 GB RAM, 720p, headless option, auto-ADB.
   - **Custom Preset**: Choose Android API version (11–16 via `sdkmanager`), GMS / Google APIs / AOSP flavor, CPU, RAM, disk size, resolution, DPI, FPS cap, GPU mode (`host` Metal / `swiftshader_indirect`).
3. **Device Identity & Spoofing (超越 MuMu 改机)**:
   - Built-in real phone preset library (Samsung S23/S24 Ultra, Pixel 7/8/9, Redmi K60 Ultra, Xiaomi 14, OnePlus 12, region variants).
   - 1-click valid Luhn **IMEI** generator + customizable IMSI, ICCID, phone number, brand, model, MIIT model, serial, Android ID, Wi-Fi/BT MAC, build fingerprint.
   - Support importing existing MuMuPlayer backup JSON (`/Users/vincentadamnemessis/Documents/MooPlayer/vm_profiles_backup.json`) and exporting/restoring per-instance profiles.
   - Persistent per-AVD application via **Magisk `resetprop` (`post-fs-data.d`)** + optional **Zygisk / LSPosed** Java-layer hooks.
4. **Root / Magisk / Zygisk Module Ecosystem**:
   - Built-in `rootAVD` automation (auto-backup `ramdisk.img.orig`, patch per system image, auto-grant Shell permanent `su`).
   - Checkbox module installer: Magisk, Zygisk toggle, LSPosed (Zygisk), Move Certificates / System CA injector, PlayIntegrityFix, Shamiko, Frida-server.
5. **Network, Per-Instance Fixed Residential IP & Packet Capture**:
   - Parse host Clash Party (`~/Library/Application Support/mihomo-party/work/config.yaml`) proxies so each AVD can bind a **dedicated single fixed residential IP node** (Global mode + Clash Meta for Android + `always_on_vpn_app` auto-connect on boot) and show live egress IP/country in the dashboard.
   - 1-click Packet Capture mode (host HTTP/HTTPS proxy + CA cert install into `/system/etc/security/cacerts` on Android 13 or Conscrypt module on Android 14+).
   - Virtual network throttling / radio mode (2G/3G/4G/5G/Wi-Fi).
6. **UX & Developer Toolkit**:
   - **Bidirectional Mac ↔ Android clipboard sync** (including reliable Chinese UTF-8 input/paste).
   - Drag-and-drop APK / XAPK / Split APK installer & shared file transfer.
   - Virtual GPS location (manual lat/lon, GPX, or 1-click match bound IP city: Seoul / Bristol / Austin), battery, sensors, screenshot, screen record, Logcat viewer, 1-click ADB terminal, app manager.
   - Instance lifecycle: batch start/stop, window tiling, clone, multi-snapshot save/rollback, real-time host RSS/CPU monitoring.
   - Companion CLI (`nexus-droid`) for automation & AI agent orchestration.
7. **First Real Dogfooding Milestone**:
   - Use **`Nexus Droid` itself** to provision and verify the user's 2 lightweight Android 13 residential-IP instances (`AVD_KR_Seoul` -> `🇰🇷 UR-KR-SKB-Seoul`, `AVD_UK_Bristol` -> `🇬🇧 UR-UK-Three-Bristol`) with Magisk Root, distinct device identities, Clash Meta Always-on VPN, and verified live Google Sign-In + Gmail + YouTube!

## 3. Verified Local Environment & Critical Engineering Truths
- **Host**: Apple Silicon Mac (M2 Pro, 32 GB RAM, macOS 27.3), Xcode 27.2, Apple Swift 6.4.2, Cargo 1.95.0, Node 26.7.0.
- **Reference Native App Style**: `/Users/vincentadamnemessis/.t3/projects/nexus-menu-bar` (pure Swift 6 / SwiftUI SPM app, packaged to `/Applications/Nexus Menu Bar.app`).
- **Android SDK**: `/Users/vincentadamnemessis/Library/Android/sdk`
  - **JAVA_HOME required** for `sdkmanager` / `avdmanager`: `/Applications/Android Studio.app/Contents/jbr/Contents/Home` (no system JDK).
  - **Already installed ARM64 images**:
    - `system-images;android-33;google_apis_playstore;arm64-v8a` (Rev 9 — freshly installed, pristine backup at `ramdisk.img.orig`!)
    - `system-images;android-36;google_apis_playstore;arm64-v8a` (used by user's untouched `Pixel_9_API_36_Daily` — NEVER modify or delete `Pixel_9_API_36_Daily`!)
- **Staged Non-Repo Assets** (outside Git):
  - `/Users/vincentadamnemessis/Documents/AndroidAVD/staging/avd33_setup/` contains:
    - `cmfa.apk` (Clash Meta for Android `v2.11.37` arm64-v8a)
    - `magisk.apk` (Magisk `26.4`)
    - `rootAVD/` (cloned repo with `Magisk.zip`)
    - `kr/config.yaml` & `uk/config.yaml` (working Clash configs — **DO NOT COMMIT SECRETS TO GIT!**)
  - `/Users/vincentadamnemessis/Documents/MooPlayer/vm_profiles_backup.json` (previous MuMu device profiles: `Redmi K60 Ultra 23078RKD5C / IMEI 355386113615557` and `Samsung Galaxy S23 Ultra SM-S9180 / IMEI 869390048427277`).
- **Battle-Tested Pitfalls Already Solved (MUST Preserve in Nexus Droid)**:
  1. **`hw.ramSize=3072` (NO trailing `M`)**: Android Emulator ignores values with a trailing `M` suffix and silently falls back to ~2.4 GB. Always write pure integer megabytes in `config.ini`.
  2. **Host Clash Party Fake-IP DNS Hijacking**: Plain UDP DNS (`223.5.5.5:53`) inside an AVD gets intercepted by host Mac Clash Party TUN fake-IP (`198.18.x.x`), breaking remote proxy dialing. Inside generated Clash Meta configs, ALWAYS use IP-based DoH (`https://223.5.5.5/dns-query`, `https://1.12.12.12/dns-query`) for `proxy-server-nameserver`.
  3. **InfiniPort Transit Relay Stability**: `ᴮ`-group relays (`f4dbeaed...kunlun-oss.com`) suffered intermittent `EOF`; `ᴬ`-group relays (`a4d1dff4...kunlun-oss.com`) were rock-solid.
  4. **ADB Root Shell Piping**: `adb shell su -c "cmd1; cmd2"` splits `;` on the non-root shell side; always pipe multi-command root scripts to `adb shell su` stdin.
  5. **Clash Meta Room SQLite Injection**: Pull `profiles`, `profiles-wal`, and `profiles-shm` together and run `PRAGMA wal_checkpoint(TRUNCATE); PRAGMA journal_mode=DELETE;` before updating and pushing back.
  6. **Android 13 CA Capture Advantage**: Android 13 still uses `/system/etc/security/cacerts` (simpler than Android 14+ APEX `conscrypt`), making system CA injection via Magisk module straightforward.

## 4. Multi-Session Governance Structure
1. **产品调研与系统架构 Session (`Nexus Droid · 产品调研与技术架构`)**: Produce `docs/PRD.md` & `docs/ARCHITECTURE.md` (competitor deep-dive, SwiftUI UI/UX spec, AVD/gRPC/Console/Magisk/Clash/Clipboard engine design, security/secret hygiene).
2. **主程开发与工程落地 Session (`Nexus Droid · 核心开发与MVP落地`)**: Build the native Swift 6 / SwiftUI app (`Nexus Droid.app`) + `nexus-droid` CLI, unit/integration tests, and dogfood-provision the user's 2 lightweight Android 13 residential-IP AVDs.
3. **常驻独立冷峻终审官 Session (`Nexus Droid 独立冷峻终审官`)**: Read-only independent release gate storing rubrics/artifacts outside Git (`~/.config/nexus-droid-audit/`), delivering verdicts via `audit-report` + T3 `html_render`.
