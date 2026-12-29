# 为什么从「HY2 / WireGuard 嵌套隧道」转向「纯 Tsubasa streams（v313.05）」

本文记录本项目在路线上的转变原因、实测依据与对应的安全边界。所有测试数据均来自真实链路测量，未测的项目明确标注 **NOT RUN**。

## 1. 早期路线与现在的路线有什么区别

项目早期（2026-12-22 至 2026-12-24）探索过三条嵌套路由：

1. **WireGuard over Tsubasa**：WireGuard 客户端连本机回环地址，由 `tsubasa-client` 把 WireGuard 的 UDP 包用 Tsubasa packet 隧道送到远端 `tsubasa-server`，再转发给远端真正的 WireGuard 服务（`51820`）。
2. **HY2 over Tsubasa**：把 Hysteria2 的 QUIC 流量通过 Tsubasa packet 隧道送到远端 HY2 服务（`8443`）。
3. **VLESS Reality**：纯 TCP + TLS 1.3 伪装直连服务端 sing-box。

现在公开仓库的代码与脚本只做一条路线：**纯 Tsubasa streams**：

```text
手机 App（VpnService TUN + App 侧分流）
  ── 本地终结 TCP，转成 streams 流 + FEC 纠错 + obfs（或 look=quic）
  ── UDP 承载穿过公网到达你的服务器上的 tsubasa-tun -mode server -streams
服务器端
  ── 为每一条 streams 流在本机重新打开一条 TCP 直连目标网站（例如 YouTube）
  ── 或按配置转发 UDP 数据报
```

也就是说：**到服务器之后直接由 `tsubasa-tun` 访问 YouTube 等目标**，不再在服务器上跑 VLESS 或 HY2 分发层。

## 2. 为什么这样改更快

### 2.1 根本区别：两段独立 TCP vs 跨公网端到端重传

- **packet 隧道套 HY2 / WireGuard（逐包转发 IP/UDP）**：隧道只是原样搬运 IP/UDP 包，不知道里面是什么连接。内层 TCP（或 HY2 的 QUIC）的重传、拥塞控制和 RTT 计算仍然横跨整个公网往返（本测试线路约 **150 ms**）。一旦公网丢包，内层协议要跨 150 ms RTT 重传；HY2 的 Brutal 拥塞控制在高丢包/限速链路上还会触发运营商或中间盒更激进的惩罚。
- **Tsubasa streams**：在客户端就把 TCP 终结，把数据变成流（stream）放进带 **FEC（前向纠错）** 的 Tsubasa 传输里；到服务端再为这条流**新建一条本地 TCP** 连目标网站。公网这一段不再跑内层 TCP 的慢速重传，而是由 Tsubasa 自己用 FEC 和流控保障。

### 2.2 同线路交叉实测（2026-12-27，150 ms RTT，客户端与上游对比均为实测）

同一客户端机器（通过本地 SOCKS5 代理入口连到同一台境外服务器）交错轮换顺序各测 5 轮，每轮下载 30 MB Cloudflare 测试文件并访问 YouTube 首页：

| 链路方案 | 5 轮下载均值 | YouTube 首页表现 | 相对 streams |
| --- | --- | --- | --- |
| **streams（Yamabiko 312.25）** | **14.21 MB/s** | HTTP 200，TTFB 0.41–0.50 s，总耗时 0.62–0.71 s | 1.0× |
| **streams（客户端 313.05 → 服务端 312.25）** | **12.66 MB/s** | HTTP 200，TTFB 0.39–0.50 s，总耗时 0.61–0.72 s | 0.89×（两端未同时升级） |
| **HY2 套在 Tsubasa packet 隧道里** | **5.61 MB/s** | HTTP 200，TTFB 0.51–0.55 s，总耗时 1.07–1.43 s | 慢约 2.5 倍 |
| **VLESS Reality 直连（TCP）** | **2.84 MB/s** | HTTP 200，但 TTFB 在 0.90–3.10 s 之间剧烈抖动 | 慢约 5 倍 |
| **HY2 直连 UDP** | **1.25 MB/s** | HTTP 200，总耗时 2.15–3.09 s | 慢约 11 倍 |

两端同时升级到 **313.05** 后，同一客户端机器上用 GitHub Release 资产（避开 Cloudflare 测速端点的频率限制）交错 5 轮实测：

