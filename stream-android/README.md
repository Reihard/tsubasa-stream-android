# Tsubasa 流模式 · Android 客户端（stream-android）

Tsubasa 流模式的 Android MVP 客户端。基于固定版本的
[aiyou1124/yamabiko-android](https://github.com/aiyou1124/yamabiko-android)
`1073ee991c71ded6b790dd7a3aab9251f253a1c9` 移植，内置 Yamabiko `v313.05`
（commit `ae31ce7755e535a6d773ce695a1a6fff30d68308`）的 arm64 Go 核心绑定
`app/libs/yamabiko.aar`。本目录是权威源码树；根目录的
`scripts/build-stream-apk.sh` 负责构建与打包。

> 2026-12-27：版本已升到 Yamabiko `v313.05`（其 `go.mod` 固定 Tsubasa 伪版本
> `v1.313.6-0.20261227080004-14fe23b6c97e`，对应官方 08:04 UTC 重建归档）；`app/libs/yamabiko.aar`
> 已从 `ae31ce7` 重建并入库（SHA-256 `f1652bb23e7ec5d3663e5942895e3264520c6f92b957debc40922b482051d142`，
> `libgojni.so` `3b17ad4ad6dae6e2d482fd3fe25c5dd1b4636c2ac15cfecb8d66d54a45ba800a`），
> 适配了 313.05 新增的 `PacketFlow.ChangeSettings` 回调（App 侧忽略运行时策略改写，退出只走完整重连）。
> 本地单测 78/78、lint 0E/12W、`check-apk.sh` 79/79 通过；未签名发布、未真机回归。

| 项目 | 值 |
| --- | --- |
| 应用名 | Tsubasa 流模式 |
| release 包名 | `dev.reihard.tsubasa.stream` |
| debug 包名 | `dev.reihard.tsubasa.stream.debug`（与 release 共存） |
| versionCode / versionName | `<buildNumber>` / `313.05-<buildNumber>`，默认 100000 |
| SDK | minSdk 26 / targetSdk 35 / compileSdk 35 |
| ABI | `arm64-v8a` |
| 核心 | Yamabiko `v313.05`（Tsubasa `v1.313.6-0.20261227080004-14fe23b6c97e`），Go 1.27.5（上游 `go.mod` 要求） |

## 构建

在 WSL/Linux 中从本仓库根目录运行：

```bash
bash scripts/build-stream-apk.sh                 # debug + 单元测试 + lint
bash scripts/build-stream-apk.sh --all           # debug + release（无签名材料时为 unsigned）
bash scripts/build-stream-apk.sh --release --build-number 100001
bash scripts/build-stream-apk.sh --all --rebuild-core   # 先从固定上游重建 Go 核心 AAR
```

脚本把 `stream-android/` 复制到 `$HOME/.cache/tsubasa-stream-android/work`
（可用 `TSUBASA_STREAM_BUILD_DIR` 改）再构建，不修改仓库内源码；APK、
`SHA256SUMS`、`build-info.json`、`build-info.md` 输出到
`artifacts/stream-android/`。环境变量：`JAVA_HOME`（JDK 17）、
`ANDROID_HOME`（或 `ANDROID_SDK_ROOT`）、`ANDROID_NDK_HOME`（NDK
28.2.13676358）。本地 WSL 未设置时默认使用 `$HOME/tsubasa-tools/` 下的
JDK 17、Android SDK 与 Go。

默认使用仓库内 vendored 的 `app/libs/yamabiko.aar`（不需要 Go 或上游源码）。
`--rebuild-core` 时使用 `YAMABIKO_UPSTREAM`（否则若存在
`stream-android/.upstream/yamabiko` 就用它，否则按固定 commit 浅克隆到构建缓存
`$TSUBASA_STREAM_BUILD_DIR/upstream-yamabiko`，不写仓库源码树），校验
HEAD 必须等于 `ae31ce7755e535a6d773ce695a1a6fff30d68308`，在临时副本中运行
`scripts/build-core.sh` 重建 AAR 和依赖许可；`build-info.json` 的
`core.source` 会标明 `vendored` 或 `rebuilt`，并记录本次实际使用 AAR 的
SHA-256。

### 发布签名

签名材料不入库（`.gitignore` 已忽略 `*.jks` / `*.keystore` / `*.p12` /
`*.pem`）。两种方式：

1. 构建时签名：设置 `TSUBASA_STREAM_KEYSTORE`、`TSUBASA_STREAM_KEYSTORE_PASSWORD`、
   `TSUBASA_STREAM_KEY_ALIAS`，可选 `TSUBASA_STREAM_KEY_PASSWORD`（缺省同
   store password）；或设置 `TSUBASA_STREAM_KEYSTORE_BASE64` 代替 keystore
   路径（脚本解码到 0600 临时文件并在退出时删除）。Gradle 用这些环境变量配置
   release `signingConfig`，产出 `...-arm64-release.apk`。
2. 独立签名 job：不设置任何 `TSUBASA_STREAM_*`，`--all` 产出
   `...-arm64-release-unsigned.apk`，再由 CI 的 `apksigner` 签名并更新
   `SHA256SUMS` 与 `build-info.json` 的 `release` / `artifacts` 条目。

只设置了部分签名变量时脚本会报错退出；完全不设置时 release 为 unsigned。
release 固定 `debuggable=false`、`allowBackup=false`，`versionCode` 取
`--build-number` / `BUILD_NUMBER`。

## 安全与许可

- 配置（含密码的 Yamabiko TOML）用 Android Keystore 中的 AES-256-GCM 密钥加密，
  密文存于 `noBackupFilesDir/profile.v1`；`allowBackup=false`，云备份/设备迁移
  不包含该文件。密钥别名 `yamabiko-profile-v1`，不出 Keystore。
- 配置和错误详情不写日志、不进入 Intent / saved state / 通知；核心异常只映射为
  固定提示，不回显解析器输出（可能含密码）。
- 编辑页设置 `FLAG_SECURE`、关闭 autofill，并使用密码键盘类型。注意：编辑页仍是
  原始 TOML 文本编辑器，用户主动进入编辑时会看到自己配置中的密码；二维码导入
  的预览 UI 应由 stream-qr 做脱敏（见下）。
- `bundleLicenses` 任务把根目录 `LICENSE`、`NOTICE`、`third_party/**`（Tsubasa
  的 LICENSE/NOTICE）和 `app/libs/licenses/**`（Go 依赖许可）打进 APK 的
  `assets/LICENSE`、`assets/NOTICE`、`assets/third_party/**`、
  `assets/dependencies/**`。

## 相对基线的改动

- 包名/命名空间改为 `dev.reihard.tsubasa.stream`（debug 加 `.debug` 后缀），
  应用名改为 "Tsubasa 流模式"；release 构建类型显式关闭 debuggable / JNI
  debuggable，并支持环境变量注入的 release 签名。
- **VPN 生命周期**（`YamabikoVpnService.kt`、`TunnelPackets.kt`）：
  - 使用 `ConnectivityManager.registerDefaultNetworkCallback` 跟踪默认底层网络，
    通过 `VpnService.setUnderlyingNetworks` 同步给系统；默认网络实际切换时，
    在防抖（1s→2s→4s 上限）后自动重启 Go 核心并重建 TUN，而不是让旧 socket
    留在旧网络上。停止优先于重连；重连中 `VpnState` 显示
    "网络已切换，正在重新连接"。
  - 清理统一在 worker 的 `finally` 中完成：停止 Go 隧道、注销网络回调、移除
    前台通知、结束 `VpnSession`、`stopSelf()`；`onRevoke` / `onDestroy` /
    `DISCONNECT` 通知动作（包括连接尚未建立时）都能触发停止。
  - 通知：标题 "Tsubasa 流模式"，`CATEGORY_SERVICE`、`VISIBILITY_PRIVATE`、
    `FOREGROUND_SERVICE_IMMEDIATE`（API 31+），保留 "断开" 动作；状态在
    连接中/已连接/重连之间更新。
  - 连接期间的 TOML 仅保存在进程内 `VpnRequest`，用于网络切换后重启核心；
    不写日志、不落盘明文、不进 Intent。
- **二维码与剪贴板导入**（`enroll/EnrollPayload.kt`、`ProfileEditor.kt`）：
  - 线格式：`tsubasa-stream://enroll/v1/<base64url(zlib(TOML))>`，RFC 1950
    zlib、base64url（兼容带 padding）、UTF-8 TOML、解压后上限 256 KiB，严格校验尾随数据与解压比例。
  - 扫码使用内置 CameraX + 本地 ZXing 解码（`qr/` 目录），不依赖 Google Play Services；
    扫码与首页「粘贴配置码」共用同一解码与脱敏预览流程，**不自动保存、不自动连接**。
  - 配置合并调用 `RoutePolicy.merge()`（`RoutePolicy.kt`），只由 App 写入 `[route]` 与 `[names]`。
- 删除子目录内继承自基线的 `.github/workflows/android.yml`（GitHub 不执行子目录
  workflow，且本仓库的 CI 由根目录 workflow 负责）；`docs/updates.md` 改为说明。

## 分流策略（App 侧）

分流策略由 App 拥有，服务器生成的 TOML 只含连接/传输字段（`password`、`exits`/
`nodes`、`tun-addr`、`dns`、`fec`/`obfs`/`streams` 等）。连接时 App 把当前策略
合并成一份 TOML 交给 Yamabiko 核心（`ProfileEditor.mergedConfig()` →
`RouteToml.merge()`），合并结果只在进程内使用，不落盘明文、不进 Intent、不写日志。

| 模式 | 生成的 `[route]` |
| --- | --- |
| 全局 | `domestic = "none"`、`split = "client"`、`ipv6 = "block"` |
| CN 直连（首次使用默认） | `domestic = "cn"`、`split = "client"`、`ipv6 = "block"` |
| 自定义规则 | 用户规则生成 `rules`（`suffix`/`domain`/`keyword`/`list`，去向 `direct`/`proxy`/`block`）、可选 `direct` IPv4 CIDR，可选 `domestic = "cn"`；固定 `split = "client"`、`ipv6 = "block"` |

- **旧配置迁移**：旧服务器生成的配置带 `[route]` 与 `[names] enabled = false`。App
  启动或保存配置时发现 `[route]`/`[names]`，会把这两个表**原样**保留为“自定义规则”
  （`legacyRoute`/`legacyNames`，模式切到自定义），并把它们从连接配置中移出；密码、
  `exits`/`nodes`、`tun-addr`、`dns`、`fec`/`obfs`/`streams` 等其余行保持不变。迁移时
  先写策略、后写配置，进程中途退出会在下次启动重试，不会丢失旧规则。旧表在用户于
  编辑器中明确“改用可编辑规则”并保存之前一直原样输出（包括旧 `[route]` 自己的
  `split`/`ipv6`/`domestic` 值与旧 `[names]`）；替换后由 App 重新生成并强制
  `split = "client"`、`ipv6 = "block"`。
- **`[names]`**：新服务器配置不含 `[names]`。Yamabiko 只有启用名称台才会应用
  `route.rules` 的域名规则和名称探测，因此 App 为全局/CN 直连/可编辑自定义策略生成
  `[names] enabled = true`（全局模式下 `domestic = "none"` 且无直连网段，探测不会把
  任何名字判为直连）；旧 `[names] enabled = false` 只在旧自定义策略保留期间原样
  输出，切到其他模式或改用可编辑规则后即被 App 生成的 `[names]` 取代。
- **安全校验**：`RoutePolicy` 只接受它能精确校验的子集——域名仅 ASCII 字母/数字/
  连字符/点；`list` 仅 `https://`（拒绝 userinfo、片段、空白、引号、反斜杠、逗号）；
  直连 CIDR 仅 IPv4、前缀 1..32（拒绝 `/0`，会绕过全部隧道）；每类最多 256 条、
  单条规则最多 1024 字符、编辑器文本最多 64 KiB；渲染前对持久化的规则再次校验，
  合并后总大小不得超过 256 KiB。错误只显示固定文案与行号，不回显配置内容。
- **连接期间锁定**：首页“分流模式”选择与自定义规则编辑在连接中/断开中禁用，
  `ProfileEditor.setRouteMode()`/`saveCustomRoute()` 也检查 `VpnSession` 阶段并拒绝
  修改；需要先断开。
- **持久化**：模式、规则、直连 CIDR 和旧 `[route]`/`[names]` 存在 `SharedPreferences`
  `route-policy`（不含密码/服务器地址；`allowBackup=false`，不参与云备份/迁移）。
  连接配置（含密码）仍在 `ProfileStore` 的 Keystore AES-256-GCM 文件中。
- **界面**：首页新增“全局 / CN 直连 / 自定义规则”三个选项、当前策略说明和
  “编辑自定义规则”入口（对话框内两栏文本 + `domestic = "cn"` 开关）；扫码预览在
  检测到旧 `[route]`/`[names]` 时提示“保存后会迁移为自定义规则并原样保留”。
- 说明：`domestic = "cn"` 只使用内置中国 IPv4 网段表，不是域名库；`[apps]` 按应用
  分流与 `socks-listen` 在 VpnService 适配器模式下仍不支持。自定义 `list` 规则在
  Android 上只支持 `https://` 文本规则集，不支持本地侧车文件或 `.dat/.mrs/.srs`。

## 验证与已知限制

- 单元测试：`ProfileEditorTest`、`TunnelSettingsTest`、`VpnSessionTest`、
  `EnrollPayloadTest`、`EnrollPreviewTest`、`QrLuminanceDecoderTest`、
  `RoutePolicyTest`（分流模式/合并/旧配置迁移/非法规则/持久化编解码）；
  `lintDebug`；`assembleDebugAndroidTest` 只编译 instrumentation APK，
  **未在设备/模拟器上执行**。
- 真实 VPN 授权、TUN 路由、网络切换重连、通知交互、Keystore 加解密需要真机
  QA（由 stream-qa 完成）。
- 分流模式渲染/合并、旧配置迁移、非法规则与持久化编解码已由 JVM 单测覆盖；
  连接期间锁定在 `ProfileEditor`（ViewModel）与 UI 两层实现，未做 instrumentation
  测试。真机上的出口 IP、CN 直连、DNS/IPv6 不泄漏、名称规则与重连行为待 QA 验证。
- 未启用上游新增的 `DeriveKeys`/`PrimeKeys` 与 `SetMemoryLimit`（基线也未启用），
  不在本次 MVP 范围；如真机出现内存压力，后续再评估。
- 上游 Go 核心依赖图由 gomobile 绑定时的 `go get` 解析（详见
  `artifacts/stream-android/build-info.md` 与之前的基线报告）；核心源码提交固定。

## 许可

- 本目录根 `LICENSE` 为 PolyForm Noncommercial License 1.0.0（继承自
  yamabiko-android / Yamabiko 上游）；`NOTICE` 为 "Required Notice: Copyright
  2026 AFK-in-RL"。仅限非商业用途，分发时请保留 LICENSE、NOTICE 与
  `third_party/`、`app/libs/licenses/`。
