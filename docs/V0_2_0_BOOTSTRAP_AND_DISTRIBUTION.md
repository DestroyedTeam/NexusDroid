# Nexus Droid v0.2.0 — Zero-Android-Studio 裸机自举与零成本开源 macOS 分发架构方案

> **文档状态**: v0.2.0 Architecture Blueprint（面向跨 Mac 真实开源分发，供主程开发与独立冷峻终审官直接使用）  
> **参考基线**: `SDKLocator.swift` · `SettingsDoctorSheet` · `scripts/build-and-install.sh` · `.github/workflows/ci.yml` · `DestroyedTeam/NemessixPaste` (`doc/en/OpenSourceSigningPolicy.md`) · `DestroyedTeam/homebrew-tap`  
> **仓库坐标**: `https://github.com/DestroyedTeam/NexusDroid` · Tap: `https://github.com/DestroyedTeam/homebrew-tap`

---

## 1. 总体目标与核心原则

在保持 **Swift 6 零外部 SwiftPM 依赖** 优势的前提下，v0.2.0 解决「走向任意一台全新 Apple Silicon Mac 开源分发」的两大最后一公里障碍：
1. **零 Android Studio 裸机自举**：用户无需提前安装 Android Studio、JDK、Android SDK 或任何本地 staging 文件；首次打开 `Nexus Droid.app` 或执行 `nexus-droid bootstrap` 即可一键完成精简运行环境初始化。若宿主机已有 Android Studio / 现有 SDK / 受保护存量 AVD（如 `Pixel_9_API_36_Daily`），**100% 零侵入复用、绝不覆写**。
2. **零成本开源 macOS 分发体系**：无需每年 `$99` Apple Developer 付费公证，完全对齐 `DestroyedTeam/NemessixPaste` 的 `OpenSourceSigningPolicy.md`，以 **inside-out ad-hoc 签名 + `SHA256SUMS.txt` + `PROVENANCE.json` + SLSA v1.0 / Sigstore OIDC Attestation + Homebrew Cask + 校验式一键 `curl` 安装脚本** 建立高可信、可复现的开源分发闭环，并为未来可选接入付费 Apple 证书预留零改动扩展位。

---

## 2. 模块一：Zero-Android-Studio 裸机自举引擎

### 2.1 精简 JRE 21 (`arm64`) 探测优先级与私有目录落点

#### 探测优先级（修改 `SDKLocator.swift:127-145`）
`SDKLocator.detectJavaHome()` 升级为 **6 级确定性探测链**（每一级必须通过 `bin/java` 可执行 + `java -version` 主版本 `>= 17` 校验，避免误命中过旧 JDK 8/11）：
1. 显式环境变量 `JAVA_HOME`（且版本 ≥ 17）
2. **Nexus Droid 私有托管运行时**：`~/Library/Application Support/NexusDroid/runtime/jre/current/Contents/Home`（符号链接指向具体版本目录，如 `temurin-21.0.13.1+2`，支持原子升级与回滚）
3. 已安装的 Android Studio 内置 JBR（`/Applications/Android Studio.app/Contents/jbr/Contents/Home`、`Android Studio Preview.app`）
4. 系统 `/usr/libexec/java_home -v 17+`（动态覆盖 Homebrew OpenJDK、Zulu、Temurin、Corretto 等标准安装路径）
5. 固定兜底路径（`/Library/Java/JavaVirtualMachines/{temurin,zulu}-{21,17}.jdk/Contents/Home`、`/opt/homebrew/opt/openjdk@{21,17}/libexec/openjdk.jdk/Contents/Home`）
6. 若均未命中：`javaHome = nil`，Doctor 报告为 `missingRequiredRuntime`，触发 Bootstrap 自举安装。

> **为什么选 Temurin 21 JRE 而非完整 JDK？** Android `cmdline-tools`（`sdkmanager` / `avdmanager`）仅需 Java 17+ 运行时，无需 `javac`/源码包；实测 Adoptium Temurin 21 macOS `aarch64` JRE 压缩包仅 **~45.7 MB**（完整 JDK 约 190 MB），节省 75% 下载体积。