- **streams 双端 313.05**：GitHub 22.4 MB 资产均值 **10.72 MB/s**（5 轮波动仅 10.58–10.81），YouTube 首页 5/5 HTTP 200、TTFB **0.44–0.49 s**、总耗时 **0.65–0.71 s**。
- 同一时段对照：HY2 套 Tsubasa 隧道 **4.94 MB/s**，VLESS Reality **2.32 MB/s**。
- 说明：1) `speed.cloudflare.com/__down` 在短时间高频测速后会返回 `HTTP 429` 限流约 1 小时，因此对比测试换用 GitHub Release 资产并核对 HTTP 状态码；2) 单跑 100 MB 大文件时 streams 曾达到 15.58 MB/s，带宽受同时段国际出口拥塞波动影响。

### 2.3 为什么不继续用 HY2 或 VLESS 作为「外层伪装」

1. **到服务器直连目标已经是最短路径**：再加一层 VLESS/HY2 只是把流量交给服务器上的另一个进程再转发一次，增加额外拷贝和拥塞控制层，不会带来速度收益。
2. **HY2 在我们测试线路上受 UDP 限速/劣化影响严重**：直连只有约 1.25 MB/s；即使套进 Tsubasa 抗丢包隧道里，端到端 QUIC 重传和 Brutal 行为也远慢于 streams。
3. **VLESS Reality 走纯 TCP**：在丢包或 QoS 线路上首字节延迟（TTFB）抖动达到数秒，体验远不如 streams。
4. **313.05 上游本身已经解决了 streams 之前的几个短板**：
   - 空闲唤醒大幅减少（上游 #3 的修复自 312.25 起包含）；
   - 双端 313.05 支持 1-RTT 建连、`tail-repair`（尾部丢包快速修复）、新一代交织 FEC，以及最长约 1 天的断网/休眠会话保留（旧版无流量约 2 分钟就断长连接）；
   - 支持 `look = "quic"`（把外层握手做成 Chrome 浏览器的 QUIC Initial，陌生人探测自动回落真实网站，见下节）。

> **Android 真机状态说明（诚实记录）**：上述吞吐数据来自同一核心引擎的桌面 Linux `mode = "proxy"`（本地 SOCKS5）实测；Android App 使用 `VpnService` TUN + App 侧分流（`RoutePolicy.merge`）。写本节时（313.05 时期）Android 真机回归尚未执行（NOT RUN）；此后 313.05 已在 Sony H8296 / Android 10（Private DNS 自动）上完成默认策略的真机验证（见 README“真机数据”，该表是 313.05 时期的测量）。公开 Release 已有 `stream-v313.05-100001`；当前版本 **313.43** 的正式签名包已在本地构建并验证（`docs/guide/stream-release.md`），并随 Release `stream-v313.43-100002` 发布；313.43 在 Sony H8296 / Android 10 上完成单设备部分验证（连接、出口、国内直连），完整真机矩阵未跑。

## 3. 隐蔽性与域名伪装：不再依赖自签证书或 HY2 特征

早期 HY2 部署的典型特征（ALPN 固定为 `hysteria`、自签证书、非标端口、Brutal 大流量突发）在数据特征层面并不低调；而 `-obfs` 虽然把字节加密成完全随机数据，但握手阶段会从客户端多个源端口几毫秒内发出约 30 个短包，行为特征与正常浏览器不同。

313.05 提供的 **`look = "quic"` + `look-name = "<真实域名>"`** 对应很多人熟悉的「借域名做伪装」模式，但**不需要自己买域名、不需要把域名解析到服务器 IP、不需要申请或安装 SSL 证书**：

- 客户端握手包外形逐字节模拟 Chrome 访问 HTTP/3 网站（SNI 写 `look-name`，ALPN 为 `h3`）。
- 持正确密码的客户端直接完成 Tsubasa 密钥认证并进入 streams 模式，不校验该域名的 TLS 证书链（因此域名不必解析到本服务器）。
- 陌生人或不带密码的探测者连上来时，服务端会把探测流量转交给 `look-name` 对应的真实 HTTP/3 网站，由**对方真正的网站出示它自己的证书和页面内容**。
- 注意：
  - `look = "quic"` 与 `[obfs] enabled = true` **互斥**，开 `look` 时必须把 `[obfs]` 设为 `false`。
  - `look-name` **不要填 `www.google.com`、`www.youtube.com` 或 `www.facebook.com`**：上游与用户实测表明，部分网络识别到去往这些域名的 QUIC 首个握手包后会将去往该目标 IP+端口的上行流量阻断约 3 分钟，造成周期性卡死。
  - 选一个**支持 HTTP/3 且在你的本地网络不开代理也能正常打开**的域名（例如 `www.fastly.com`、`developer.mozilla.org`）。
  - 当前版本脚本默认生成的配置仍是经过充分验证的 `[fec] enabled=true`、`[obfs] enabled=true`、`[streams] tcp=true, udp=false`。如需试 `look = "quic"`，可在导入后的配置编辑器**最顶部**（所有 `[xxx]` 小节之前）加入：
    ```toml
    look = "quic"
    look-name = "developer.mozilla.org"
    ```
    并把 `[obfs]` 下的 `enabled` 改为 `false`。App 的 `RoutePolicy` 合并器只剥离/重写 `[route]` 和 `[names]` 两个小节，其余行原样传给核心。`look` 伪装在 Android 真机上的效果尚未验证（NOT RUN）。

