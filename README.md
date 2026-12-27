# Tsubasa Stream for Android

**English** — [README.en.md](README.en.md)

**Tsubasa Stream for Android** 是一个非官方的 Android `VpnService` 客户端，用来连接你自己部署的 **Tsubasa 流模式（streams）** 出口。基于上游 [Yamabiko](https://github.com/AFK-in-RL/yamabiko) `mobile` 核心（当前固定 **`v313.05`**）与 [Tsubasa](https://github.com/AFK-in-RL/tsubasa)（**`313.05`**），附带一份面向 Debian 12/13 的服务端一键部署脚本。

> **实验性项目，非商业许可证（PolyForm Noncommercial 1.0.0）。**
> - **当前已发布的稳定产物仍是 [`v0.1.0`](https://github.com/Reihard/tsubasa-stream-android/releases/tag/v0.1.0)**（核心 `310.34`，曾在 Sony H8296 / Android 10 单机验证）。`v0.1.0` 的 APK 与 Release 不会被覆盖或删除。
> - **`main` 分支当前为 `313.05` 开发预览版**：本地构建、单测 **78/78**、lint **0 error**、服务端脚本离线测试 **334/334**、APK 反查 **79/79** 均已通过，但 **313.05 的 Android 真机回归尚未执行（NOT RUN）**。欢迎下载源码自行构建测试，但不建议未测试就当作日常主力生产工具。
> - 本仓库与上游 `AFK-in-RL` 无隶属关系，不是官方客户端。

---

## 一、这次更新改了什么：为什么放弃嵌套 HY2 / WireGuard，专注纯 streams

早期探索阶段我们测试过 **WireGuard over Tsubasa**、**HY2（Hysteria2）套在 Tsubasa packet 隧道里**、以及 **VLESS Reality 直连**。经过一段时间对比后，我们把公开路线彻底收敛为 **纯 Tsubasa streams（服务端直接访问目标网站）**：

```text
手机 App（VpnService TUN + App 侧分流）
    │  本地终结 TCP ── streams 流 + FEC 纠错 + 外层混淆/伪装（UDP 承载）
    ▼
你的服务器（tsubasa-tun -mode server -streams）
    │  在服务器本机重新开一条 TCP，直接连接目标网站
    ▼
YouTube / Google / GitHub 等目标
```

### 1. 为什么服务端不再跑 HY2 / VLESS / WireGuard 来“二跳”

- **到服务器直接出网就是最短路径**：streams 在客户端就终结了 TCP，跨过公网的是 Tsubasa 流协议（自带 FEC 抗丢包）；到达服务器后才重新建立本地 TCP 去连 YouTube。两段 TCP 互相独立，公网丢包不再触发跨越 150 ms 以上 RTT 的内层 TCP 重传。
- **如果在隧道里再套 HY2 或 WireGuard（packet 模式）**，隧道只是把 UDP/IP 包原样搬运，内层协议的拥塞控制和重传仍然横跨整个公网；再套 VLESS（TCP）则是多一层进程转发和拥塞叠加。

### 2. 同一条线路上的实测对比（150 ms RTT）

2026-12-27 在同一台客户端机器、同一线路上交错轮换各测 5 轮（每轮 30 MB Cloudflare 下载 + YouTube 首页）：

| 方案 | 下载速度均值 | YouTube 首页首字节延迟（TTFB）/ 总耗时 |
| --- | --- | --- |
| **纯 streams（312.25 双端）** | **14.21 MB/s** | **0.41–0.50 s / 0.62–0.71 s**（稳定） |
| **HY2 套在 Tsubasa packet 隧道里** | 5.61 MB/s（慢 2.5 倍） | 0.51–0.55 s / 1.07–1.43 s |
| **VLESS Reality 直连** | 2.84 MB/s（慢 5 倍） | 0.90–3.10 s（剧烈抖动） / 2.53–5.85 s |
| **HY2 直连（UDP）** | 1.25 MB/s（慢 11 倍） | 0.62–1.04 s / 2.15–3.09 s |

服务端也升到 **313.05** 后（双端 313.05，用 GitHub 22.4 MB 资产避免 Cloudflare 测速端点的 1 小时 429 限流）：交错 5 轮均值 **10.72 MB/s**，YouTube 5/5 HTTP 200、TTFB **0.44–0.49 s**、总耗时 **0.65–0.71 s**；同时段 HY2 套隧道为 4.94 MB/s、VLESS Reality 为 2.32 MB/s。

### 3. 为什么跟到上游 313.05

- **断流与休眠恢复能力跨代升级**：313.05 双端支持最长约 **1 天**的断网/休眠会话保留（旧版无流量约 2 分钟就会判定死亡并重置所有已打开连接），以及 1-RTT 建连、`tail-repair` 尾部丢包修复、更高效的新一代 FEC。详细原理与 `tsubasa` 伪版本锁定原因见 [`docs/design/why-streams-313.md`](docs/design/why-streams-313.md)。
- **原生支持“借域名做伪装”`look = "quic"`**（可选）：客户端握手模拟 Chrome 的 HTTP/3 连接，对外显示你指定的域名（如 `www.fastly.com`），陌生人探测会自动回落到对方真实网站（由真实网站出示证书）——**不需要自己买域名、不需要改 DNS 解析、不需要申请 SSL 证书**。实测开启后与 `-obfs` 速度几乎无差别（详见演进文档）。

---

## 二、功能与边界

| 项目 | 说明 |
| --- | --- |
| 包名 | release：`dev.reihard.tsubasa.stream`；debug：`dev.reihard.tsubasa.stream.debug`（可与 release 共存） |
| 版本与 ABI | `versionName` = `313.05-<versionCode>`，`minSdk 26` / `targetSdk 35`，仅 `arm64-v8a` |
| 配置入口 | 扫码（CameraX + 本地 ZXing，不依赖 Play Services）、TOML 文件、`tsubasa-stream://enroll/v1/...` 剪贴板配置码、手动编辑 |
| 凭据保护 | Android Keystore AES-256-GCM 加密保存连接 TOML；`allowBackup=false`；分流策略单独存放（不含密码/服务器地址） |
| 分流（App 侧） | 全局 / CN 直连（默认）/ 自定义规则（`suffix`/`domain`/`keyword`/`list` + 直连 IPv4 CIDR）。服务器只发连接配置，App 连接时合并 `[route]`/`[names]`；连接期间锁定切换 |
| 服务端 | 固定 `tsubasa-tun 313.05` + SHA-256 强校验；独立 systemd 服务、独立 nft 表 `inet tsubasa_stream`、独立 sysctl 文件；每设备独立密码与独立 `tun-addr`；支持跨版本原地 `upgrade` |

**明确不做的：**
- **不是 WireGuard 客户端**，也不部署 WireGuard、HY2、VLESS、sing-box。
- **不支持按应用分流 `[apps]` 和本地 SOCKS 监听 `socks-listen`**（上游在系统适配器模式下禁用它们）。
- `transport` 固定使用 `udp`（上游系统适配器模式只支持 UDP；313.05 已移除独立的 `tcp` 传输通道，UDP 受限场景可在核心允许的模式下用 `faketcp-auto`）。

---

## 三、服务端部署与升级（重要安全说明）

### 为什么脚本强制 `-firewall=false` 和 `-multi`

313.05 上游给服务端新增了 `-firewall` 参数且**默认开启（`true`）**：它会自建额外 nft 表、往宿主机拒绝链插规则，**还会接管宿主机当前空闲的 UDP 端口**（用于被封端口切换）。如果服务器上还跑着其他 VPN 或 UDP 服务，这可能互相干扰。

因此本项目的 `server/deploy-tsubasa-stream.sh` **强制加上 `-firewall=false`**：网络转发与防火墙规则**只**由脚本自己的 `table inet tsubasa_stream` 负责，不碰宿主机其他 nft/iptables 表、不接管任何其他 UDP 端口。

### 安装与升级命令

在服务器上以 root 执行（所有命令支持先加 `--dry-run` 预览；**绝不要用 `bash -x` 运行**，会打印密码）：

```bash
# 1. 安装（默认 UDP 18447，默认设备名 phone-01）
sudo bash server/deploy-tsubasa-stream.sh install --server-host 203.0.113.10 --dry-run
sudo bash server/deploy-tsubasa-stream.sh install --server-host 203.0.113.10

# 2. 自检与状态
sudo bash server/deploy-tsubasa-stream.sh status
sudo bash server/deploy-tsubasa-stream.sh doctor

# 3. 终端显示二维码（等同密码！不要截图、不要重定向到日志）
sudo bash server/deploy-tsubasa-stream.sh show-qr phone-01

# 4. 增加第二台设备（务必给每台设备独立凭据，不要多人共用 phone-01）
sudo bash server/deploy-tsubasa-stream.sh new-device tablet

# 5. 从旧版本（310.34 / 312.25）原地升级到 313.05（保留原密码、设备名、隧道 IP）
sudo bash server/deploy-tsubasa-stream.sh upgrade --dry-run
sudo bash server/deploy-tsubasa-stream.sh upgrade

# 6. 卸载（只删脚本自己的资源；已导出的 TOML/PNG 需自行销毁）
sudo bash server/deploy-tsubasa-stream.sh uninstall
```

完整哈希、目录权限与注意事项见 [`docs/guide/server-deploy.md`](docs/guide/server-deploy.md)。

> **多设备重要提醒**：不要让两台设备同时在线时共用同一个 `phone-01` 配置（相同 `tun-addr`）。streams 的 TCP 流互不影响，但非 streams 的 UDP/DNS 回程会发给“最近发包活跃”的会话，导致另一台设备 DNS/UDP 异常。多台设备请用 `new-device` 各配一套凭据。

---

## 四、客户端安装与构建

### 方式 A：下载已发布版本（v0.1.0，核心 310.34）

从 [Releases](https://github.com/Reihard/tsubasa-stream-android/releases/tag/v0.1.0) 下载 `tsubasa-stream-v310.34-100000-arm64-release.apk`，核对 `SHA256SUMS` 后安装。
注意：`v0.1.0` 服务端脚本是 310.34；313.05 服务端向下兼容 310/312 客户端（wire generation 310），但完整的新特性建议两端一致。

### 方式 B：自行构建当前 `main`（核心 313.05）

支持 **WSL / Linux (bash)**。需要 **JDK 17**、Android SDK Platform 35、Build-Tools 35.0.0（设置好 `JAVA_HOME`、`ANDROID_HOME`）。

```bash
# 使用仓库内已校验哈希的 vendored AAR，不需要 Go
bash scripts/build-stream-apk.sh                 # debug + 单测 + lint
bash scripts/build-stream-apk.sh --all           # debug + unsigned release

# 如需从固定上游源码重建核心 AAR：另需 Go 1.27.5 与 NDK 28.2.13676358
bash scripts/build-stream-apk.sh --all --rebuild-core
```

- 产物输出在 `artifacts/stream-android/`。
- debug 包名带 `.debug` 后缀，可与正式包共存；release 构建未提供项目固定证书 keystore 时输出 `-unsigned.apk`（构建脚本会断言签名证书 SHA-256 必须等于项目发布证书指纹，用自己的证书签 release 会在校验阶段被拒绝，自测请用 debug 或 unsigned）。
- 版本锁定来源：`versions.lock`。Yamabiko 固定 `v313.05`（commit `ae31ce7755e535a6d773ce695a1a6fff30d68308`），Tsubasa Go module 固定伪版本 `v1.313.6-0.20261227080004-14fe23b6c97e`（对应官方 2026-12-27 08:04 UTC 重建归档，含 `14fe23b` socket 修复；tag 对应的 `v1.313.5` 不含此修复，切勿改回）。
- vendored `app/libs/yamabiko.aar` 的 SHA-256 为 `f1652bb23e7ec5d3663e5942895e3264520c6f92b957debc40922b482051d142`（构建脚本强校验）。

---

## 五、安全与隐私要点

- **配置加密**：连接 TOML 用 Android Keystore 内 AES-256-GCM 密钥加密保存在 `noBackupFilesDir/profile.v1`；禁止云备份和设备迁移。
- **二维码 / TOML 等同密码**：不要截图发群、不要提交进仓库、不要用 `bash -x` 运行安装脚本。编辑配置原文的页面会明文显示密码（已设 `FLAG_SECURE` 并关闭 autofill），请勿在不可信环境打开。
- **无遥测与广告 SDK**：应用层源码无统计/崩溃上报/广告 SDK，不记录 `Log`/`println`；唯一网络流量来自隧道本身与自定义 `https://` `list` 规则的按需拉取。
- **域名伪装（`look = "quic"`）可选说明**：
  - 默认配置使用 `[fec] enabled=true`、`[obfs] enabled=true`、`[streams] tcp=true, udp=false`。
  - 如想尝试 Chrome QUIC 伪装（域名借名、无需证书），在 App 内进入配置编辑页，在**所有 `[xxx]` 小节之前的最顶部**加入：
    ```toml
    look = "quic"
    look-name = "developer.mozilla.org"
    ```
    并将 `[obfs]` 下的 `enabled` 改为 `false`（`look` 与 `obfs` 互斥，同时开启核心会报错）。
  - **切勿把 `look-name` 设为 `www.google.com` / `www.youtube.com` / `www.facebook.com`**：上游已确认部分网络看到去往这些名字的 QUIC 握手首包后会将去往该 IP+端口的上行阻断约 3 分钟。请选择支持 HTTP/3 且在你的网络不开代理也能正常打开的域名。该模式在 Android 上尚未真机验证（NOT RUN）。

---

## 六、验证状态与已知限制

**已执行并通过：**
- 本地 WSL 构建：Yamabiko `v313.05` 从 pinned commit 重建 AAR 成功；Android 单测 **78/78**，lint **0 error / 12 warning**。
- 服务端脚本离线测试（含跨版本 `upgrade`、`-firewall=false` 断言、哈希拒绝测试）：**334 passed / 0 failed**；`shellcheck -S warning` 无告警。
- `tests/stream-release/check-apk.sh` 对 313.05 debug APK 反查：**79/79 PASS**。
- Linux 桌面核心（`mode="proxy"`）连接服务器 313.05 的跨版本互通、吞吐与 HTTP/3 回退行为：已实测。
- `v0.1.0`（310.34）在 **Sony H8296 / Android 10** 上做过真机验证：扫码、连接、稳定性、CN 直连与全局对照、相机扫码全链路；Wi-Fi 关→开在 debug 包上验证通过。

**尚未验证（NOT RUN，请勿当作已验证特性）：**

| 项目 | 当前状态 |
| --- | --- |
| **313.05 Android 真机回归** | **未执行（NOT RUN）**。`main` 分支的 313.05 尚未在手机上安装连接过 |
| 空闲 CPU / 电量（上游 #3 修复） | 310.34 在 Android 实测空闲占用约 16% 单核；上游称 312.25+ 已修复，**313.05 在 Android 上的效果待真机实测** |
| Wi-Fi ↔ 蜂窝切换 | **未测**。当前 App 在默认网络切换时会经防抖重启 Go 核心并重建 TUN（保留计费状态用 `setUnderlyingNetworks` 同步）；核心自带的“切网不重启自愈”在 Android 上尚未验证 |
| `exitGrace=3s` 行为 | 上游自 312.25 起：出口暂时不通时 `StartTunnel` 也会在 3 秒后返回成功，App 可能短暂显示“已连接”但无流量，需真机观察 |
| 自定义规则模式 / DNS 与 IPv6 泄漏 | 逻辑有 JVM 单测覆盖，真机泄漏检查**未测**（策略生成 `ipv6 = "block"`，不等于实测无泄漏） |
| `new-device` 多端同时在线、`upgrade` 跨版本真机 | 离线测试通过；真机多设备并发未测 |
| `look = "quic"` 伪装 | Linux 桌面核心已实测可用；**Android App 真机未测** |
| Instrumentation 测试 | 仅编译通过，**未在设备/模拟器执行** |
| 设备与系统覆盖 | 仅 `arm64-v8a`；历史真机只在 Android 10 测过，Android 11+ 及其他 ROM 未测 |

---

## 七、致谢与许可证

- **[Yamabiko](https://github.com/AFK-in-RL/yamabiko)** 与 **[Tsubasa](https://github.com/AFK-in-RL/tsubasa)**（作者 AFK-in-RL）——核心与协议上游。
  许可证：**PolyForm Noncommercial License 1.0.0**。Required Notice: `Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)`。
- **[aiyou1124/yamabiko-android](https://github.com/aiyou1124/yamabiko-android)**（commit `1073ee991c71ded6b790dd7a3aab9251f253a1c9`）——Android `VpnService` 封装的移植起点。本仓库在此基础上修改了包名、VPN 生命周期、App 侧分流策略、扫码/剪贴板导入与安全存储，并新增了服务端部署脚本。
- 本仓库所有代码（含 AAR 与安装脚本）均采用 **[PolyForm Noncommercial License 1.0.0](LICENSE)**。仅限非商业用途；再分发须保留 `LICENSE` 与 `NOTICE`。商业用途需另行取得上游作者授权。