#### 下载与校验策略（动态 API + 固定版本 SHA-256 兜底）
- **首选（Adoptium Official API v3，实勘已验证）**：
  - 元数据端点：`https://api.adoptium.net/v3/assets/latest/21/hotspot?os=mac&architecture=aarch64&image_type=jre`
  - 强校验域白名单：响应内 `binary.package.link` 的 host 必须属于 `github.com` / `objects.githubusercontent.com` / `release-assets.githubusercontent.com` / `adoptium.net`（HTTPS only），强制校验 `binary.package.checksum`（SHA-256）与 `binary.package.size`；
- **固定版本兜底（Pinned Fallback，API 不可达或离线镜像时启用）**：
  - 写死已核验的 LTS 基线（当前实勘：`jdk-21.0.13.1+2` · `OpenJDK21U-jre_aarch64_mac_hotspot_21.0.13.1_2.tar.gz` · `47,946,379 bytes` · SHA-256 `848feb1906c7de79de4f8391636042193fbd46eff86e26299506c4656f62c260`）；
- **原子落盘流程**：
  1. 下载至 `~/Library/Application Support/NexusDroid/tmp/bootstrap-<UUID>/jre.tar.gz`（支持 `URLSession` 断点续传 `resumeData` + `Task` 取消）；
  2. 流式计算 `CryptoKit.SHA256`，不匹配直接删除临时文件并报错；
  3. 解压至私有暂存目录 → 定位 `<top>/Contents/Home/bin/java` → `xattr -dr com.apple.quarantine` 仅作用于私有 JRE 目录 → 原子移入 `runtime/jre/<release_name>/` 并更新 `runtime/jre/current` 软链；
  4. 执行 `<java>/bin/java -version` 验证退出码 `0` 且主版本 `>= 17`。

---

### 2.2 Google 官方独立 `cmdline-tools` 与 SDK 组件自举

#### 1. `cmdline-tools` 解析与落点（实勘 `repository2-3.xml`）
经实时抓取 `https://dl.google.com/android/repository/repository2-3.xml` 实勘确认：
- Google 已为 Apple Silicon 单独发布 `arm64` 包：匹配 `<remotePackage path="cmdline-tools;latest">` 下 `<host-os>macosx</host-os>` 且 `<host-arch>aarch64</host-arch>` 的 `<archive>`（当前实勘：`commandlinetools-mac_arm64-17093898_latest.zip`，`148,818,148 bytes`，`<checksum type="sha1">5b48dd166df0f8c1fd468a2420f1b763df069a9c</checksum>`）；
- **双保险完整性校验**：
  - 动态模式（从 `dl.google.com` 或用户选择的国内镜像如清华/腾讯云镜像获取 XML 时）：校验下载包 `size` 与 XML 中的 `sha1`（且镜像模式仍以官方 `dl.google.com` 或内嵌清单哈希为准，防止镜像篡改）；
  - 固定兜底模式：内嵌已核验的 `commandlinetools-mac_arm64-17093898_latest.zip` 完整 URL + 预计算 **SHA-256**，XML 不可达时无缝回落；
- **关键目录结构规范（防 `Could not determine SDK root`）**：
  - 官方 zip 解压顶层为 `cmdline-tools/`；必须写入临时目录后原子迁入目标 SDK 根的 **`<sdkRoot>/cmdline-tools/latest/`**（默认 `~/Library/Android/sdk/cmdline-tools/latest/`）；
  - **非侵入复用规则**：若 `<sdkRoot>/cmdline-tools/latest/bin/sdkmanager` 已存在且可执行，直接跳过下载（绝不覆盖用户 Android Studio 已安装的 SDK 工具链！）。

#### 2. `sdkmanager` 自动化装配流水线
1. **自动接受许可**：向 `sdkmanager --sdk_root=<sdkRoot> --licenses` 标准输入持续写入 `y\n`（带 `JAVA_HOME` + `SKIP_JDK_VERSION_CHECK=1` 注入），校验 `<sdkRoot>/licenses/android-sdk-license` 落盘；
2. **核心必选包**（按需补齐，已存在则跳过）：
   - `platform-tools`（提供 `adb`）
   - `emulator`（提供 Apple Silicon HVF `qemu-system-aarch64`）
3. **可选默认系统镜像**（在向导中默认勾选但允许跳过，适配低磁盘或已有镜像用户）：
   - `system-images;android-33;google_apis_playstore;arm64-v8a`（Nexus Droid 默认轻量甜点镜像，约 1.4 GB 下载 / 3.5 GB 展开，下载前强制检查目标磁盘剩余空间 `≥ 8 GB`）；
