# Tsubasa 流模式 Android

自用的 Tsubasa 流模式方案，包含两部分：

- **服务器安装脚本**：固定 `tsubasa-tun 313.05`（启动参数固定 `-multi -firewall=false`），配置 systemd、TUN、NAT、独立设备凭据和客户端二维码。
- **Android APK**：基于 Yamabiko，扫码导入配置，使用 Android `VpnService` 连接 Tsubasa 流模式服务端。

> 当前方案只做 **Tsubasa streams**。早先的 WireGuard-over-Tsubasa、HY2-over-Tsubasa、VLESS、Exclave/SFA 等探索已经放弃，不再维护，也不在构建或发布路径中；仓库里的相关旧目录/文档仅作历史存档。

## 架构

```text
Android APK (Yamabiko / VpnService)
        │  Tsubasa streams: UDP transport, FEC, obfs, streams.tcp=true
        ▼
tsubasa-tun -mode server -streams  (TUN + NAT)
        │
        ▼
Internet
```

- 服务端默认监听 UDP `18447`，TUN `tsubasa-stream`，服务端地址 `10.10.0.1/24`。
- 每台设备由服务器脚本生成独立密码与隧道地址（`10.10.0.2` 起）。
- 服务器二维码只提供连接配置（地址、端口、密码、tun-addr、传输参数）；**分流策略由 App 决定**。
- App 首页是两级结构：**联网方式**为全局上网 / 中国直连（默认）；仅中国直连下显示
  **DNS 入口**（隧道默认 / 自建）与默认折叠的 **高级规则**（用户规则 + 直连 IPv4 CIDR）。
  连接期间不能切换。

## 当前状态（2026-12-27）

> 2026-12-27：版本锁已升级到 Tsubasa / Yamabiko **313.05**（Yamabiko `ae31ce7`，Tsubasa 伪版本
> `v1.313.6-0.20261227080004-14fe23b6c97e`，对应官方 08:04 UTC 重建归档），vendored AAR 已重建入库。
> 本地门禁（WSL2）：单测 **95/95**、lint **0 error / 8 warning**、服务端离线 **334 passed / 0 failed**、`check-apk.sh` debug **79/79**。
> **未签名发布**；313.05 + 双名单分流已在 Sony H8296 / Android 10 真机验证（私人 DNS 自动模式下国内直连、国外经出口）。下表中 310.34 时点的发布结论仍是历史记录。

| 项目 | 状态 |
| --- | --- |
| 服务器安装脚本 | 完成；离线测试 **334 passed / 0 failed**；固定 `-multi -firewall=false`；支持跨版本 `upgrade`；生成客户端 TOML 只含连接/传输字段（不含 `[route]`/`[names]`）；随服务端安装隧道内 DNS 转发器（`10.10.0.254:53`，无 DoT）并在 `doctor` 中检查 |
| Android 源码 | `stream-android/`；固定 Tsubasa **313.05** / Yamabiko **v313.05**；适配 `PacketFlow.ChangeSettings`；App 端联网方式/DNS 入口/高级规则与旧 `[route]`/`[names]` 拒绝已实现 |
| Debug APK | `artifacts/stream-android/tsubasa-stream-v313.05-100000-arm64-debug.apk`，SHA-256 `3224fa70b3f7d14b4519c9acf54fb993f91bd0cab0b86a249d64fd9fb8e82a6b`（debug 签名，仅测试） |
| 未签名 release | `artifacts/stream-android/tsubasa-stream-v313.05-100000-arm64-release-unsigned.apk`，SHA-256 `b70680cb914218c2ff660b37bbc7e40e13874fe25cbc0fe628e5448dfce4d794`；签名 release 待 CI 签名 job 或本地签名后产出 |
| 签名证书 | Tsubasa 现有发布证书，SHA-256 `03:BF:57:14:D7:19:8F:C5:DF:5B:11:26:2B:FF:E6:51:B3:31:2F:C8:74:07:F5:B4:C6:4A:A3:76:F6:FF:BD:02` |
| 测试 | 单元测试 **95/95** 通过；lint 0 errors / 8 warnings；instrumentation 仅编译未执行 |
| 真机验收 | 313.05 + 双名单分流已在 H8296 验证：全新安装默认即生效（国内 TTFB 0.04–0.16 s，google 204）；Wi-Fi↔蜂窝切换与自定义规则真机仍 NOT RUN |
| GitHub Actions | `.github/workflows/stream-android.yml` 在 313.05（`1de6991`，run `52085775575`）已全绿（prepare / core 重建 / build 均 success，分支构建 sign skipped） |
| 发布结论 | 审计/QA 当前 **NO-GO（不可对外发布）**：剩 P0 真机验收；P1 仓库根 LICENSE、GitHub environment 保护/CI 实跑证据 |

