# Tsubasa Stream for Android

**English** — [README.en.md](README.en.md)

一个自用的 Android VPN 客户端 + 一键服务器脚本，把 [Tsubasa](https://github.com/AFK-in-RL/tsubasa) 的 **streams** 模式带到手机上。
目标只有一个：**在国内的网络环境里，既快、又稳、又不容易被识别，同时国内网站不绕路。**

> 非官方第三方移植。核心引擎 [Yamabiko](https://github.com/AFK-in-RL/yamabiko) 与 Tsubasa 由 AFK-in-RL 维护；
> 本项目只做 Android 适配、服务端部署脚本和分流策略。

> 最新正式版：**313.43-100002** — [Release stream-v313.43-100002](https://github.com/Reihard/tsubasa-stream-android/releases/tag/stream-v313.43-100002)。

---

## 为什么做这个

### 出发点：换一种隧道

常见的做法是把 WireGuard、Hysteria2、VLESS 等协议**套**在一条 UDP 隧道里。它们在这条线路上表现并不好。
实测（同一条运营商线路、同一台服务器，交错 5 轮取均值）：

| 方案 | 30 MB 下载均值 | 首字节延迟 |
| --- | --- | --- |
| **Tsubasa streams** | **14.2 MB/s** | YouTube 0.41–0.50 s |
| HY2 套 Tsubasa packet 隧道 | 5.6 MB/s | 0.51–0.55 s |
| VLESS Reality 直连 | 2.8 MB/s | 0.9–3.1 s（抖动大） |
| HY2 直连 UDP | 1.25 MB/s | 0.62–1.04 s |

差距的根源不是协议牌子，而是**谁终结 TCP**。

- **packet 模式**（WireGuard / HY2 / VLESS 套隧道）：隧道原样搬 IP 包。手机到网站的那条 TCP 连接要跨越 150 ms 的隧道端到端存活，
  一丢包就得等端到端重传，线路一抖就崩。
- **streams 模式**：手机上的核心**在本地终结 TCP**，把数据变成流经隧道送到服务器，服务器**重新向目标网站开一条本地 TCP**。
  两段 TCP 各自独立，丢包由隧道自己的 FEC 修复，对上层几乎无感。到服务器后直接访问目标——这是最短路径，不需要再套任何协议。

这也是为什么本项目的服务端**不跑 sing-box、不需要域名和证书**：streams 模式下，到服务器就是终点。

### 必须解决的两件事

把 streams 搬到 Android 上，有两个在真机上才会暴露、而且绕不过去的问题。本项目的主要工作就在这里。

**1. 分流：国内网站不能绕美国**

手机不开隧道时百度 0.07 s 打开；开了隧道若所有流量都出国，百度要 1.3–2.6 s。
上游核心自带的"按 IP 归属探测"会把域名交给国外的 8.8.8.8 解析、看答案 IP 是否落在中国网段——
而今天的主流国内站点在海外都有 CDN 节点，从国外看，百度、QQ、淘宝都"像国外网站"，于是全部被送去绕美国。

**2. Android 私人 DNS 让分流名单根本不执行**

Android 9+ 默认的"私人 DNS：自动"会把 VPN 下发的 `1.1.1.1` / `8.8.8.8` **自动升级成 DNS-over-TLS（TCP 853）**。
DoT 是一条 TCP 流，核心把它当普通流量送进隧道；而分流判定只读取**明文 UDP 53** 的查询。
结果：名单加载了 34,575 条规则，一次都没用上。这个问题 App 无权修改（系统安全设置），只能从架构上绕。

### 设计原则：分流属于 App

服务器**只负责连接**：生成密码、地址、传输参数的二维码。**分流策略完全由 App 决定**，连接时才合并进有效配置。
这样做的好处是：同一台服务器，每台手机可以有自己的策略；换服务器不用重新配置分流；策略永远不会泄露到二维码里。

客户端与服务端**一起升级**，服务端升级后重新生成设备配置。因此 App 不做任何"迁移旧配置"的兼容逻辑——
带旧版路由表的配置会被明确拒绝并提示重新生成，而不是悄悄猜着兼容。

---

## 现在能做什么

### 首页只有两个决定

```
联网方式   [全局上网]  [中国直连 ✓]
DNS 入口   [默认 ✓]  [自建]            ← 只在"中国直连"下出现
▸ 高级规则（0 条）                       ← 默认折叠
```

| 联网方式 | 行为 |
| --- | --- |
| **全局上网** | 所有流量经服务器，DNS 直接在隧道内解析，没有任何分流判定。 |
| **中国直连**（默认） | 内置**两份**域名名单决定去向：国外大站 → 经服务器；国内站点 → 直连。两者都不命中的，交给核心按 IP 归属兜底。 |

**为什么是两份名单**：只有"国内直连名单"时，`google.com` / `youtube.com` 会被核心探测误判成国内站（它们在中国有可达节点），
然后被送去问国内 DNS 拿到污染地址。所以先把 25,874 个国外域名**显式标为走隧道**，再把 8,701 个国内域名标为直连，
两条都排在核心探测之前。名单来自 [v2fly/domain-list-community](https://github.com/v2fly/domain-list-community)（MIT，与 sing-box 的 `geosite:cn` 同源），随 APK 打包，离线可用。

### DNS 入口：绕开 Android 私人 DNS

既然系统会把 VPN 的 DNS 升级成 DoT，那就给系统一个**它无法升级**的地址——一个只回明文 UDP 53、853 端口不开的解析器。

- **默认**：系统 DNS 指向两个不提供 DoT 的公共解析器——UltraDNS（Vercara）`156.154.70.1` + `156.154.71.1`，纯 UDP 53。
  核心把查询**经隧道**送到服务器，由服务器向上游解析；查询不会被污染，也不会被升级。**服务器不需要任何转发器**，装完即用。
- **自建**：填一个**你自己服务器上的公网 IPv4**（任意解析器，只要 53 端口以明文 UDP 回答、853 不提供合法 DoT 证书）。
  查询由手机**直连**该地址、不进隧道，出口 IP 不会出现在 DNS 查询中。

旧版本保存的 `tunnel` / `config` 值会解码为"默认"。服务器脚本的 DNS 转发器改为**可选**：`install` 默认不安装，
`upgrade` 保留已安装的；`--dns-forwarder` 显式安装，`--no-dns-forwarder` 只移除脚本带标记的文件。

**DNS 真实的分工**（这部分由核心完成，不需要配置）：命中国内名单的域名 → 阿里 `223.5.5.5` / 腾讯 `119.29.29.29` 直连解析，
拿到国内 CDN 的本地 IP；其余域名 → 经隧道以明文 UDP 53 到达默认公共解析器，拿到干净 IP。国内域名用国内 DNS、国外域名用国外 DNS，各走各的。

### 高级规则：给名单打补丁

内网域名、名单判错的站点、想屏蔽的域名——在折叠的"高级规则"里写几条就行，**叠加在中国直连之上**，不用切换整个模式。

- 规则：`suffix,example.com,direct` · `domain,host.example.com,proxy` · `keyword,ads,block` · `list,https://…/rules.txt,direct`
- 直连 IPv4 CIDR：`10.0.0.0/8`
- 去向：`direct` 直连 / `proxy` 经服务器 / `block` 拒绝解析
- **用户规则渲染在内置名单之前**。核心按"最长后缀优先，等长先写先赢"，所以你写的规则能覆盖名单里的同名条目。

真机实测：加一条 `suffix,bilibili.com,proxy`，B 站立刻从直连改为经服务器，核心决策记录写明依据是你的规则。

### 其他

- 扫码 / 导入 TOML / 粘贴配置码三种导入方式；配置用 Android Keystore AES-GCM 加密保存，不显示密码，不进备份。
- 服务端脚本：`install` / `upgrade` / `status` / `doctor` / `new-device` / `show-qr` / `uninstall`，全部支持 `--dry-run`。
  只管理自己的 `tsubasa-stream` 资源，不动服务器上的其它服务；`doctor` 自检覆盖服务、防火墙、TUN、DNS 与许可
  （默认安装不再装转发器；显式启用可选转发器时，还会检查它是否在听、能否应答、是否开了 DoT）。
- 核心已升级到 Tsubasa / Yamabiko **313.43**（Yamabiko commit `00dd9aa…`）；保留 313.05 的 `PacketFlow.ChangeSettings` 适配，
  网络切换时核心可自行重连续传。

---

## 真机数据

> 下表是 **313.05 时期**的真机测量，保留作为历史数据；313.43 的本地门禁见[构建](#构建)与发布说明。

Sony H8296 · Android 10 · **私人 DNS 保持"自动"**（最难、也最真实的场景）

| 场景 | 结果 |
| --- | --- |
| 全新安装、零配置、直接连接 | 系统 DNS 自动指向隧道转发器；百度/淘宝/gov.cn 直连 TTFB **0.04–0.16 s**；Google/YouTube/GitHub 干净经出口；`google generate_204` = 204 |
| 修复前同一条线路 | 百度 TTFB **1.3–2.6 s**（全部绕美国） |
| 两条链路出口 | 国内站 `58.215.x.x`（本地宽带）· 国外站经洛杉矶出口——各走各的 |
| 高级规则覆盖 | 用户规则 `suffix,bilibili.com,proxy` 压过名单的 direct，核心决策 `by="suffix,bilibili.com,proxy"` |
| 旧配置 | 带 `[route]` 的 TOML 导入被拒，红色提示，保存被拦 |
| 空闲 CPU（灭屏） | 313.05 约 **1%** 单核（310.34 约 16%） |
| 断流恢复 | 双向静默断流 **155 s** 后，已打开的长连接零断开、10/10 探针存活，恢复后 1 s 内续传 |
| Chrome 播放 YouTube | 页面与视频流全部经隧道，`proxy=42 failed=0` |

---

## 快速开始

### 1. 服务器（root，Debian 12/13，支持 TUN）

```bash
sudo bash server/deploy-tsubasa-stream.sh install --dry-run --server-host vpn.example.net   # 先看将做什么
sudo bash server/deploy-tsubasa-stream.sh install --server-host vpn.example.net             # 正式安装
sudo bash server/deploy-tsubasa-stream.sh show-qr phone-01                                   # 手机扫这个（等同密钥）
sudo bash server/deploy-tsubasa-stream.sh new-device tablet                                 # 再加一台
sudo bash server/deploy-tsubasa-stream.sh doctor                                            # 自检
```

安装默认**不再**部署 DNS 转发器：默认 DNS 入口使用经隧道转发的公共解析器，不需要服务器转发器。
需要旧式的隧道内转发器（`10.10.0.254:53`，纯 UDP，无 853）时可加 `--dns-forwarder`。
完整说明见[服务器安装指南](docs/guide/stream-server-install.md)。

### 2. 手机

1. 安装签名 release APK（见 [Releases](https://github.com/Reihard/tsubasa-stream-android/releases)），或自行构建。
2. 打开 App → **扫码连接** → 扫服务器二维码 → 确认预览（不显示密码）→ 保存。
3. **直接点"连接 VPN"**。默认就是中国直连 + 默认 DNS 入口，不需要改任何设置。
4. 需要时再展开"高级规则"补几条；换服务器时重新扫码即可，分流设置保留。

二维码与配置文件等同密码：不要截图、不要发到聊天或提交到仓库。

---

## 构建

JDK 17 · Android SDK 35 · NDK 28.2.13676358 · Go 1.27.x

```bash
bash scripts/build-stream-apk.sh --all                 # debug + unsigned release + 单测 + lint
bash scripts/build-stream-apk.sh --all --build-number 100002
```

产物在 `artifacts/stream-android/`，附 `SHA256SUMS` 与 `build-info.json`。签名 release 需设置 `TSUBASA_STREAM_KEYSTORE*` 环境变量（不进仓库）。
CI 从锁定的上游提交重建 AAR 作为门禁，`stream-v*` tag 触发签名发布。详见[发布与 CI](docs/guide/stream-release.md)。

```bash
sudo bash server/tests/test-deploy-tsubasa-stream.sh   # 服务端脚本离线测试（476 项）
sudo bash tests/stream-release/check-apk.sh <apk> debug
sudo bash tests/stream-release/routing-roundtrip.sh    # 服务端 TOML → 二维码 → 真实解码 → App 合并 → 独立 tomllib 校验
```

---

## 仓库结构

| 路径 | 作用 |
| --- | --- |
| `stream-android/` | Android 源码（`dev.reihard.tsubasa.stream`），内置两份名单在 `app/src/main/assets/` |
| `server/deploy-tsubasa-stream.sh` | 服务器安装/升级/状态/自检/二维码/卸载，含可选 DNS 转发器 |
| `server/tests/` | 服务端脚本离线测试 |
| `scripts/build-stream-apk.sh` | 构建、测试、lint、APK 反查 |
| `scripts/gen-cn-direct-list.py` · `check-cn-direct-list.py` | 名单生成与校验（确定性可复现） |
| `tests/stream-release/` | 独立 QA：APK 反查、二维码 round-trip |
| `versions.lock` | Tsubasa / Yamabiko / 工具链 / 证书指纹锁定 |
| `.github/workflows/stream-android.yml` | 构建与签名发布 |
| `docs/guide/` · `docs/design/` | 安装、发布、设计说明 |

## 已知限制

- 只支持 `arm64-v8a`，`minSdk 26`。
- 没有插 SIM 卡的设备无法验证 Wi-Fi↔蜂窝切换；这部分逻辑（核心 1 秒轮询出口地址变化后自行重连续传）在 Linux 上已验证，Android 真机待补。
- `[apps]` 按应用分流、`socks-listen` 未适配。
- 服务端 `-look quic`（QUIC 浏览器伪装）尚未集成到安装脚本；它与 `-obfs` 互斥，需要单独评估。

## 许可

核心 Yamabiko、Tsubasa 及本移植使用 **PolyForm Noncommercial 1.0.0**：允许个人研究、实验与非商业使用，商业使用需另行授权。
内置域名名单来自 v2fly/domain-list-community（MIT）。APK 随包携带全部第三方许可。
请保留 `Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)`。