4. **代理、国内镜像与断点容错**：
   - **代理自动感知与显式覆盖**：支持按序自动读取 ① 用户在向导输入的代理 → ② `HTTPS_PROXY` / `ALL_PROXY` → ③ macOS 系统代理 (`SCDynamicStoreCopyProxies`) → ④ 探测本机 Clash 常见混合端口（仅作 UI 推荐填值，不静默劫持）；向 `sdkmanager` 注入 `--proxy=http --proxy_host=<h> --proxy_port=<p>`（SOCKS 代理通过 `JAVA_OPTS="-DsocksProxyHost=... -DsocksProxyPort=..."` 传递）；
   - **国内镜像支持**：提供「Google 官方（默认）」与「可选社区镜像（仅作下载源，仍强制校验官方哈希）」切换开关；
   - **进度回报、取消与失败清理**：
     - 实时解析 `URLSessionDownloadDelegate` 字节进度与 `sdkmanager` stdout 百分比（`[===   ] 42%`），以 `AsyncThrowingStream<BootstrapProgress>` 推送给 GUI 进度条与 CLI TTY 进度输出；
     - 支持随时取消（`SIGTERM` → `SIGKILL` 终止子进程组），并在 `defer` 中彻底删除未完成的 `tmp/bootstrap-<UUID>/` 与 `.partial` 文件；**绝不残留半截 `cmdline-tools/latest` 目录或损坏的 `ramdisk.img`**。

---

### 2.3 摆脱 `~/Documents/AndroidAVD/staging/`：按需资产管理器 (`AssetBootstrapEngine`)

现状核查（`SDKLocator.swift:62-80`）显示代码已优先读取 `~/Library/Application Support/NexusDroid/assets/`，仅在缺失时回落 `stagingAssetsDir`。v0.2.0 新增 **`AssetBootstrapEngine`**，将全部第三方 Android 工具升级为 **「公开上游按需下载 + 硬编码 SHA-256 白名单校验」**：

| 资产 ID | 用途与触发时机 | 公开上游来源（固定版本，禁漂移 `latest`） | 本地落点 (`appSupportDir/assets/`) | 校验机制 |
|---|---|---|---|---|
| `magisk` | Root 启用时按需拉取 | `topjohnwu/Magisk` GitHub Release（固定已验证兼容 API 33–36 的版本，如 `v28.1` 或 `v26.4` APK；注：Magisk APK 即合规 `Magisk.zip`） | `assets/magisk.apk` | HTTPS + 硬编码 **SHA-256** 白名单 |
| `rootAVD` | Root 启用时按需拉取 | `newbit/rootAVD` 固定 Commit Archive（`.tar.gz`/`.zip`，绝不拉浮动 `master`） | `assets/rootAVD/`（自动将已校验 `magisk.apk` 复制为 `Magisk.zip`） | HTTPS + 硬编码 **SHA-256** + 关键脚本存在性校验 |
| `cmfa` | 固定家宽 VPN 启用时按需拉取 | `MetaCubeX/ClashMetaForAndroid` GitHub Release `cmfa-2.11.37-meta-arm64-v8a-release.apk` | `assets/cmfa.apk` | HTTPS + 硬编码 **SHA-256** + `aapt`/包名元数据核验 |
| `adbkeyboard` | 开启 CJK 中文直输兜底时按需拉取 | `senzhk/ADBKeyBoard` 固定 Release APK | `assets/adbkeyboard.apk` | HTTPS + 硬编码 **SHA-256** |

- **Manifest 结构**：内置静态 Swift 清单 `BuiltInAssetCatalog`（含 `id`, `version`, `primaryURL`, `mirrorURLs`, `expectedSHA256`, `expectedSizeBytes`, `licenseName`）；
- **安全与兼容规则**：
  - 无论走官方 URL 还是用户自选 GitHub 加速镜像，**最终字节流必须 100% 匹配硬编码 `expectedSHA256`**，任何偏差硬拒绝并删临时文件；
  - 保留「导入本地离线资产（仍展示计算出的 SHA-256）」高级入口与既有 `stagingAssetsDir` 只读回落（仅当用户本机已存在时），确保老用户零破坏、新用户 100% 开箱即用；
  - 新增 `assets/manifest.lock.json` 记录已安装资产版本、来源 URL 与校验时间，支持 Doctor 面板一键检查完整性与重新校验。