详细报告：[分流版独立审计](docs/design/stream-routing-app-policy.md)、[分流版独立 QA](docs/guide/stream-release.md)；此前基线：[独立审计](docs/guide/stream-release.md)、[独立 QA](docs/guide/stream-release.md)。

## 快速开始

### 1. 服务器安装

在支持 TUN 的 Linux 服务器（root）上：

```bash
# 先看将做什么，不写系统
sudo bash server/deploy-tsubasa-stream.sh install --dry-run --server-host vpn.example.net

# 正式安装（默认生成第一台设备 phone-01、客户端 TOML 和二维码 PNG）
sudo bash server/deploy-tsubasa-stream.sh install --server-host vpn.example.net

sudo bash server/deploy-tsubasa-stream.sh status
sudo bash server/deploy-tsubasa-stream.sh doctor

# 显示手机要扫的二维码（输出等同密钥，不要重定向到日志/聊天）
sudo bash server/deploy-tsubasa-stream.sh show-qr phone-01

# 增加另一台设备（独立密码和地址）
sudo bash server/deploy-tsubasa-stream.sh new-device tablet

# 卸载本脚本的全部资源（导出的客户端配置会保留，需手动销毁）
sudo bash server/deploy-tsubasa-stream.sh uninstall --dry-run
sudo bash server/deploy-tsubasa-stream.sh uninstall
```

完整说明、路径、防火墙与回滚见 [服务器安装指南](docs/guide/stream-server-install.md)。

### 2. Android 安装与连接

1. 安装 `artifacts/stream-android/` 下的正式签名 release APK（或自行构建，见下）。
2. 首次打开点 **“扫码连接”**，扫描服务器 `show-qr` 显示的二维码。
3. 确认服务器信息预览（不显示密码）→ **保存配置**。
4. 在首页选择 **联网方式**：**全局上网 / 中国直连（默认）**；中国直连下可按需设置
   **DNS 入口**（隧道默认 / 自建）与 **高级规则**。
5. 点 **连接 VPN** → 允许 Android VPN 授权。
6. 之后打开 App 直接点连接即可，无需再次扫码；切换联网方式或 DNS 入口前需先断开。

扫码内容为：

```text
tsubasa-stream://enroll/v1/<base64url(zlib(TOML))>
```

二维码等于密钥：不要截图、不要发到聊天或提交到仓库。配置由 Android Keystore AES-GCM 加密保存；APK 已关闭备份与调试。详细发布/签名说明见 [流模式发布与 CI](docs/guide/stream-release.md)。

### 分流模式

服务器只生成连接配置，路由策略由 App 保存并在连接时合并进有效 TOML。客户端与服务端需
**一起升级**，服务端升级后重新生成设备配置。

| 联网方式 | 行为 |
| --- | --- |
| 全局上网（GLOBAL） | 所有 IPv4 经服务器；`domestic="none"`、`split="client"`、`ipv6="block"`，无 `rules`；`[names] enabled=false` |
| 中国直连（CN_DIRECT，默认） | 内置双名单（`cn-proxy.txt` 25,874 条 → proxy，`cn-direct.txt` 8,701 条 → direct，已从 proxy 移除 85 个重叠域名）+ `domestic="cn"` 的 IP 兜底；`rules=[<用户规则>, "list,cn-proxy.txt,proxy", "list,cn-direct.txt,direct"]`、可选 `direct=[...]`；`[names] enabled=true` |

- **DNS 入口**（仅中国直连）：`隧道`（默认）把系统 DNS 指向出口服务器隧道网段内的转发器
  `10.10.0.254`，由 `server/deploy-tsubasa-stream.sh` 随服务端安装（纯 UDP 53，无 DoT）；
  `自建` 使用用户填写的 IPv4 解析器（纯 UDP 53、853 不提供 DoT）。Android 9+ Private DNS
  “自动”会把 `1.1.1.1`/`8.8.8.8` 升级为 DoT（TCP 853），核心会把 DoT 当普通 TCP 流经隧道
  送达，而名称台只读 UDP 53，名单因此不会生效；**不要使用 `10.10.0.1`**（313.05 mesh DNS
  `beside(own)`，会在任何规则之前被判直连）。