## 4. 服务端安全改动：为什么强制 `-firewall=false` 与 `-multi`

1. **`-firewall=false`（313.05 必加）**：
   上游 313.05 给 `tsubasa-tun` 服务端新增了 `-firewall` 参数，**默认值是 `true`**。开启时它会：
   - 在内核 nftables 中自建 `tsubasa_<端口>` 表，并往宿主机的拒绝链（iptables / nft / firewalld）中插入规则；
   - **把宿主机上当前空闲的 UDP 端口接管并引流到本服务**（用于单端口被封锁时自动换端口）。

   这对一台只跑这一个服务的干净 VPS 可能是便利功能，但对多服务共存的机器非常危险（可能抢占或干扰同机的其它 UDP 服务）。本项目脚本把服务端定位于「最小权限、边界清晰」，因此固定传 `-firewall=false`，网络转发和防火墙规则**只由脚本自己维护的 `table inet tsubasa_stream` 与 sysctl 文件负责**，绝不向宿主机其它防火墙链写规则、绝不接管其它 UDP 端口。
2. **`-multi`**：自 312.25 起多设备连接服务端必须带 `-multi`，且每台设备通过 `peers.toml` 分配独立的密码和独立的 `tun-addr`。
   - 请**不要**让两台设备共用同一个设备凭据（相同 `tun-addr`）同时在线：streams TCP 流由服务端为每条流独立建立连接、不依赖 IP 区分归属，但非 streams 的 UDP/DNS 回程会被发给“最近发包活跃”的那个会话，导致另一台设备的 DNS/UDP 收不到回应（上游源码 `relay/relay.go` 对此有明确警告）。
3. **`transport = "udp"`**：上游 313.05 移除了独立的 `tcp` 传输通道（旧配置里的 `"tcp"` 现在会静默回退为 `"udp"`）。应对 UDP 受限网络的合法取值是 `udp`、`faketcp` 或 `faketcp-auto`；系统适配器（App 的 VpnService）模式只支持 `udp`（上游 `tunnel.go` 明确拒绝非 UDP 的 `transport`）。

## 5. 版本锁与上游构建（313.43）

当前 `versions.lock` 固定 Tsubasa / Yamabiko **313.43**：Yamabiko tag `v313.43`（commit
`00dd9aa243f1be993000579da4210e8cdd2ab021`），Tsubasa Go 模块 `v1.313.43`（2026-12-28 的正式
tag，含首访名称查询与 313.34 的路由修复），Go 1.27.5。

- 仓库内的 vendored `yamabiko.aar` 是从该上游以 `gomobile` 重建的，SHA-256
  `c68bf31eee5451910aec3882e550aa06e8e0a5e7ed4f9014058773a14186996e`（7,265,045 B），
  `libgojni.so` `d0a65852c9faf35948159ed5b40236657c73b388c55d9e12f8c390c8e272874d`，
  已写入 `versions.lock` 并在构建时强校验。

> 历史（313.05）：上游 `v313.05` 发布当天（2026-12-27）在 07:40 UTC 首次构建，随后在
> **08:04 UTC 重新构建了 Release 压缩包**，加入提交 `14fe23b`（修复 Linux 客户端在系统
> socket 读缓冲不足、单核 `GOMAXPROCS=1` 时的读取不及时问题）。当时 GitHub 的 tag 和 Go module
> 版本号 `v1.313.5` 指向首次构建的旧提交、不含 `14fe23b`，因此 `versions.lock` 与 CI 固定为
> 上游 `v313.05` tag 内 `go.mod` 使用的伪版本 `v1.313.6-0.20261227080004-14fe23b6c97e`。
> 313.43 已回到正常 tag `v1.313.43`。