---

### 2.4 GUI 引导向导与 CLI `bootstrap` / `doctor --fix` 状态机

#### 统一有限状态机 (`BootstrapCoordinatorActor`)
GUI 引导页与 CLI 共享同一个 `BootstrapCoordinatorActor`（100% Desktop ↔ CLI 对等）：

```mermaid
stateDiagram-v2
    [*] --> auditing : 启动自检 / doctor
    auditing --> ready : JRE + SDK 核心齐备 (零侵入复用)
    auditing --> needsBootstrap : 缺失 JRE 或 SDK 核心
    needsBootstrap --> planning : 展示缺失项 / 磁盘预检 / 代理配置
    planning --> installingJRE : 缺失 JRE 17+
    planning --> installingCmdlineTools : 已有 JRE，缺 cmdline-tools
    installingJRE --> installingCmdlineTools : JRE 校验通过
    installingCmdlineTools --> acceptingLicenses : cmdline-tools/latest 就绪
    acceptingLicenses --> installingSDKPackages : 许可已签署
    installingSDKPackages --> installingSystemImage : platform-tools + emulator 就绪
    installingSDKPackages --> ready : 用户跳过系统镜像
    installingSystemImage --> ready : 镜像就绪 & 二次 doctor 通过
    installingJRE --> cancelled : 用户取消 (原子清理 tmp)
    installingCmdlineTools --> cancelled : 用户取消 (原子清理 tmp)
    installingSDKPackages --> cancelled : 用户取消 (原子清理 tmp)
    installingSystemImage --> cancelled : 用户取消 (原子清理 tmp)
    installingJRE --> failed : 校验/网络失败 (保留诊断与单步重试)
    installingCmdlineTools --> failed : 校验/网络失败
    installingSDKPackages --> failed : 校验/网络失败
    installingSystemImage --> failed : 校验/网络失败
    failed --> planning : 修改代理/镜像并重试
    cancelled --> planning : 重新发起
```

#### GUI 交互设计（集成进首次启动 & `SettingsDoctorSheet`）
1. **首次启动零摩擦判定**：
   - 若 `DoctorReport.sdkReady && DoctorReport.jbrDetected`（如已装 Android Studio 的 Mac）：**静默跳过引导**，直接进入工作站；
   - 若缺失核心环境（裸机新 Mac）：自动弹出 Liquid Glass **「环境一键初始化向导 (`BootstrapWizardSheet`)」**，清晰列出：
     - 检测到的既有组件（绿色 ✓「复用」与缺失项橙色 ○「待安装」及预估下载体积）；
     - 可勾选是否立即下载默认 `android-33` Play Store 镜像（显示剩余磁盘空间）；
     - 折叠式「网络代理与镜像设置」（含「测试连通性」按钮）；
     - 底部单一主按钮「一键初始化环境」与实时分步时间线（支持「取消」与失败单步「重试」）。
2. **`SettingsDoctorSheet` 增强**：
   - 在现有 `SDK Doctor Checks Card` 顶部增加 **「一键补齐缺失项 (`Fix Missing`)」** 按钮；
   - 新增 **「按需工具资产 (`Managed Assets`)」** 卡片：展示 `Magisk`、`rootAVD`、`Clash Meta APK`、`ADBKeyboard` 的安装态、版本号与 SHA-256 校验状态，支持单项「下载/校验/删除缓存」。

#### CLI 对等命令设计
- `nexus-droid bootstrap [--skip-image] [--image <pkg>] [--proxy <url>] [--sdk-root <dir>] [--assets all|none|magisk,cmfa] [--yes] [--json]`
  - 无交互参数 `--yes` 适配 CI/脚本；`--json` 按 NDJSON 流式输出阶段事件与最终 `DoctorReport`。
- `nexus-droid doctor --fix [--yes] [--json]`
  - 等价于「只补齐 `doctor` 报红的缺失必需项」，绝不重装或覆盖已就绪组件。
- `nexus-droid assets list|fetch <id|all>|verify [--json]`
  - 独立管理与校验第三方按需资产。

---

## 3. 模块二：零成本开源 macOS 分发体系（无 `$99/年` Apple 公证）