- **高级规则**（仅中国直连，默认折叠）：用户规则 `suffix`/`domain`/`keyword`/`list` →
  `direct`/`proxy`/`block`，以及直连 IPv4 CIDR，叠加在中国直连之上；渲染时排在两份内置名单
  之前，核心按最长后缀优先、等长时先写入者生效。独立的“自定义规则”模式已移除。
- **旧配置拒绝**：带 `[route]`/`[names]` 的旧服务端 TOML 会被拒绝，提示
  `该配置包含旧版服务端的 [route]/[names] 表，请升级服务端后重新生成配置。` 不再迁移或
  原样保留。
- 真机（Sony H8296，Android 10，Private DNS 自动）：全新安装默认策略下，国内站直连 TTFB
  0.04–0.16 s，国外站干净经出口，`google` 返回 204。
- `domestic="cn"` 是内置 IPv4 网段表（IP 级兜底），国内域名由内置双名单负责；`[apps]`
  按应用分流与 `socks-listen` 仍不支持。

名单来源与许可（MIT，v2fly/domain-list-community）及重新生成步骤见
[`stream-android/third_party/cn-direct-list/README.md`](stream-android/third_party/cn-direct-list/README.md)。

## 构建 APK

工具链：JDK 17、Android SDK 35、NDK `28.2.13676358`、Go 1.27.x；在 WSL Ubuntu 中可直接使用：

```bash
cd /mnt/e/DSH/Tsybasa开发/Tsubasa-Android
bash scripts/build-stream-apk.sh --all
```

产物写入 `artifacts/stream-android/`，并生成 `SHA256SUMS`、`build-info.json`、`build-info.md`。`--all` 同时构建 debug 与 release；无签名材料时 release 为 unsigned，设置以下环境变量可产出签名 release：

```text
TSUBASA_STREAM_KEYSTORE
TSUBASA_STREAM_KEYSTORE_PASSWORD
TSUBASA_STREAM_KEY_ALIAS
TSUBASA_STREAM_KEY_PASSWORD
```

（可选 `TSUBASA_STREAM_KEYSTORE_BASE64`）。签名材料不得提交到仓库。

## 仓库结构（当前方案）

| 路径 | 作用 |
| --- | --- |
| `stream-android/` | Android APK 源码树（`dev.reihard.tsubasa.stream`） |
| `server/deploy-tsubasa-stream.sh` | 服务器安装/升级/状态/卸载/二维码脚本 |
| `server/tests/test-deploy-tsubasa-stream.sh` | 服务器离线测试（310 项） |
| `scripts/build-stream-apk.sh` | APK 构建、测试、lint、APK 反查断言 |
| `versions.lock` | Tsubasa/Yamabiko/Android 工具链与证书指纹锁定 |
| `.github/workflows/stream-android.yml` | GitHub Actions 构建/签名发布 |
| `docs/guide/` | 服务器安装、发布与签名指南 |
| `docs/reviews/` | 速度测试、审计、QA 报告 |
| `tests/stream-release/` | 独立 QA 脚本（APK 反查、二维码 round-trip） |
| `artifacts/stream-android/` | 本地构建产物（被 gitignore 忽略） |

旧探索目录（如 `wg-android/`、`wg-src/`、`poc/` 及旧文档）仅为历史存档，**不再属于当前项目方案**。

## 关键约定

- 版本固定为 Tsubasa `313.05` + Yamabiko `v313.05`（commit `ae31ce7…`），只升级到经过测试的版本组合。
- 服务器二进制独立安装到 `/opt/tsubasa/tsubasa-stream/`，不会覆盖旧的 `/opt/tsubasa/tsubasa-tun` 或其他服务。
- 服务端当前使用 `-obfs`、`-fec`、`-streams`；`-look quic` 尚未集成到安装脚本和 Android 客户端。
- 发布流程：GitHub Actions 的签名 secrets 只在受保护的 `release` job 中引用；正式发布必须来自受保护默认分支的 `stream-v*` tag，并校验证书指纹和 versionCode 单调。
- 服务器脚本支持 `--dry-run`；先在测试环境验证，再上线生产服务器。

## 许可

Yamabiko、Tsubasa 及本 Android 移植使用 **PolyForm Noncommercial 1.0.0**。允许个人研究/实验/非商业用途；商业用途需取得许可人的单独授权。APK 已随包携带 `LICENSE`、`NOTICE`、`third_party/` 及 Maven/Go 依赖许可；请保留 `Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)`。仓库根 `LICENSE` 尚未补齐（审计 P1）；详细义务见 [审计报告](docs/guide/stream-release.md)。
