# Tsubasa 流模式 Android

**Tsubasa Stream for Android** —— 用 Android 手机连接你自己部署的 Tsubasa 流模式出口：一个以扫码入网为主的流模式客户端（基于 Yamabiko 核心），外加一份 Debian 服务端部署脚本。

> **English** — [README.en.md](README.en.md). Tsubasa Stream for Android is an experimental Android client for the Tsubasa stream transport, based on the vendored Yamabiko core (`v310.34`) and shipped with a repeatable deployment script for a self-hosted Debian server. The app imports a connection profile by QR code (or TOML file / clipboard / manual editing), stores it encrypted with Android Keystore, and routes traffic through a `tsubasa-tun -streams` server inside Android's `VpnService`. It is **not** a WireGuard client and not a general-purpose proxy app.

<!-- TODO: 状态徽章占位（CI / Release / License）。发布前替换为指向真实工作流、Release 与 LICENSE 的链接，不要保留假徽章。
[![CI](https://img.shields.io/badge/CI-TODO-lightgrey)](#)
[![Release](https://img.shields.io/badge/release-TODO-lightgrey)](#)
[![License: PolyForm Noncommercial 1.0.0](https://img.shields.io/badge/license-PolyForm--NC--1.0.0-lightgrey)](LICENSE)
-->

**徽章：** `CI: TODO` · `Release: TODO` · `License: PolyForm-NC-1.0.0`

> **项目状态：实验性 / 单机真机验证（Experimental, single-device field-tested）。**
> 当前代码只在 **Android 10 真机（Sony H8296）** 上完成过真机验证；**Android 11 及以上未测**，Android 8.0–9 也未测（`minSdk 26` 只是构建下限，不代表已验证）。已真机通过：签名 release 的安装与连接、重连稳定性、CN 直连与全局两种分流、相机扫码全链路；Wi-Fi 关闭→开启后的恢复在 debug 真机上验证。尚未真机验证：自定义规则、DNS/IPv6 泄漏、Wi-Fi↔蜂窝切换、计费状态变化、旧配置迁移、剪贴板正向导入等，完整清单见[已知限制 / 未验证](#已知限制--未验证)。
> 服务端脚本当前版本通过 **321 项离线断言**；2026-12-25 将分流策略迁到 App 后**尚未**在真实服务器重新安装验证，真实安装记录来自 2026-12-24 的旧版脚本（验证后已清理）。项目的验收结论仍是**条件性 NO-GO**：在剩余未验证项通过前，它只适合测试与自用评估，不应视为正式发布版。请勿把本项目当作已经过生产验证的 VPN 方案。

## 这是什么 / 不是什么

本仓库包含一个**流模式客户端**和配套的**服务端部署脚本**：

| 路径 | 内容 |
| --- | --- |
| `stream-android/` | Android 客户端源码（Kotlin + Jetpack Compose，`VpnService`），内嵌 vendored 的 Yamabiko `v310.34` 核心 AAR（仅 `arm64-v8a`） |
| `server/deploy-tsubasa-stream.sh` | Debian 12/13 上的独立服务端部署脚本：固定 `tsubasa-tun 310.34`，负责 systemd、TUN、nftables NAT、每设备凭据与二维码 |
| `scripts/build-stream-apk.sh` | APK 构建、测试、lint 与产物反查（WSL/Linux） |
| `versions.lock` | 版本、commit、工具链与核心 AAR 哈希的锁定来源 |

架构上，App 在 Android `VpnService` 内**直接运行上游 Yamabiko 核心的 `mobile` 包**（gomobile 绑定，Go 代码未改动）：`VpnService` 把 TUN 包经 `PacketFlow` 喂给核心，核心自己处理 FEC、obfs、streams 和分流；中间没有 tun2socks、gVisor 或其它用户态协议栈转换层。因此 Android 端的配置格式与分流语义（`[route]` / `[names]`）和桌面版 Yamabiko 完全相同。服务端是独立的 `tsubasa-tun -mode server -streams` 进程，带自己的 TUN 设备、systemd 服务、nftables 表与 sysctl 文件。

```text
┌──────────────────────── Android（arm64-v8a）────────────────────────┐
│  Tsubasa 流模式 App                                                 │
│    配置输入：扫码 / TOML 文件 / 剪贴板配置码 / 手动编辑             │
│    VpnService ── Yamabiko 核心（vendored AAR，v310.34）             │
└──────────────────────────────┬──────────────────────────────────────┘
                               │ UDP · Tsubasa streams（FEC + obfs）
                               ▼
                 tsubasa-tun -mode server -streams
                 独立 systemd 服务 · TUN + nftables NAT
                               │
                               ▼
                            Internet
```

**与 yamabiko-android 的关系：** `stream-android/` 的 Android 封装移植自 [aiyou1124/yamabiko-android](https://github.com/aiyou1124/yamabiko-android)（commit `1073ee99`，同一核心的非官方 `VpnService` 封装）；`VpnService` 与包泵结构来自该项目，此后已大幅改动。起点归功于 aiyou1124。

**是：**

- 一个只做 **Tsubasa streams** 的 Android 客户端，以及与之配套的 Linux 服务端部署脚本。
- 分流策略（全局 / CN 直连 / 自定义规则）由 **App 决定并保存**；服务器只生成连接配置，不写路由偏好。

**不是：**

- **不是 WireGuard 客户端。** 本项目早期探索过「WireGuard over Tsubasa」路线，已放弃；相关代码不包含在本仓库中，也不参与当前构建、测试与发布。
- 不是通用代理/机场订阅客户端，不支持 WireGuard、HY2、VLESS、sing-box 等其它协议，也不负责部署它们。
- 不是 Tsubasa 或 Yamabiko 上游本身：核心与 `tsubasa-tun` 都是固定版本的上游产物，本项目只做 Android 移植、分流策略与部署脚本。
- 不提供公共 VPN 服务、账号体系或订阅；你需要自有服务器与网络。

### 配置输入方式

| 入口（界面文案） | 方式 | 说明 |
| --- | --- | --- |
| **扫码连接** / **扫码更换配置** | 相机扫描二维码 | 主路径。二维码由服务端的 `show-qr` 或安装时生成的 `<name>.png` 提供 |
| **导入配置文件** / **导入其他配置** | 系统文件选择器选一个 Yamabiko TOML | 适合把 TOML 文件传到手机上再导入 |
| **粘贴配置码** | 粘贴 `tsubasa-stream://enroll/v1/...` 文本 | 兜底入口；不读取前缀，由解码器校验；不会清空系统剪贴板 |
| **按示例手动填写** | 在 TOML 编辑器中手动修改模板 | 高级/兜底入口；编辑页会显示配置原文（含密码，见[安全与隐私](#安全与隐私)） |

任意入口导入后都会先进入**预览页**（不显示密码），由用户确认后保存；不会自动保存、不会自动连接。

二维码 / 配置码的线格式（冻结协议）：

```text
tsubasa-stream://enroll/v1/<base64url(zlib(TOML))>
```

TOML 是 UTF-8 的连接配置，zlib 为标准 RFC 1950 流，base64url 不带 `=` padding。解码后上限 256 KiB。二维码里只有连接/传输字段，例如：

```toml
password = "<64-hex-from-your-server>"
exits = ["main=203.0.113.10:23456"]
active = "main"
transport = "udp"
# tun-addr、dns、[fec]、[obfs]、[streams] 等字段由服务器脚本生成。
```

> 上面的 `203.0.113.10` 是 RFC 5737 文档地址，端口是随手取的占位值；请以 `show-qr` / 脚本实际生成的 `<name>.toml` 为准。

## 截图

<!-- TODO: screenshot -->

截图位（尚无公开截图）。**请勿**使用包含真实服务器地址、二维码、密码或配置原文的截图。

## 功能特性

### 分流（App 侧）

| 模式 | 行为 | 生成的 `[route]` |
| --- | --- | --- |
| **全局** | 所有 IPv4 经服务器 | `domestic = "none"`、`split = "client"`、`ipv6 = "block"` |
| **CN 直连**（首次使用默认） | 内置中国 IPv4 网段直连，其余经服务器 | `domestic = "cn"`、`split = "client"`、`ipv6 = "block"` |
| **自定义规则** | 用户填写规则（`suffix` / `domain` / `keyword` / `list`）与额外直连 IPv4 CIDR，可选同时启用 CN 直连网段 | 固定 `split = "client"`、`ipv6 = "block"`，其余由用户规则生成 |

- 服务器生成的配置只含连接/传输字段；App 在连接时把当前分流策略与连接配置合并成最终 TOML，只在进程内使用。
- **连接期间不能切换模式**，需要先断开；界面选择与编辑入口在连接中/断开中禁用。
- **旧配置迁移**：旧版服务器生成的配置若带 `[route]` / `[names]`，App 会把它们原样保留为「自定义规则」，不会静默丢弃。
- `domestic = "cn"` 使用的是内置中国 **IPv4 网段表**，不是 geosite 域名库；`[apps]` 按应用分流与 `socks-listen` 在当前 VpnService 适配器模式下**不支持**。`list` 规则只接受 `https://` 文本规则集，不支持本地侧车文件或 `.dat` / `.mrs` / `.srs`。

### 客户端

- **扫码入网**：CameraX 相机预览 + 本地 ZXing 解码，不依赖 Play Services；相机权限在用户打开扫码页时才申请，拒绝后给出重试/去设置/改用文件导入的引导。
- **剪贴板导入**：首页「粘贴配置码」读取系统剪贴板第一项并交给与扫码相同的解码/预览流程；不写日志、不回显内容；剪贴板来源的预览页会提示「保存后建议手动清除剪贴板」。
- **网络切换恢复**：跟踪默认底层网络并把结果通过 `VpnService.setUnderlyingNetworks` 交给系统；网络实际切换或计费状态变化时，经防抖后自动重启核心并重建 TUN。Wi-Fi 关闭→开启往返已在真机验证；Wi-Fi↔蜂窝未测。
- **加密存储**：连接配置（含密码）用 Android Keystore 中的 AES-256-GCM 密钥加密，密文写入 `noBackupFilesDir`；密钥不出 Keystore。路由策略单独存于不含密码/服务器地址的 `SharedPreferences`。
- **前台服务**：以 VPN 前台服务运行，通知提供「断开」动作（通知可见性为 private）；应用内、通知、Intent 与 saved state 不携带配置原文。
- **本地日志**：应用层源码没有 `Log` / `println` 调用；release APK 中未检出核心调试日志标记或签名环境变量名（详见[安全与隐私](#安全与隐私)）。

### 服务端

- 只安装固定版本的 `tsubasa-tun 310.34`，安装前校验归档/二进制 SHA-256；`--tsubasa-bin`、`--tsubasa-url` 只是同一份固定字节的替代来源。
- 管理自己的 systemd 服务、防火墙加载单元、nftables 表 `inet tsubasa_stream`、sysctl 文件、二进制目录与状态目录；不改动现有的其它隧道、WireGuard 或 sing-box 服务。
- **每设备独立凭据**：每台设备一个 256-bit 随机密码（64 位十六进制）与独立隧道地址，最多 64 台；`new-device` 通过重载 peers 生效，不打断已有设备。
- `install` 可重复执行且幂等（不轮换密码、不重启健康服务）；`upgrade` 保留主机、端口、设备、密码与输出目录；失败时回滚本次改动（apt 包除外）。
- `uninstall` 只删除脚本自己的资源；已导出的客户端 `<name>.toml` / `<name>.png` **不会删除**，需自行销毁。
- `status` / `doctor` 做只读状态与自检（单元、二进制哈希、权限、许可文本、TUN、nft 表等）。

## 快速开始

### 前置条件

- **服务器**：一台公网可达的 Debian 12/13 主机，root / `sudo`，systemd，nftables，内核带 `/dev/net/tun`（VPS 需在控制面板开启 TUN/TAP）；所选 UDP 端口需对外放行。安装时会按需用 `apt-get` 安装 `nftables`、`iproute2`、`qrencode`、`python3`、`curl` 等依赖。
- **Android 手机**：`arm64-v8a`，Android 8.0（API 26）及以上；**实际只在 Android 10 上验证**。相机只在扫码时需要，没有相机也可以用文件导入/手动填写。
- 不需要安装 WireGuard 或其它 VPN 客户端。

### 1. 服务端

在服务器上的仓库根目录执行。以下 `203.0.113.10` 是 RFC 5737 文档地址，仅作示例，请替换成你的公网域名或 IP：

```bash
# 0) 只读预演：打印计划，不下载、不写文件、不改服务
sudo bash server/deploy-tsubasa-stream.sh install --dry-run --server-host 203.0.113.10

# 1) 正式安装：默认创建第一台设备 phone-01，并生成 <name>.toml 与 <name>.png
sudo bash server/deploy-tsubasa-stream.sh install --server-host 203.0.113.10

# 2) 只读自检
sudo bash server/deploy-tsubasa-stream.sh status
sudo bash server/deploy-tsubasa-stream.sh doctor

# 3) 在终端显示二维码（输出等同密码，不要重定向到日志或聊天）
sudo bash server/deploy-tsubasa-stream.sh show-qr phone-01

# 4) 增加第二台设备：独立密码与独立隧道地址
sudo bash server/deploy-tsubasa-stream.sh new-device tablet
sudo bash server/deploy-tsubasa-stream.sh show-qr tablet
```

说明：

- 需要 root 的子命令：`install`、`upgrade`、`uninstall`、`new-device`、`show-qr`、`doctor`（统一用 `sudo` 即可）；`status` 为只读状态查询。`--dry-run` 对所有子命令有效；`--help` 打印完整用法，`--version` 打印脚本与 `tsubasa-tun` 版本。
- `install` 常用选项：`--server-host HOST`（客户端要连的公网 IPv4 或域名；不传则自动探测默认路由接口的全局 IPv4，多网卡/NAT 场景建议显式指定）、`--port PORT`（UDP 监听端口，默认值见脚本）、`--out-dir DIR`（导出的 TOML/PNG 目录）、`--device NAME`（首台设备名，默认 `phone-01`）、`--tsubasa-bin PATH` / `--tsubasa-url URL`（同一份固定版本二进制的替代来源）、`--dry-run`。
- 升级与卸载：`sudo bash server/deploy-tsubasa-stream.sh upgrade --dry-run` 与 `sudo bash server/deploy-tsubasa-stream.sh upgrade`；卸载同理（`uninstall --dry-run` / `uninstall`）。
- 导出目录权限为 0700，`<name>.toml` / `<name>.png` 为 0600。**这些文件、二维码和 `show-qr` 的终端输出都等同于密码。**

### 2. 客户端

1. 从 GitHub Releases 下载签名的 `tsubasa-stream-v310.34-*-arm64-release.apk`（如果 Releases 页还没有可用安装包，请按[构建](#构建)自行构建；debug APK 仅用于测试，包名带 `.debug` 后缀，可与 release 共存）。
2. 安装 APK（需要允许从浏览器/文件管理器安装未知来源应用）。
3. 打开 App，点 **「扫码连接」**，按提示允许相机权限，扫描 `show-qr` 在终端显示的二维码，或扫描服务器导出的 `<name>.png`。
4. 在预览页确认服务器信息（不显示密码），点 **「保存配置」**。此阶段不会自动连接。
5. 在首页选择分流模式（默认 **CN 直连**），点 **「连接 VPN」**，允许 Android 的系统 VPN 授权对话框。
6. 之后打开 App 直接点连接即可，无需再次扫码；切换分流模式前需先断开。

扫码不可用时，可在首页使用 **「导入配置文件」**、**「粘贴配置码」** 或 **「按示例手动填写」**，流程同样是「导入 → 预览 → 保存 → 连接」。

## 构建

客户端构建只支持 **WSL / Linux（bash）**，不支持 Windows 原生 shell。

需要：**JDK 17**、Android SDK Platform 35、Build-Tools 35.0.0（`aapt2`、`apksigner`、`zipalign`），并设置 `JAVA_HOME` 与 `ANDROID_HOME`（或 `ANDROID_SDK_ROOT`）。具体版本以 [`versions.lock`](versions.lock) 为准。

```bash
# 在仓库根目录执行
bash scripts/build-stream-apk.sh                 # debug APK + 单元测试 + lint
bash scripts/build-stream-apk.sh --all           # debug + release（无签名材料时 release 为 unsigned）
bash scripts/build-stream-apk.sh --release --build-number 100001
```

产物写入 `artifacts/stream-android/`：APK、`SHA256SUMS`、`build-info.json`、`build-info.md`。构建脚本会把源码复制到私有工作目录后再编译，不修改仓库内源码。

### 核心 AAR（版本锁定）

- 默认使用仓库内 vendored 的 `stream-android/app/libs/yamabiko.aar`，它由 Yamabiko **`v310.34`**（commit `90e58af184911a80f76281f2c586c2ca544f3592`）构建，哈希与来源记录在 `versions.lock` 的 `[core]` 段；普通构建不需要 Go 或上游源码。
- 需要重建时使用 `--rebuild-core`：需要 Go（版本由上游 `go.mod` 决定，当前 1.27.x）、NDK `28.2.13676358`，并使用固定 commit 的上游源码（可通过 `YAMABIKO_UPSTREAM` 指定检出目录，否则按固定 commit 浅克隆到构建缓存）。`build-info.json` 的 `core.source` 会标记 `vendored` 或 `rebuilt`。
- 重建出的 AAR 不保证与 vendored 的字节一致（gomobile 绑定时 Go 依赖可能解析到上游 `go.sum` 之外的更新版本），因此 CI 的 `core` job 只验证「可从固定上游重建」，发布 APK 默认使用 vendored AAR。

### 发布签名（可选）

不设置签名相关的环境变量时，release 产物是 `...-release-unsigned.apk`。签名材料**不入库**（`.gitignore` 已忽略 `*.jks` / `*.keystore` / `*.p12` / `*.pem` 等）。构建时签名通过环境变量提供（只列变量名，不要把真实路径写进仓库）：

```text
TSUBASA_STREAM_KEYSTORE
TSUBASA_STREAM_KEYSTORE_PASSWORD
TSUBASA_STREAM_KEY_ALIAS
TSUBASA_STREAM_KEY_PASSWORD          # 可选，缺省同 KEYSTORE_PASSWORD
TSUBASA_STREAM_KEYSTORE_BASE64       # 可选，代替 KEYSTORE 路径
```

只设置其中一部分签名变量时脚本会直接报错，不会静默降级。注意：构建脚本内置了**项目发布证书的 SHA-256 断言**，签名 release 的证书必须与之匹配；用你自己的证书签出的 release 会在校验阶段失败。自测请使用 debug 构建，或不要设置签名变量以得到 unsigned release。

Android 包名：release 为 `dev.reihard.tsubasa.stream`，debug 为 `dev.reihard.tsubasa.stream.debug`（可共存）。`versionName` 形如 `310.34-<buildNumber>`（默认 100000），`minSdk 26`、`targetSdk 35`，仅 `arm64-v8a`。

CI 工作流为 [`.github/workflows/stream-android.yml`](.github/workflows/stream-android.yml)：构建、验证并（在 `stream-v*` tag 上）有条件地签名发布。签名 release job 尚未经过端到端验证，见[已知限制 / 未验证](#已知限制--未验证)。

## 安全与隐私

- **配置加密存储**：含密码的连接配置（Yamabiko TOML）使用 Android Keystore 中的 AES-256-GCM 密钥（别名 `yamabiko-profile-v1`，由 Keystore 生成，不离开 Keystore）加密，密文保存在 `noBackupFilesDir/profile.v1`。`allowBackup=false`、关闭完整备份与设备迁移，云备份不会带走该文件。
- **路由策略独立保存**：分流模式、规则与额外直连 CIDR 保存在 `SharedPreferences` `route-policy` 中，不含密码或服务器地址；同样不参与备份。
- **二维码、配置码与 TOML 等同密码**：不要把 `show-qr` 的输出重定向到日志，不要截图、粘贴到聊天或提交到仓库；不要用 `bash -x` 运行安装脚本（会打印含密码的命令参数）。安装脚本的常规日志不含密码；导出的 TOML/PNG 权限为 0600、目录为 0700。
- **卸载不会删除已导出的配置**：`uninstall` 有意保留输出目录下的 `<name>.toml` / `<name>.png`，请手动销毁。
- **相机只在本机识别**：相机权限仅在用户进入扫码页时申请；`ImageAnalysis` 只读取内存中的 Y 亮度平面交给本地 ZXing 解码，不保存照片、不上传画面、不写日志；失败帧的异常细节也不会被记录。应用的相机功能不依赖 Google Play Services。
- **剪贴板**：只在用户点「粘贴配置码」时读取系统剪贴板第一项；内容不写日志、不进 saved state / Intent / 错误提示；不会改写或清空系统剪贴板（预览页会提示用户保存后手动清除）。
- **编辑页会显示明文**：TOML 编辑页是原始文本编辑器，用户打开编辑时会看到自己配置里的密码，且该内容对无障碍树可读（`KeyboardType.Password` 只影响软键盘类型，不做掩码）。编辑页启用了 `FLAG_SECURE` 并关闭 autofill；请勿在不可信环境打开，也不要把无障碍权限授予不可信应用。首页摘要不显示密码。
- **无遥测、无统计/广告 SDK**：`stream-android/app/src/main` 的 Java/Kotlin 源码中没有发现 `OkHttp`、`HttpURLConnection`、`Retrofit`、`URL.openConnection`、`WebView` 或常见统计/崩溃上报 SDK 的调用或依赖；依赖清单见 `stream-android/app/build.gradle.kts`。应用层的 `java.net.URI` 仅用于校验 `list` 规则必须是 `https://` 地址，不发起请求。
- **唯一的网络行为来自 Yamabiko 核心**：隧道本身，以及（当自定义规则里配置了 `list` 时）由核心按需下载 `https://` 文本规则集。核心以 vendored 二进制 AAR 形式提供，应用层源码扫描不等同于对上游 Go 核心的完整审计；本仓库没有重新发布或修改上游的网络行为。
- **日志**：应用层源码（`app/src/main`）中未检出 `Log` / `println` 调用；release 产物的反查中未命中核心调试日志标记（如 `verbose = true`）、`TsubasaVpn` / `Mobile.logs` 及签名相关环境变量名。这属于针对当前产物的静态检查结论，不构成对上游二进制的完整安全审计或对运行环境（如已 root 设备、恶意无障碍应用）的防护承诺。
- **尚未验证的安全性质**：DNS / IPv6 泄漏、Wi-Fi↔蜂窝切换时的行为尚未真机验证；详见下一节。

## 已知限制 / 未验证

以下内容如实列出当前状态，发布或使用前请自行评估。

| 项目 | 说明 |
| --- | --- |
| Android 版本与设备 | 真机验证只在 **Sony H8296 / Android 10** 上进行（签名 release 与 debug）。Android 11+ 未测；Android 8.0–9 虽满足 `minSdk 26` 也**未测**；其它厂商 ROM 未测 |
| 空闲 CPU / 电量 | **未测**。上游已确认 v310.34 核心在空闲时因定时器频繁唤醒而占用明显 CPU（[上游 issue #3](https://github.com/AFK-in-RL/yamabiko/issues/3)，安卓实测约 16% 单核），修复在上游开发树、尚未随 310.34 发布。本项目 pin 的就是 310.34，因此同样受影响；升级上游版本后需重新验证 |
| Wi-Fi↔蜂窝切换 | 测试机无 SIM 卡，**未测**；仅验证了 Wi-Fi 关闭→开启往返（保持连接、无重连循环） |
| DNS / IPv6 泄漏 | **未测**。三种模式都生成 `ipv6 = "block"`，但不代表已经验证无泄漏 |
| 自定义规则模式 | 设备上**未测**；仅 JVM 单测与独立 round-trip 验证了渲染、合并、校验与错误提示 |
| 计费状态变化 | **未测**（代码会在默认网络计量属性变化时重连） |
| 旧配置迁移（`[route]` / `[names]`） | 设备上**未测**；仅单测/独立 harness 覆盖 |
| 连接期间 UI 锁定 | 已在 ViewModel 与 UI 两层实现并有单测/静态核对，运行时**未测** |
| 剪贴板导入 | 代码与单测完成；真机负向路径（空/无效内容）PASS，**正向端到端 NOT RUN** |
| Instrumentation 测试 | 已编译，**未执行** |
| 扫码物理鲁棒性 | 只有一次成功样本；距离、角度、暗光、多码干扰未覆盖 |
| 服务端当前版本的实装 | 当前脚本（2026-12-25 路由迁移后）仅通过 **321 项离线断言**，未在真实服务器重新安装；真实安装记录为 2026-12-24 的**旧版**脚本，验证后已卸载清理 |
| `new-device` / `upgrade` / 回滚路径 | 仅离线测试，未在真实部署上逐项验证 |
| `show-qr` 真机组合 | 脚本生成的二维码经过离线 round-trip；`show-qr` 终端输出 + 手机扫码的组合未在真实部署上端到端验证 |
| 签名发布流程 | GitHub Actions 的 `prepare` / `core` / `build` 已有成功记录，但签名 `release` job 与公开 Release **尚未端到端验证**；仓库文档中尚无已发布 Release 的记录 |
| 仅 `arm64-v8a` | 不支持 32 位 ARM 或 x86_64 设备 |
| 按应用分流与 `socks-listen` | `[apps]`、`socks-listen` 在当前 VpnService 适配器模式下**不支持** |
| CN 直连的粒度与性能 | `domestic = "cn"` 是内置中国 IPv4 网段表，不是 geosite 域名库；Android 10 上大量直连网段会走核心用户态直连路径，速度需真机复测 |
| `list` 规则 | 只支持 `https://` 文本规则集，不支持本地侧车文件或 `.dat` / `.mrs` / `.srs` 格式 |
| QUIC 伪装 | 上游的 `-look quic` 尚未集成到服务端脚本与 Android 客户端（当前使用 `-streams`、`-fec`、`-obfs`） |
| 配置编辑页 | 原始 TOML 编辑器会明文显示密码且对无障碍树可读（见[安全与隐私](#安全与隐私)） |
| 自签 release | 构建脚本固定项目发布证书指纹，自签 release 校验会失败；自测请用 debug / unsigned |

## 致谢与许可证

### 致谢

- **[Yamabiko](https://github.com/AFK-in-RL/yamabiko)**（AFK-in-RL）—— 本项目内嵌的 Yamabiko 核心，固定为 tag `v310.34`、commit `90e58af184911a80f76281f2c586c2ca544f3592`。许可证：**PolyForm Noncommercial License 1.0.0**。
- **[Tsubasa](https://github.com/AFK-in-RL/tsubasa)**（AFK-in-RL）—— 服务端 `tsubasa-tun` 与 wire protocol 的上游，固定为 `v310.34`。许可证：**PolyForm Noncommercial License 1.0.0**。
- **[yamabiko-android](https://github.com/aiyou1124/yamabiko-android)** —— `stream-android/` 的 Android 移植基线（commit `1073ee991c71ded6b790dd7a3aab9251f253a1c9`）；本仓库在其结构上修改包名、VPN 生命周期、分流策略、扫码/剪贴板导入等。许可证：**PolyForm Noncommercial License 1.0.0**。
- 其他 Android 依赖（AndroidX、Jetpack Compose、CameraX、ZXing core、Kotlin Coroutines 等）的许可证随 APK 的 `assets/LICENSE`、`assets/NOTICE`、`assets/third_party/`、`assets/dependencies/` 一起分发。

上游的 Required Notice 为：

```text
Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)
```

分发时请保留上游及第三方的 `LICENSE`、`NOTICE` 与许可文件。

### 本项目许可证

**整个仓库采用 [PolyForm Noncommercial License 1.0.0](LICENSE)**，与上游 Yamabiko / Tsubasa 及 `stream-android/` 原有许可一致。根目录的 `LICENSE` 与 `NOTICE` 覆盖本仓库的全部内容（客户端代码、服务端脚本、CI、文档）。

**这个许可证意味着什么（不构成法律意见）：**

- 你可以出于**非商业目的**自由使用、修改、再分发本仓库及其构建产物，包括个人使用、研究、教育和爱好者项目。
- 再分发时必须随附许可证全文和 `NOTICE` 中的 Required Notice。APK 已内置全部许可文件。
- **任何商业用途**（包括公司内部部署、基于它的付费服务）都需要另行取得上游作者 AFK-in-RL 的授权，请通过上游仓库联系。
- 这是 source-available 许可证，不是 OSI 认证的开源许可证。

## 文档索引

本 README 即是主要文档。更多细节：

| 文档 | 内容 |
| --- | --- |
| [客户端说明](stream-android/README.md) | 客户端结构、与上游 yamabiko-android 基线的差异 |
| [服务端脚本](server/deploy-tsubasa-stream.sh) | 头部注释与 `--help` 含完整用法 |
| [验收脚本](tests/stream-release/README.md) | QR 编码往返、分流策略合并、APK 反查的独立校验脚本 |
```