完全对齐 `DestroyedTeam/NemessixPaste` 的 [`OpenSourceSigningPolicy.md`](OpenSourceSigningPolicy.md) 政策标准，同时保留 `NexusDroid` 在 `scripts/build-and-install.sh` 中已建立的更高工程标准（**inside-out 签名**而非已弃用的 `--deep`）。

### 3.1 CI 签名、打包与 SLSA v1.0 / Sigstore OIDC 溯源（`.github/workflows/release.yml`）

- **触发条件**：推送 `v*` Tag（如 `v0.2.0`）或手动 `workflow_dispatch`。
- **零成本默认签名与校验链**：
  1. 在 `macos-15`（Apple Silicon Runner）通过 `git archive` 干净树构建 `arm64` Release 二进制；
  2. 执行 `scripts/build-and-install.sh --no-install --version=<ver>`，默认执行 **inside-out ad-hoc 签名**（`codesign --force --sign "-"`：`nexus-droid` CLI → `NexusDroid` GUI → `Nexus Droid.app`），并通过 `codesign --verify --strict --verbose=2` 逐层核验；
  3. **诚实声明清单 (`PROVENANCE.json`)**：显式记录 `"signing_mode": "ad-hoc"`、`"notarized": false`、`"git_commit"`、`"git_dirty": false`、`"swift_version"`、`"sdk_version"` 及所有二进制 SHA-256（绝不将 ad-hoc 伪装为 Apple 公证！）；
  4. **可选付费证书零改动扩展位**：若仓库未来配置了可选 Secrets（`APPLE_DEVELOPER_ID_P12_BASE64` + `APPLE_DEVELOPER_ID_PASSWORD`），工作流自动导入临时钥匙串、切换 `--release-sign`（Hardened Runtime）并按需触发 `notarytool`；未配置时零报错自动走 ad-hoc 开源路径。
- **发布产物矩阵（GitHub Release Assets）**：
  - `Nexus-Droid-<tag>-arm64-macos.dmg`（带 `Nexus Droid.app` + `/Applications` 快捷替身 + `First-Run-Guide.txt` 简明引导）
  - `Nexus-Droid-<tag>-arm64-macos.zip`（`ditto -c -k --sequesterRsrc --keepParent`，供 Homebrew Cask 与脚本免挂载直接解压）
  - `nexus-droid-<tag>-arm64-macos.tar.gz`（独立 CLI 便携包）
  - `SHA256SUMS.txt`（覆盖全部发布归档） + `PROVENANCE.json` + `nexus-droid.rb`（渲染好的 Homebrew Cask）
- **SLSA v1.0 / Sigstore OIDC 供应链证明（零私钥、零费用）**：
  - 工作流声明最小权限：`contents: write`、`id-token: write`、`attestations: write`；
  - 使用 **`actions/attest-build-provenance@v2`** 对 `.dmg`、`.zip`、`.tar.gz`、`PROVENANCE.json` 与 `SHA256SUMS.txt` 签发密码学构建溯源证明，任何用户均可一行核验：
    ```bash
    gh attestation verify Nexus-Droid-v0.2.0-arm64-macos.zip \
      --repo DestroyedTeam/NexusDroid
    ```

---

### 3.2 `DestroyedTeam/homebrew-tap` Cask 与校验式一键 `curl` 安装

#### 1. Homebrew Cask (`Casks/nexus-droid.rb` in `DestroyedTeam/homebrew-tap`)
在现有的 `DestroyedTeam/homebrew-tap` 仓库中新增 `Casks/nexus-droid.rb`：
```ruby
cask "nexus-droid" do
  arch arm: "arm64"

  version "0.2.0"
  sha256 "<ZIP_SHA256>"

  url "https://github.com/DestroyedTeam/NexusDroid/releases/download/v#{version}/Nexus-Droid-v#{version}-#{arch}-macos.zip",
      verified: "github.com/DestroyedTeam/NexusDroid/"
  name "Nexus Droid"
  desc "Native macOS Apple Silicon Android AVD workstation"
  homepage "https://github.com/DestroyedTeam/NexusDroid"

  depends_on arch: :arm64
  depends_on macos: ">= :sequoia"

  app "Nexus Droid.app"
  binary "#{appdir}/Nexus Droid.app/Contents/Resources/bin/nexus-droid"

  caveats <<~EOS
    Nexus Droid is distributed with an open-source ad-hoc signature (not Apple-notarized).
    If macOS Gatekeeper blocks first launch, install with `--no-quarantine` or run:
      xattr -dr com.apple.quarantine "/Applications/Nexus Droid.app"
    Verify build provenance anytime with:
      gh attestation verify <archive> --repo DestroyedTeam/NexusDroid
  EOS

  zap trash: [
    "~/Library/Application Support/NexusDroid",
    "~/Library/Preferences/dev.nexus.droid.plist",
  ]
end
```
- **推荐安装命令**：`brew install --cask destroyedteam/tap/nexus-droid --no-quarantine`（自动安装 `.app` 并把 `nexus-droid` CLI 链入 `/opt/homebrew/bin/nexus-droid`）。
- **自动化同步机制**：提供 `scripts/render-homebrew-cask.py` 从 `dist/SHA256SUMS.txt` 生成标准 `Casks/nexus-droid.rb`；在 `release.yml` 中配置可选自动提 PR 至 `DestroyedTeam/homebrew-tap`（使用最小范围细粒度 PAT `HOMEBREW_TAP_TOKEN` 提 PR 而非直推 `main`；未配置 Token 时将渲染好的 `nexus-droid.rb` 作为 Release 附件，维护者可一键提交）。

