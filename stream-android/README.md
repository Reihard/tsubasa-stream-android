# Tsubasa 流模式 · Android 客户端（stream-android）

Tsubasa 流模式的 Android MVP 客户端。基于固定版本的
[aiyou1124/yamabiko-android](https://github.com/aiyou1124/yamabiko-android)
`1073ee991c71ded6b790dd7a3aab9251f253a1c9` 移植，内置 Yamabiko `v313.43`
（commit `00dd9aa243f1be993000579da4210e8cdd2ab021`）的 arm64 Go 核心绑定
`app/libs/yamabiko.aar`。本目录是权威源码树；根目录的
`scripts/build-stream-apk.sh` 负责构建与打包。

> 2026-12-29：版本已升到 Tsubasa / Yamabiko `313.43`（Go 模块 `v1.313.43`）；
> `app/libs/yamabiko.aar` 已从 `00dd9aa` 重建并入库（SHA-256
> `c68bf31eee5451910aec3882e550aa06e8e0a5e7ed4f9014058773a14186996e`，7,265,045 B，
> `libgojni.so` `d0a65852c9faf35948159ed5b40236657c73b388c55d9e12f8c390c8e272874d`）。
> 适配了 313.05 新增的 `PacketFlow.ChangeSettings` 回调（App 侧忽略运行时策略改写，退出只走完整重连），
> 以及 313.43 mobile 绑定的 `Mobile.TunnelControl` 返回类型变更（`*mobile.Answer{Status, Body}`）。
> 本地单测 81/81、lint 0E/12W、`check-apk.sh` debug 79/79 与 signed release 78/78 通过。
> 真机（Sony H8296，Android 10，Private DNS 自动）的默认策略验证记录见“分流策略”；该记录采集于
> 313.05 时期，313.43 本次发布提供的是本地门禁结果（见 `artifacts/stream-android/build-info.md`）。

| 项目 | 值 |
| --- | --- |
| 应用名 | Tsubasa 流模式 |
| release 包名 | `dev.reihard.tsubasa.stream` |
| debug 包名 | `dev.reihard.tsubasa.stream.debug`（与 release 共存） |
| versionCode / versionName | `<buildNumber>` / `313.43-<buildNumber>`；构建脚本默认 100000，CI 默认取 `versions.lock` 的 `version_code_default=100002` |
| SDK | minSdk 26 / targetSdk 35 / compileSdk 35 |
| ABI | `arm64-v8a` |
| 核心 | Yamabiko `v313.43`（Tsubasa `v1.313.43`），Go 1.27.5（上游 `go.mod` 要求） |

## 构建

在 WSL/Linux 中从仓库根目录运行：

```bash
bash scripts/build-stream-apk.sh                 # debug + 单元测试 + lint
bash scripts/build-stream-apk.sh --all           # debug + release（无签名材料时为 unsigned）
bash scripts/build-stream-apk.sh --release --build-number 100002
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
HEAD 必须等于 `00dd9aa243f1be993000579da4210e8cdd2ab021`，在临时副本中运行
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
- **二维码导入接口（留给 stream-qr）**：
  - 线格式：`tsubasa-stream://enroll/v1/<base64url(zlib(TOML))>`，RFC 1950
    zlib、base64url 无 `=` padding（解码端兼容带 padding）、UTF-8 TOML、解压后
    上限 256 KiB。
  - `app/src/main/java/dev/reihard/tsubasa/stream/enroll/EnrollPayload.kt`：
    `EnrollPayload.looksLikeEnrollment(raw)` 与 `EnrollPayload.decode(raw)`；
    目前 `decode` 是 TODO 桩，对合法前缀返回 "扫码导入尚未启用"。
  - `ProfileEditor.importEnrollment(raw)`：解码成功后复用现有
    `edit(toml)` 打开预览/编辑页，**不自动保存、不自动连接**；失败只设置固定
    错误文案。
  - `MainActivity.importScannedEnrollment(raw)`：供 stream-qr 的扫码 Activity
    回调调用；`MainActivity` 中已标注 TODO 位置（注册本地扫码 launcher）。
    stream-qr 需要：本地扫码（不依赖 Play Services、不上传图片）、按上述格式
    实现 `decode`（含 zip-bomb/尾随数据/校验和防护，严格 UTF-8，`checkProfile`
    校验）、以及保存前的服务器预览 UI（脱敏、不显示密码）。
- 删除子目录内继承自基线的 `.github/workflows/android.yml`（GitHub 不执行子目录
  workflow，且本仓库的 CI 由根目录 workflow 负责）；`docs/updates.md` 改为说明。

## 分流策略（App 侧）

分流策略由 App 拥有，服务器生成的 TOML 只含连接/传输字段（`password`、`exits`/
`nodes`、`tun-addr`、`dns`、`fec`/`obfs`/`streams` 等）。连接时 App 把当前策略
合并成一份 TOML 交给 Yamabiko 核心（`ProfileEditor.mergedConfig()` →
`RouteToml.merge()`），合并结果只在进程内使用，不落盘明文、不进 Intent、不写日志。

客户端与服务端必须**一起升级**：服务端升级后重新生成设备配置，App 只接受不含
`[route]`/`[names]` 的连接配置；带旧表的配置会被拒绝（见“旧配置拒绝”）。

首页“联网方式”二选一，全新安装默认 **中国直连**；仅中国直连下显示“DNS 入口”和默认折叠的
“高级规则”。独立的“自定义规则”模式已移除，用户规则改为叠加在中国直连之上的高级规则。

| 联网方式 | 生成的 `[route]` | 生成的 `[names]` |
| --- | --- | --- |
| 全局上网（GLOBAL） | `domestic = "none"`、`split = "client"`、`ipv6 = "block"`，无 `rules` | `enabled = false`（关闭名称台：全部流量走隧道，不做名称探测） |
| 中国直连（CN_DIRECT，默认） | `domestic = "cn"`、`split = "client"`、`ipv6 = "block"`、`rules = [<用户规则>, "list,cn-proxy.txt,proxy", "list,cn-direct.txt,direct"]`，可选 `direct = [<用户直连 CIDR>]` | `enabled = true`（`auto` 保持核心默认开启，作为两份名单都未覆盖域名的兜底） |

- **高级规则（仅中国直连，默认折叠）**：用户规则支持 `suffix`/`domain`/`keyword`/`list`，
  去向 `direct`/`proxy`/`block`；另可填写直连 IPv4 CIDR。它们**叠加在中国直连之上**，
  渲染时排在两份内置名单之前（`[route].rules = [<用户规则>, "list,cn-proxy.txt,proxy",
  "list,cn-direct.txt,direct"]`）。核心按最长后缀优先；等长时先写入的规则生效，因此用户规则
  可以覆盖同后缀长度的内置名单项。`direct` 只生成用户填写的 CIDR，不影响内置名单。
- **CN 直连的内置双名单（Exclave 式）**：App 内置两份 v2fly `domain-list-community` 名单
  （MIT，来源与许可见 `third_party/cn-direct-list/`）：中国域名直连名单 `cn-direct.txt`
  （`geosite:cn` 展平，8,701 条）与国外域名走隧道名单 `cn-proxy.txt`（`geolocation-!cn`
  展平，25,874 条，已剔除与直连名单重叠的 85 个域名）。连接时由
  `DirectList.installReferenced()` 原子复制到核心状态目录，再以 `list,cn-proxy.txt,proxy`、
  `list,cn-direct.txt,direct` 两条规则交给核心，国外名单在前。名单重新生成步骤见
  `third_party/cn-direct-list/README.md`。核心对后缀规则按**最长后缀优先、等长先写者优先**
  判定（用户规则在前，其后是国外名单、直连名单）；两份名单都未覆盖的域名再走
  `names.auto` 探测与内置中国 IPv4 网段表，其余走隧道。两份名单都是必需的：只有直连名单时，
  `google.com`/`youtube.com`
  这类不在名单里的域名会落到探测，而探测的判据是"答案里任一 IP 落在中国 IP 表"——
  Google 从国内视角会解析出国内可达的节点，于是被判为国内、去问国内解析器并拿到污染
  地址（2026-12-27 真机实证，`/names` 决策记录 `verdict:direct asked:domestic`）。
  名单优先后，国内站直连（TTFB 0.04–0.16 s），国外站不再被探测误判。
- **DNS 入口（Private DNS 对策，仅“中国直连”下显示，二选一）**：Android 9+ 默认的
  "自动"私人 DNS 模式会把 VPN 下发的 `1.1.1.1`/`8.8.8.8`（以及提供 DoT 的阿里
  `223.5.5.5`）升级为 DNS-over-TLS（TCP 853）。DoT 是一条 TCP 流，核心会像任何流量一样
  把它经隧道送达，而名称台只读取明文 UDP 53——于是名单规则永远不会被执行。App 无权修改
  该系统设置，只能决定**下发给系统的解析器地址**（配置里的 `dns` 行保持不变）：
  - **默认（PUBLIC）**：系统 DNS 指向不提供 DoT 的公共解析器 UltraDNS（Vercara）
    `156.154.70.1` 与 `156.154.71.1`（纯 UDP 53）。核心把查询**经隧道**送到服务器，
    由服务器向上游解析——不会被沿途污染，也不会被 Android 升级为 DoT。**不需要服务端
    转发器**：`server/deploy-tsubasa-stream.sh` 的 `install` 默认不再安装转发器。
  - **自建（CUSTOM）**：用户填一个**自己服务器上的公网 IPv4**（任意解析器，只要 53 端口
    以明文 UDP 回答、853 不提供合法 DoT 证书）。App 把系统 DNS 指向它，查询由手机**直连**
    该地址、**不进隧道**，出口 IP 不会出现在 DNS 查询中。名单未覆盖的域名会被原样转发到
    系统提问的那个地址。
  - 旧版本持久化的 `tunnel` / `config` 值一律解码为**默认（PUBLIC）**。
  - 服务端转发器改为**可选**：`install` 默认不安装；`upgrade` 保留已安装的；`--dns-forwarder`
    显式安装旧式隧道内转发器（`10.10.0.254:53`，`tsubasa-stream-dns-addr.service` /
    `tsubasa-stream-dns.service`）；`--no-dns-forwarder` 只移除带脚本标记的文件。
  - 全局上网没有名称规则，始终直接下发 `dns` 里的地址（全部流量走隧道，DoT 与否无关）。
  多 DNS 交叉验证在此不成立：实测从国内直发 UDP 53 时，Quad9/OpenDNS/AdGuard/Cloudflare/
  Google 对 `www.google.com` 的回答全部被沿途污染为 Facebook/Twitter 的 IP，投票会一致
  选中污染结果。正确的做法是按域名归属选择解析器（直连名单 → 国内解析器；其余 → 隧道内
  的干净解析），这正是名称台现在的分工。
- **真机验证（Sony H8296，Android 10，Private DNS 自动，313.05 时期）**：全新安装默认策略
  （中国直连 + 当时默认的“隧道”DNS 入口）下，国内站直连 TTFB 0.04–0.16 s，国外站干净经出口，
  `google` 返回 204。313.43 本次发布提供的是本地门禁结果（`artifacts/stream-android/build-info.md`）。

- **旧配置拒绝**：旧服务端生成的配置可能带 `[route]`/`[names]`。App 在导入、保存或连接
  校验时一旦发现这两个表，就**拒绝**该配置并提示：
  `该配置包含旧版服务端的 [route]/[names] 表，请升级服务端后重新生成配置。`
  不再迁移、保留或原样输出旧路由表；请客户端与服务端一起升级，升级服务端后重新生成设备
  配置并重新导入。
- **`[names]`**：新服务器配置不含 `[names]`。Yamabiko 只有启用名称台才会应用
  `route.rules` 的域名规则，因此中国直连生成 `[names] enabled = true`；全局上网没有名称
  规则，生成 `[names] enabled = false`，省掉每个域名首次解析的探测等待。
- **安全校验**：`RoutePolicy` 只接受它能精确校验的子集——域名仅 ASCII 字母/数字/
  连字符/点；`list` 仅 `https://`（拒绝 userinfo、片段、空白、引号、反斜杠、逗号）；
  直连 CIDR 仅 IPv4、前缀 1..32（拒绝 `/0`，会绕过全部隧道）；每类最多 256 条、
  单条规则最多 1024 字符、编辑器文本最多 64 KiB；渲染前对持久化的规则再次校验，
  合并后总大小不得超过 256 KiB。错误只显示固定文案与行号，不回显配置内容。
- **连接期间锁定**：首页“联网方式”“DNS 入口”选择与“高级规则”编辑在连接中/断开中禁用，
  `ProfileEditor` 也检查 `VpnSession` 阶段并拒绝修改；需要先断开。
- **持久化**：联网方式、DNS 入口、用户规则与直连 CIDR 存在 `SharedPreferences`
  `route-policy`（不含密码/服务器地址；`allowBackup=false`，不参与云备份/迁移）。
  连接配置（含密码）仍在 `ProfileStore` 的 Keystore AES-256-GCM 文件中。
- **界面**：首页为两级结构——“联网方式”二选一（全局上网 / 中国直连，默认中国直连）；
  仅中国直连下显示“DNS 入口”（默认 / 自建）和默认折叠的“高级规则”（用户规则 +
  直连 IPv4 CIDR）。扫码预览或保存检测到旧 `[route]`/`[names]` 时直接拒绝，并提示升级
  服务端后重新生成配置。
- 说明：`domestic = "cn"` 使用核心内置的中国 IPv4 网段表（IP 级兜底），国内**域名**由
  App 内置名单负责；两者配合，缺一不可（只靠 IP 表会把海外 CDN 的国内站点送去代理，
  只靠域名表接不住不查 DNS 直连 IP 的流量）。`[apps]` 按应用分流与 `socks-listen`
  在 VpnService 适配器模式下仍不支持。用户自定义的 `list` 规则在 Android 上只支持
  `https://` 文本规则集，不支持本地侧车文件或 `.dat/.mrs/.srs`（内置名单是 App 自身
  资源，不受此限制）。

## 验证与已知限制

- 单元测试：`ProfileEditorTest`、`TunnelSettingsTest`、`VpnSessionTest`、
  `EnrollPayloadTest`、`EnrollPreviewTest`、`QrLuminanceDecoderTest`、
  `RoutePolicyTest`（联网方式/DNS 入口/用户规则合并/旧表拒绝/非法规则/持久化编解码）、
  `DirectListTest`（内置名单的原子安装/幂等/损坏替换/失败清理）；
  `lintDebug`；`assembleDebugAndroidTest` 只编译 instrumentation APK，
  **未在设备/模拟器上执行**。
- 真实 VPN 授权、TUN 路由、网络切换重连、通知交互、Keystore 加解密需要真机
  QA（由 stream-qa 完成）。
- 分流策略渲染/合并、旧表拒绝、非法规则与持久化编解码已由 JVM 单测覆盖；
  连接期间锁定在 `ProfileEditor`（ViewModel）与 UI 两层实现，未做 instrumentation
  测试。真机已验证全新安装默认策略（中国直连 + 当时默认的“隧道”DNS 入口，313.05 时期）：国内站直连 TTFB 0.04–0.16 s、
  国外站干净经出口、`google` 204；其它联网方式/DNS 入口组合、DNS/IPv6 不泄漏、名称规则
  与重连行为仍待 QA 验证。
- 未启用上游新增的 `DeriveKeys`/`PrimeKeys` 与 `SetMemoryLimit`（基线也未启用），
  不在本次 MVP 范围；如真机出现内存压力，后续再评估。
- 上游 Go 核心依赖图由 gomobile 绑定时的 `go get` 解析（详见
  `artifacts/stream-android/build-info.md` 与之前的基线报告）；核心源码提交固定。

## 许可

- 本目录根 `LICENSE` 为 PolyForm Noncommercial License 1.0.0（继承自
  yamabiko-android / Yamabiko 上游）；`NOTICE` 为 "Required Notice: Copyright
  2026 AFK-in-RL"。仅限非商业用途，分发时请保留 LICENSE、NOTICE 与
  `third_party/`、`app/libs/licenses/`。