#### 2. 校验式一键 `curl` 安装脚本 (`scripts/install.sh`)
面向未安装 Homebrew 的用户，提供严格校验的一键安装脚本（绝不盲目执行未校验下载）：
```bash
curl -fsSL https://raw.githubusercontent.com/DestroyedTeam/NexusDroid/v0.2.0/scripts/install.sh | bash
```
脚本内部强制执行 **6 步原子安全安装**：
1. 校验宿主机为 `Darwin` + `arm64`（macOS ≥ 15）；
2. 从 GitHub Releases（支持 `--version vX.Y.Z` 锁定版本）下载 `Nexus-Droid-<tag>-arm64-macos.zip` 与 `SHA256SUMS.txt` 至 `mktemp -d`（`0700`）；
3. **先验证 `shasum -a 256 -c` 通过**（可选 `--verify-attestation` 若本机有 `gh` 则同时执行 `gh attestation verify`），校验失败立即退出绝不安装；
4. `ditto -x -k` 解压并运行 `codesign --verify --strict` 校验 `.app` 与内嵌 CLI 签名；
5. 仅在校验全部通过后，原子替换 `/Applications/Nexus Droid.app`、执行 `xattr -dr com.apple.quarantine "/Applications/Nexus Droid.app"`、安全软链 `~/.local/bin/nexus-droid`（沿用不覆盖真实文件原则）；
6. 输出清晰完成指引（包含运行 `nexus-droid bootstrap` 或直接打开 App）。

#### 3. DMG / README / Release Notes 首次打开引导文案
- 统一中英双语说明：「开源项目采用零成本 ad-hoc 签名 + SLSA 溯源证明，首次通过浏览器下载 DMG 拖入 `/Applications` 若遇 macOS 提示“已损坏/无法验证开发者”，请先核验 `SHA256SUMS.txt` / `gh attestation verify`，再执行 `xattr -dr com.apple.quarantine "/Applications/Nexus Droid.app"` 放行（或直接使用 Homebrew `--no-quarantine` / 官方校验脚本安装）」。
- 仓库新增 `docs/OpenSourceSigningPolicy.md` 与 `NemessixPaste` 保持完全一致的政策措辞。

---

## 4. 安全边界与红线约束

| 安全红线 | 强制工程落点 |
|---|---|
| **零私钥入库 / 零外部不受信通道** | CI 与脚本严禁硬编码任何证书/私钥/Token；SLSA 仅依赖 GitHub OIDC；`ci.yml` 现有密钥与二进制扫描继续作为硬门禁。 |
| **强制 HTTPS + 哈希白名单** | JRE、Google `cmdline-tools`、`Magisk`、`rootAVD`、`cmfa.apk`、`ADBKeyboard` 及 `install.sh` 全部强制 `https://` + 哈希校验（SHA-256 主校验；Google 动态 XML 校验 `size` + `sha1` + 域名白名单）；校验失败立即清除临时文件并中止。 |
| **不盲清 Quarantine** | `xattr -dr com.apple.quarantine` 仅允许在 SHA-256 与 `codesign --verify --strict` 双双通过之后，且仅作用于目标 App/私有 JRE 路径，严禁对 `~/Downloads` 或全局目录操作。 |
| **零侵入既有用户环境** | 绝不覆盖已有 Android Studio JBR、已有 `~/Library/Android/sdk` 组件或受保护存量 AVD（如 `Pixel_9_API_36_Daily`）；自举失败/取消仅清理 `NexusDroid/tmp/` 临时目录，严禁删除用户既有目录。 |
| **诚实声明签名状态** | `PROVENANCE.json`、Release Notes、Cask caveats 与 `docs/OpenSourceSigningPolicy.md` 必须如实声明 `ad-hoc` 与 `notarized: false`。 |

---

## 5. 分期 PR 拆解与终审门禁建议

建议拆分为 **2 个高内聚、独立可验收的 PR**（均需经独立冷峻终审官 `PASS` 后合入）：

### PR A：零成本开源分发体系 + SLSA Attestation + Homebrew Cask
- **交付清单**：
  1. `docs/OpenSourceSigningPolicy.md` + `README.md`（安装方式、SHA-256/SLSA 校验与 Gatekeeper 首次打开指南）；
  2. `.github/workflows/release.yml`（构建 `.dmg` / `.zip` / CLI `.tar.gz` / `SHA256SUMS.txt` / `PROVENANCE.json`、inside-out ad-hoc 签名 + 可选付费证书扩展位 + `actions/attest-build-provenance@v2` + 自动生成 Cask）；
  3. `scripts/package-release.sh`（DMG/ZIP/CLI 封装）+ `scripts/render-homebrew-cask.py` + `scripts/install.sh`（校验式一键安装）；
  4. 配套 PR 至 `DestroyedTeam/homebrew-tap` 新增 `Casks/nexus-droid.rb`。
- **终审验收门禁**：
  - `ci.yml` 与 dry-run `package-release.sh` 全绿；`PROVENANCE.json` 如实声明 `ad-hoc` 与非 `uncommitted` commit SHA；
  - `install.sh` 在篡改 SHA-256 负向单测中硬失败拒绝安装，正常路径完成验签与隔离解压；
  - 真实 tag 预发或 workflow 验证 `gh attestation verify` 通过，`brew audit --cask` 通过。

### PR B：Zero-Android-Studio Bootstrap 引擎、按需资产管理器与引导向导
- **交付清单**：
  1. `SDKLocator.swift` 升级（6 级 JRE 探测含私有 `runtime/jre/current` + `java -version >= 17` 校验）；
  2. 新增 `NexusDroidCore/Engine/BootstrapEngine.swift`（Adoptium JRE 21 下载校验、Google `repository2-3.xml` `macosx/aarch64` 解析与兜底、`cmdline-tools/latest` 原子落盘、`sdkmanager --licenses` / `platform-tools` / `emulator` / 可选镜像安装、代理/镜像/进度/取消/断点清理）；
  3. 新增 `NexusDroidCore/Engine/AssetBootstrapEngine.swift`（`BuiltInAssetCatalog` 硬编码 SHA-256 白名单，按需下载 `Magisk` / `rootAVD` / `cmfa` / `ADBKeyboard` 至 `appSupportDir/assets/`，彻底摆脱 `~/Documents/AndroidAVD/staging/` 硬依赖）；
  4. CLI 新增 `nexus-droid bootstrap`、`doctor --fix`、`assets list|fetch|verify`（全量 `--json`）；
  5. GUI 新增 `BootstrapWizardSheet` 首次裸机引导向导 + `SettingsDoctorSheet` 一键修复与资产管理卡片（补齐中英双语 `L10n`）。
- **终审验收门禁**：
  - 单元测试覆盖：6 级 JRE 优先级、`repository2-3.xml` XML 解析（arm64 vs x86_64 区分）、SHA-256 篡改硬拒绝、取消/中断后临时目录零残留、受保护 `Pixel_9_API_36_Daily` 与既有 SDK 零变更；
  - **隔离裸机沙箱实测**（以临时 `HOME` / `ANDROID_HOME` / 空 `PATH` 模拟零 Android Studio 裸机）：完整跑通 `nexus-droid bootstrap --skip-image`（下载私有 JRE 21 + `cmdline-tools/latest` + `licenses` + `platform-tools` + `emulator`）及 `assets fetch all`，确认 `doctor` 全绿且宿主机原有 Android Studio / `Pixel_9_API_36_Daily` 字节级无污染。
