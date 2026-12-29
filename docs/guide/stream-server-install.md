# Tsubasa 流模式服务器安装指南

本文对应 `server/deploy-tsubasa-stream.sh`（脚本版本 `1.0.0`），目标是
Debian 12/13、systemd、nftables，以及带 `/dev/net/tun` 的 Linux 主机。
它部署的是一个**独立**的流模式出口：`tsubasa-tun -mode server ... -streams`，
供 Yamabiko 客户端（Android 流模式 APK 或桌面版）使用。

服务器脚本只生成**连接配置**（服务器地址/端口、密码、`tun-addr`、默认 DNS 与传输参数），
不安装任何客户端分流策略。联网方式（全局上网 / 中国直连）、中国直连下的 DNS 入口
（默认 / 自建）和高级用户规则由 Android App 选择并保存，
不写入服务器生成的客户端 TOML，也不在二维码中。App 在连接时把当前分流策略与导入的连接
配置合并成最终 TOML 交给 Yamabiko 核心（详见
[分流策略归属调整](../design/stream-routing-app-policy.md)）。

**默认不需要服务端 DNS 转发器**：App 的默认 DNS 入口使用经隧道转发的公共无 DoT 解析器
（UltraDNS/Vercara `156.154.70.1` + `156.154.71.1`），由服务器代为向上游解析。脚本仍保留
旧式的纯 UDP 53 隧道内转发器（`10.10.0.254`）作为**可选**功能：`install` 默认不安装，
`upgrade` 保留已安装的，`--dns-forwarder` 显式安装，`--no-dns-forwarder` 只移除带本脚本
标记的文件。

本脚本不部署 HY2，不管理 WireGuard，也不会改动现有的 `tsubasa-wg*`、
`tsubasa-test-*`、`sing-box` 服务或 `/opt/tsubasa/tsubasa-tun`。

## 1. 版本锁与来源证据

只接受上游 `AFK-in-RL/tsubasa` 的 **v313.43**（wire protocol 2；与 310/312 同一 wire generation，
可与任意 310 或 312 对端互通）构建：

| 架构 | 官方归档 | 归档 SHA-256 | 成员 `tsubasa-tun` SHA-256 |
| --- | --- | --- | --- |
| linux-amd64 | `tsubasa-313.43-linux-amd64.tar.gz` | `7602b5024d66b56d0b546d570c5fe7ea928478d445b0319ab530f4db08e890ae` | `18b40c89d8d9f7c409e771290a0ba9bc9ad5b3cd671a638f21e1580ac78be4e4` |
| linux-arm64 | `tsubasa-313.43-linux-arm64.tar.gz` | `b46975a6e4e631561d805ec0cbf4b2b7e7526247db7478835fb0f6bb0d698d6e` | `e6bc249cbfcff4296b0d8ff1aec51e70c5a8aed648fd75a47c098eeaad0f61e1` |

核对来源与日期（2026-12-28）：

- 发布页：<https://github.com/AFK-in-RL/tsubasa/releases/tag/v313.43>
- 官方校验和：<https://github.com/AFK-in-RL/tsubasa/releases/download/v313.43/SHA256SUMS-313.43>
  （文件自身 SHA-256 `cf76ce492cb23249552ca9e7a695f4420dc31db47a5d14a5554f7383b925a521`）
- 两个归档与成员哈希均于 2026-12-28 在 WSL 下载官方归档实测：归档 SHA-256 与官方
  `SHA256SUMS-313.43` 逐字相等；成员哈希为解压后 `tsubasa-tun` 的实测值。
- v313.43 是 2026-12-28 的正式 tag，Go 模块为 `github.com/AFK-in-RL/tsubasa v1.313.43`
  （含首访名称查询与 313.34 的路由修复）；不再有 313.05 时期“发布后重建、go.mod 指向伪版本”的情况。
- amd64 成员 `./tsubasa-tun -version` 输出：
  `tsubasa-tun 313.43 (wire protocol 2; go1.27.5 linux/amd64; fec gfni)`。
- 脚本常量在 `server/deploy-tsubasa-stream.sh` 顶部；测试覆盖哈希校验与版本输出。`--tsubasa-bin`、`--tsubasa-url` 只是更换**同一份固定字节**的来源，不能用来安装别的版本；任何不匹配的候选都会在写入前被拒绝。
- 服务端参数：`ExecStart` 保持 `-fec -obfs -streams -multi -peers … -transport udp` 并追加
  **`-firewall=false`**（原因见 §4.3）。上游的 `-mesh`、`-update` 默认关闭，保持关闭：
  不启用 mesh 网络、不允许程序自更新替换二进制（本脚本严格锁 SHA-256）。
- **UDP obfs 前缀变化**：313.05 起 UDP 下 obfs 默认不再加 `17 03 03` TLS record 前缀
  （`obfs-prefix` 默认 `auto` = UDP 下无前缀，对端两种前缀都能读）。生成的 TOML **不写**
  `obfs-prefix`/`prefix`，保持上游默认即可；已实测 313.05 客户端直连 312.25 `-obfs` 服务端可正常建连。

## 2. 安装后的资源（全部独立）

| 资源 | 值 |
| --- | --- |
| systemd 服务 | `tsubasa-stream.service`（`Type=exec`，`Restart=on-failure`，带 `CAP_NET_ADMIN CAP_NET_RAW`、`DeviceAllow=/dev/net/tun rw`） |
| 防火墙加载单元 | `tsubasa-stream-firewall.service`（只加载/删除自己的表） |
| 可选 DNS 转发器（仅 `--dns-forwarder`） | `tsubasa-stream-dns-addr.service`（给 `tsubasa-stream` TUN 接口添加 `10.10.0.254/32`）与 `tsubasa-stream-dns.service`（`/opt/tsubasa/tsubasa-stream/tsubasa-stream-dns.py`，仅监听隧道地址的 UDP 53，无 DoT/853；上游 `1.1.1.1`、`8.8.8.8`）；**默认不安装** |
| 二进制 | `/opt/tsubasa/tsubasa-stream/tsubasa-tun`（root:root，0755） |
| 许可文件 | `/opt/tsubasa/tsubasa-stream/LICENSE`、`NOTICE`（root:root，0644） |
| 状态目录 | `/etc/tsubasa-stream/`（0700）：`state`、`peers.toml`、`nftables.nft`、`devices/<name>` |
| nftables 表 | 仅 `table inet tsubasa_stream`（文件 `/etc/tsubasa-stream/nftables.nft`） |
| sysctl 文件 | `/etc/sysctl.d/99-tsubasa-stream.conf`（带本脚本标记） |
| UDP 端口 | `18447`（可 `--port` 改；默认 `0.0.0.0:18447`） |
| TUN 接口 | `tsubasa-stream`（服务端 `10.10.0.1/24`） |
| 客户端隧道地址 | `10.10.0.2` 起，最多 64 台（`10.10.0.2`–`10.10.0.65`） |
| 客户端配置输出 | `/root/tsubasa-stream-configs/`（0700），`<name>.toml`、`<name>.png`（0600） |

脚本**不会**写入或删除 `/opt/tsubasa/tsubasa-tun`；它只管理自己的子目录
`/opt/tsubasa/tsubasa-stream/`。卸载时仅当该子目录是本次安装创建且已为空时才
`rmdir`；父目录 `/opt/tsubasa` 只有在本次安装创建且为空时才移除。

## 3. 安装前检查

- 需要 root（`sudo`）、systemd、`sysctl`、`/dev/net/tun`；VPS 需要开启 TUN/TAP。
- 脚本会按需用 `apt-get` 安装缺失的 `nftables`、`iproute2`、`qrencode`、`python3`、`curl`（或 `wget`）。apt 包不参与回滚，卸载也不会卸载它们。
- 默认端口 `18447` 必须未被别的进程占用；若已有监听，安装会在改动前拒绝。可换 `--port`。
- 已有同名但**没有本脚本标记**的 unit、state、sysctl、nft 表、二进制或 TUN 接口时，脚本拒绝覆盖。它不会通过“猜测”接管陌生资源。
- 默认服务器地址取默认路由接口的全局 IPv4；如有多网卡/NAT，请显式 `--server-host`。

建议先只读预演（不会下载、写文件、改服务、加载 nft 或改 sysctl）：

```bash
sudo bash server/deploy-tsubasa-stream.sh install --dry-run
```

## 4. 安装、升级与日常操作

```bash
# 正式安装（默认安装第一台 phone-01，生成 TOML + QR PNG）
sudo bash server/deploy-tsubasa-stream.sh install --server-host vpn.example.net

# 使用已校验的本地 313.43 二进制（离线/镜像场景）
sudo bash server/deploy-tsubasa-stream.sh install \
  --tsubasa-bin /path/to/tsubasa-tun \
  --server-host vpn.example.net --device phone-01

# 状态与自检（只读；doctor 全部通过返回 0）
sudo bash server/deploy-tsubasa-stream.sh status
sudo bash server/deploy-tsubasa-stream.sh doctor

# 给新设备生成独立密码和地址，并 SIGHUP 重载 peers（不打断已有设备）
sudo bash server/deploy-tsubasa-stream.sh new-device tablet
sudo bash server/deploy-tsubasa-stream.sh new-device          # 自动 phone-02...

# 在终端显示某台设备的二维码（输出等同密钥；不要重定向到日志）
sudo bash server/deploy-tsubasa-stream.sh show-qr tablet

# 重新应用固定版本（保持主机、端口、设备、密码和 out-dir）
sudo bash server/deploy-tsubasa-stream.sh upgrade --dry-run
sudo bash server/deploy-tsubasa-stream.sh upgrade

# 卸载本脚本的全部资源（保留已导出的客户端配置，需手动销毁）
sudo bash server/deploy-tsubasa-stream.sh uninstall --dry-run
sudo bash server/deploy-tsubasa-stream.sh uninstall
```

`install` 选项：`--server-host HOST`、`--port PORT`、`--out-dir DIR`、
`--device NAME`、`--tsubasa-bin PATH`、`--tsubasa-url URL`、`--dns-forwarder`、
`--no-dns-forwarder`、`--dry-run`。
`upgrade` 只接受 `--tsubasa-bin`、`--tsubasa-url`、`--dns-forwarder`、`--no-dns-forwarder`、`--dry-run`。
所有子命令都接受 `--dry-run`；`status`、`doctor`、`show-qr` 本身只读，
`--dry-run` 不会改变其行为。除 `status`/`doctor` 的只读观察外，实际操作均需 root。

### 4.1 重复执行与升级

- 再次执行同一 `install` 是幂等的：不轮换密码、不新增设备、不重启健康的未变更服务；state、`peers.toml`、客户端 TOML 保持字节一致。
- `upgrade` 保留 server host、端口、设备、密码和 out-dir；只有二进制/unit 实际变化才重启服务。
- `upgrade` **支持从旧 pin（如 312.25 / 313.05）跨版本升到当前脚本 pin（313.43）**：保留 server host、端口、
  全部设备、密码、`tun-addr` 与 out-dir，并重新生成全部设备的客户端 TOML/二维码（只含连接
  字段，不含 `[route]`/`[names]`）；同时重写/安装 unit（含 `-firewall=false`）；DNS 转发器
  unit 仅在已安装或显式 `--dns-forwarder` 时处理（默认保留已安装的，不新增），并在二进制或 unit 变化时重启 `tsubasa-stream.service`（只影响本脚本服务，不动
  其它隧道/VPN 服务）。客户端与服务端需一起升级，升级后请重新扫码/导入新生成的配置。
  跨版本完成前 `doctor` 会提示 `state` 版本不一致，升级后自检全部通过。313.x 的双端新特性
  （如更低延迟握手、`tail-repair`、睡眠/断网最长 24h 会话保留、QUIC look 修复，自 313.05 引入）
  需要两端同为 313.43。
- **DNS 转发器可选**：`install` 默认不安装；`upgrade` 不带 DNS 选项时保留已安装的、对从未安装的
  部署不新增；`--dns-forwarder` 强制安装旧式隧道内转发器，`--no-dns-forwarder` 只移除带本脚本
  标记的转发器文件与 unit（外来同名文件不会被删除或覆盖）。未安装时 `doctor` 打印
  `[ OK ] DNS forwarder not installed (not used by default)`。
- 失败回滚：本次创建/修改的二进制、unit、nft 文件、sysctl、state、设备文件、TOML/PNG 会恢复或删除；本次启动/启用的 unit 会停止/禁用；原本活动的 unit 会重启；本次改过的 `ip_forward` 会恢复；本次新建的 nft 表会删除。apt 包不回滚。

### 4.2 为什么服务不传 `-gateway`

上游 `-gateway` 的作用是：设置 `net.ipv4.ip_forward=1`，并用 iptables 或 nft 添加
NAT/FORWARD 规则，进程退出时自动还原。本脚本为了让 systemd 服务与主机防火墙
规则有唯一归属，**不传 `-gateway`**，改由脚本自己维护：

- `/etc/sysctl.d/99-tsubasa-stream.conf`（带标记）持久化 `net.ipv4.ip_forward = 1`；
- `table inet tsubasa_stream` 中只包含本服务的规则：
  - `input`：`udp dport 18447 accept`；
  - `forward`：从 `tsubasa-stream` 进入且发往其他接口的包 accept；回程 `ct state established,related` accept；
  - `postrouting`：`iifname "tsubasa-stream" ip saddr 10.10.0.0/24 oifname != "tsubasa-stream" masquerade`。
- 数据转发本身由内核完成，不依赖 `-gateway`。服务以 root + `CAP_NET_ADMIN/CAP_NET_RAW` 创建 TUN；`ProtectKernelTunables=yes` 防止它自己改 sysctl。
- nft 文件开头是 `table inet tsubasa_stream` + `delete table inet tsubasa_stream` 再定义；它只替换自己的表，**从不 `flush ruleset`**，也不写其他表。防火墙单元 `ExecStop` 只删除 `table inet tsubasa_stream`。
- `uninstall` 删除本脚本的 sysctl 文件后，仅当记录的原值为 `0`、当前仍为 `1`、且没有其他 sysctl 配置文件启用 `ip_forward` 时，才把运行时值恢复为 `0`；若原值本来就是 `1`，或发现其他配置也启用转发，则保持 `1` 并打印原因。安装失败回滚则恢复本次改前的实际值。

### 4.3 为什么必须显式传 `-firewall=false`

上游自 313.05 起给 `tsubasa-tun` server 新增了 `-firewall` 开关且**默认 `true`**。按官方文档与源码：

- 开启时进程会自己创建一张 nft 表 `tsubasa_<PORT>`（按源限速陌生流量、防小包 flood）；
- 会向宿主机现有的 iptables/nft/firewalld **拒绝链中插入放行规则**（放行本服务端口和隧道转发）；
- 会把宿主机上**当前空闲的 UDP 端口**重定向到本服务（用于客户端端口被封后自动换端口，
  即 free ports 机制；官方称已绑定程序占用的端口不会被抢）。

服务器上同时跑着其它隧道/VPN 服务，且本脚本已经对 `table inet tsubasa_stream`、
sysctl 和 SIGHUP 有完整生命周期管理。如果任由进程自己再开一张表、往宿主机链里插规则、或接管空闲 UDP 端口，
会造成防火墙归属分裂和不可预期的端口行为。因此本脚本在 `ExecStart` 末尾固定追加 `-firewall=false`，
让上游完全不碰宿主机防火墙和端口表，只使用本脚本已放行的 `udp/18447`。
若未来需要上游防 flood 表，应作为单独评审的显式开关处理，而不是跟随上游默认值悄悄开启。

## 5. 设备、密码与二维码

### 5.1 每台设备独立凭据

安装不配置共享的 `TSUBASA_PASSWORD`。每台设备在 `/etc/tsubasa-stream/devices/<name>`
中有自己的 256-bit 随机密码（64 位十六进制）和独立隧道地址；脚本据此生成
`peers.toml`（`-peers`），服务端只接受该设备自己的密码和地址，客户端之间不能
互相冒用内网地址。新增设备后，脚本原子替换 `peers.toml` 并向主进程发送 SIGHUP；
已有设备的会话不受影响。

设备名：1–32 个字符，`A-Z a-z 0-9 _ -`，首字符为字母或数字。最多 64 台。
`new-device` 拒绝重名，不会静默轮换密码；本 MVP 不提供轮换/删除设备子命令。

### 5.2 客户端 TOML（仅连接配置）

**服务器只生成连接配置**：生成的 `<name>.toml` 是 Yamabiko 原生配置，只包含：

- `password`、`exits = ["main=<host>:<port>"]`、`active = "main"`、`transport = "udp"`；
- `tun-addr = "10.10.0.x/24"`、`dns = ["1.1.1.1", "8.8.8.8"]`；
- `[fec] enabled = true`、`[obfs] enabled = true`、`[streams] tcp = true, udp = false`。

脚本**不再生成** `[route]`（`domestic` / `split` / `direct` / `ipv6`）、`[names]`、`[apps]`、
`[gateway]` 等客户端策略表。联网方式由 Android App 选择并保存：全局上网 / 中国直连；
中国直连下还有 DNS 入口（默认 / 自建）和高级用户规则。首次使用默认 **中国直连 + DNS 入口
“默认”**，连接期间不能切换，需要先断开。扫码导入后，App 在连接时把当前分流策略与这份
连接配置合并成最终 TOML 交给 Yamabiko 核心。因此二维码只包含连接配置（含密码），不含
路由偏好；改联网方式或换手机都不需要服务器重新生成配置。

示例（`phone-01`，`--server-host 203.0.113.10`，默认端口 `18447`；密码为占位符）：

```toml
# Managed by deploy-tsubasa-stream.sh
# Client enrollment for device "phone-01". SECRET: equivalent to a password.
# Mode 0600. Do not commit, log, screenshot or share.
# Connection config only: the routing policy is chosen in the Android App.
password = "<64 位十六进制密码>"
exits = ["main=203.0.113.10:18447"]
active = "main"
transport = "udp"
tun-addr = "10.10.0.2/24"
dns = ["1.1.1.1", "8.8.8.8"]

[fec]
enabled = true

[obfs]
enabled = true

[streams]
tcp = true
udp = false
```

每设备独立密码、隧道地址、`exits`/`active`/`transport` 与传输参数仍由服务器生成并保留。
**旧配置拒绝**：客户端与服务端必须一起升级；升级服务端（`install` / `upgrade`）会重新生成
所有设备的 TOML/二维码。旧版服务器生成的 TOML 若带 `[route]`/`[names]`，App 会拒绝并提示
`该配置包含旧版服务端的 [route]/[names] 表，请升级服务端后重新生成配置。` 不再迁移或
原样保留。App 侧的中国直连使用内置双名单（`cn-proxy.txt` / `cn-direct.txt`）加
`domestic = "cn"` 的 IP 级兜底；DNS 入口“默认”把查询经隧道送到公共无 DoT 解析器
（UltraDNS/Vercara `156.154.70.1` + `156.154.71.1`），**不需要服务端转发器**；“自建”由
手机直连用户自己的公网解析器（出口 IP 不会出现在 DNS 查询中）。旧持久化值 `tunnel` /
`config` 解码为“默认”。`[apps]` 按应用分流与 `socks-listen` 在当前 VpnService 适配器模式
仍不支持。

配置里的 `dns = ["1.1.1.1", "8.8.8.8"]` 行保持不变；App 选择 DNS 入口“默认”或“自建”时，
只改变下发给 Android 系统的解析器地址，不改写 TOML 的 `dns` 行。默认入口的公共解析器只提供
纯 UDP 53、不提供 853 的 DoT，中国直连下由核心把查询经隧道送达，名称台才能读到 UDP 53
查询并应用名单。旧式的隧道内转发器（`10.10.0.254`）仅在显式 `--dns-forwarder` 时安装。

### 5.3 二维码内容（冻结协议）

```
tsubasa-stream://enroll/v1/<base64url(zlib(TOML))>
```

- `TOML` 是 `<name>.toml` 的完整 UTF-8 字节（含末尾换行）；
- `zlib` 是标准 RFC1950 zlib 流（Python `zlib.compress(data, 9)`，首字节 `0x78`），不是 raw deflate；
- `base64url` 使用 URL-safe 字母表且**去掉 `=` padding**；
- 二维码 PNG 用 `qrencode -t PNG` 生成，内容就是上述 URI 字符串（无额外换行）；
- 二维码只编码连接配置（含密码），不含联网方式/路由偏好。

二维码文本与 TOML 等价于密码。脚本把 out-dir 设为 0700、TOML/PNG 设为 0600；
不要把 TOML、URI、二维码或 `show-qr` 的终端输出贴进日志、聊天或仓库。脚本的
install/status/doctor/new-device 日志不含密码；不要用 `bash -x` 运行。

## 6. 许可与合规（重要）

`tsubasa-tun` 及其上游使用 **PolyForm Noncommercial License 1.0.0**，NOTICE 为：

```
Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)
```

脚本在安装时把许可随二进制一起放到独立目录：

- `/opt/tsubasa/tsubasa-stream/LICENSE`（0644）
- `/opt/tsubasa/tsubasa-stream/NOTICE`（0644）

来源优先级：使用归档安装时，解压归档自带的 `LICENSE`/`NOTICE`；使用
`--tsubasa-bin`、已有二进制或镜像归档缺少这些文件时，写入脚本内置的完整
PolyForm Noncommercial 1.0.0 文本和上游 Required Notice（上游
  <https://github.com/AFK-in-RL/tsubasa/releases/tag/v313.43>）。`doctor` 会检查
这两个文件存在、为 root 所有且模式 0644，并检查文本包含许可名和 Required Notice。

PolyForm Noncommercial 1.0.0 仅允许非商业用途；商业使用需向许可人另行取得许可。
对外分发时须保留许可文本和 Required Notice。本指南是工程说明，不构成法律意见。

## 7. 测试与验证记录

### 7.1 离线自动化测试（已执行）

在 WSL2 Ubuntu（Linux，root）运行：

```bash
sudo bash server/tests/test-deploy-tsubasa-stream.sh
bash -n server/deploy-tsubasa-stream.sh server/tests/test-deploy-tsubasa-stream.sh
shellcheck -S warning server/deploy-tsubasa-stream.sh server/tests/test-deploy-tsubasa-stream.sh
```

结果（2026-12-29，升级 313.43 后重跑；此前 2026-12-25 为 334 项通过）：

- **476 项断言通过，0 失败**（含跨版本 upgrade、`-firewall=false` 与可选 DNS 转发器断言）；`bash -n` 两个脚本均通过；`shellcheck -S warning` 0 warning。
- 覆盖：参数解析（未知命令/选项、端口/主机/设备名非法）；TOML 解析与字段——顶层键集合固定为
  `password`/`exits`/`active`/`transport`/`tun-addr`/`dns`/`fec`/`obfs`/`streams`，并断言生成的
  TOML 不含 `[route]`/`[names]`/`[apps]`/`[gateway]` 表及 `domestic`/`split` 策略（`new-device`
  与覆盖 host/port 的 TOML 同样断言）；
  **真实 `qrencode` 生成 PNG → `zbarimg` 解码 → base64url/zlib 解压 → 与 TOML 字节逐一相等**；
  文件 0600/目录 0700；dry-run 零改动（不下载、不建目录、不启动 unit、不加载 nft、不改 `ip_forward`）；
  重复 install 幂等（不重启健康服务、不轮换密码、state/peers/TOML 字节一致）；
  `new-device` 独立密码/地址与 SIGHUP 重载；`upgrade` 替换二进制并保留设备；
  安装失败回滚（服务启动失败、二维码生成失败）、升级重启失败回滚、`new-device` 重载失败回滚；
  外来 unit/state/nft 表/端口/TUN 接口/二进制/symlink 冲突保护；
  卸载只删除本脚本资源、恢复 `ip_forward`、保留导出的客户端配置、第二次卸载幂等；
  共享 `/opt/tsubasa/tsubasa-tun`、`tsubasa-wg*`、`tsubasa-test-*`、`sing-box` 与外部 nft 表全程未改动；
  归档 `LICENSE`/`NOTICE` 提取与内置回退、doctor 篡改检测；
  DNS 转发器默认不安装（`install` 不带 `--dns-forwarder` 时无转发器文件/单元）、`--dns-forwarder` 显式安装、
  `upgrade` 保留已安装的转发器、`--no-dns-forwarder` 只移除带标记的文件（外来同名文件保留），
  `doctor` 未安装时打印 `[ OK ] DNS forwarder not installed (not used by default)`。
- 测试全部在临时根目录中用 shell 函数 stub `systemctl`/`nft`/`ss`/`ip`/`sysctl`/`apt-get`/`curl`/`wget`，
  使用假的 `tsubasa-tun` 脚本并覆盖预期 SHA-256；只有 `qrencode`/`zbarimg`/`python3` 是真实工具。
  因此离线测试验证的是安装脚本逻辑，不是真实内核 TUN/数据转发。
- 本次（2026-12-29）**未**重新在真实服务器安装，也未做真机扫码/分流验证；`new-device`、`upgrade`
  与 rollback 路径只经过上述离线测试。服务器生成的配置不含 `[route]`，App 侧的联网方式/
  DNS 入口/用户规则合并、中国直连效果与 DNS/IPv6 不泄漏需由 App 测试与真机验证覆盖。
- 2026-12-29 起 DNS 转发器改为**可选**：`install` 默认不安装（App 默认 DNS 入口用经隧道转发的
  公共解析器，不需要它）；`--dns-forwarder` 显式安装旧式隧道内转发器（`10.10.0.254`，纯 UDP 53，
  无 DoT/853）；`upgrade` 保留已安装的；`--no-dns-forwarder` 只移除带本脚本标记的文件与单元。
  已安装时 `doctor` 检查两个转发器单元、转发器地址、UDP 53 应答与 853 不提供 DoT；未安装时打印
  `[ OK ] DNS forwarder not installed (not used by default)`。

### 7.2 165 隔离端口真实安装（已执行并清理）

> 说明：本节是 2026-12-24 **旧版**脚本（客户端 TOML 仍含 `[route]`/`[names]`）的历史记录。
> 2026-12-25 起服务器脚本只生成连接配置、不再写路由策略表；该变更未在 165/the server 重新安装验证。

2026-12-24 23:01–23:04（Asia/Shanghai），经 Lead 批准，在 165（Debian 13,
x86_64）的独立服务/端口/TUN 上做了一次真实安装验证；未使用 the server，未停止或重启
165 上任何现有 `tsubasa-client`、`yamabiko`、`sing-box` 手动进程。23:00 测速轮
结束后开始，23:03:38 已执行卸载，远早于 23:09:30 截止时间。

**执行命令（165，root；脚本与官方二进制先放在 `/tmp/tsubasa-stream-verify/`）**

```bash
# 官方二进制 SHA-256 已核对为 781126bb3a315181297214df511b86d0c014db1fc5b7dbaab2db5944eec1ea0a
./tsubasa-tun -version
# tsubasa-tun 310.34 (wire protocol 2; go1.27.3 linux/amd64; fec avx2)

bash ./deploy-tsubasa-stream.sh install \
  --tsubasa-bin /tmp/tsubasa-stream-verify/tsubasa-tun \
  --server-host 192.168.2.165 --device phone-01

bash ./deploy-tsubasa-stream.sh status
bash ./deploy-tsubasa-stream.sh doctor
bash ./deploy-tsubasa-stream.sh new-device tablet
bash ./deploy-tsubasa-stream.sh uninstall
```

**结果**

- `install_rc=0`（23:01:20）。apt 只新增了 `qrencode 4.1.1-2` 与 `libqrencode4`；
  自检全部通过：服务/防火墙单元 active，UDP 18447 监听，TUN `tsubasa-stream`
  地址 `10.10.0.1/24`，nft 表及三条规则存在，`ip_forward=1`，二进制 SHA-256
  与 310.34 版本正确，LICENSE/NOTICE 为 root:root 0644，state/devices/peers/
  TOML/PNG 权限正确。由于使用 `--tsubasa-bin`（无归档），LICENSE/NOTICE 使用
  内置完整 PolyForm Noncommercial 文本与 Required Notice。
- `status_rc=0`：显示 `tsubasa-tun: 310.34`、`udp/18447`、`ip_forward: 1
  (original before install: 0)`、设备 `phone-01 10.10.0.2`；`doctor_rc=0`，无失败项。
  （实测时架构括号为空；随后已修复为从 state 读取 `TSUBASA_ARCH`，离线测试覆盖。）
- TOML 在 165 上用 Python `tomllib` 解析成功，字段与预期一致（`exits =
  ["main=192.168.2.165:18447"]`、`tun-addr = "10.10.0.2/24"`、`dns`、`fec/obfs/
  streams/route/names`；当时版本还含 `route/names`，新版本已移除）；密码与设备状态文件一致（未打印）。
- 二维码：把 165 生成的 `phone-01.png`（0600）复制到本机 WSL，用 `zbarimg` 解码
  得到 URI，再用 Python 验证：前缀正确、base64url 无 `=`/`+`/`/`、zlib 首字节
  `0x78`、解压后与 TOML **521 字节完全相等**（`uri_len=499`）。验证后本机副本已删除。
- 可选握手（在 WSL 中，不在 165 上建 TUN/改路由）：用同一官方 `tsubasa-tun 310.34`
  客户端，密码通过 `TSUBASA_PASSWORD` 环境变量传入，参数为
  `-mode client -server 192.168.2.165:18447 -tun-addr 10.10.0.2/24 -tun tsstream0 -fec -obfs -v`，
  **未传 `-routes`**，`timeout 12s` 运行。客户端输出
  `tsubasa-tun session ...: handshake round trip 5ms, post-quantum keys 3ms after it`
  与 `tsubasa-tun tunnel up, session ... -> 192.168.2.165:18447`；退出码 124 是
  12 秒超时（预期），退出后 `tsstream0` 已消失。该客户端自身是 packet mode，输出
  `PACKET MODE, NOT STREAMS` 警告是预期（正式客户端是 Yamabiko + streams）；本次只
  验证了真实握手/凭据/peers 接受，不代表 Android 流模式端到端性能。
- `new-device tablet` 成功（23:03:27）：分配 `10.10.0.3`，`peers.toml` 有两个 section，
  `tablet.toml`/`tablet.png` 为 0600，`systemctl reload` 成功，服务仍 active，
  `doctor` 再次全部通过。
- `uninstall_rc=0`（23:03:38）：删除两个 unit、`/etc/tsubasa-stream`（state/devices/
  peers/nft 文件）、`/opt/tsubasa/tsubasa-stream`（二进制、LICENSE、NOTICE，随后空目录
  一并 rmdir）、`/opt/tsubasa`（本次创建且为空）、sysctl 文件；`ip_forward` 恢复
  `0`，nft tables 为空，UDP 18447 无监听，TUN 不存在，两个服务 `inactive/not-found`。
- 脚本按设计**不删除**导出的客户端配置；验证后已手动删除 165 的
  `/root/tsubasa-stream-configs`（测试凭据）和 `/tmp/tsubasa-stream-verify` 暂存目录。
  165 上临时安装的 `qrencode`/`libqrencode4` 保留（apt 包按设计不回滚）。

**165 前后快照对比（23:01:07 vs 23:03:55）**

| 项目 | 安装前 | 卸载后 | 差异 |
| --- | --- | --- | --- |
| 现有 `tsubasa-client`/`sing-box`/`yamabiko` 进程 | 18 个 | 18 个原 PID 均在，0 个命令变化 | 对比脚本另匹配到 1 个本次 SSH 的 bash（含路径 `tsubasa-stream-verify`），非现有服务 |
| UDP 监听集合 | 9 项 | 9 项 | 空（18447 及我们的 socket 已消失） |
| TCP 监听集合 | 14 项 | 14 项 | 空 |
| `net.ipv4.ip_forward` | 0 | 0 | 无 |
| nft tables | 空 | 空 | 无 |
| IPv4 路由表 | 原样 | 原样 | 完全一致 |
| 外来 systemd 单元（wg/test-stream/sing-box） | 均 inactive | 均 inactive | 无（本机这些是手动进程） |

**the server：未安装、未连接、未做任何修改。** 165 原本没有 `/opt/tsubasa/tsubasa-tun`；
脚本仍只写自己的子目录，未复用或覆盖任何共享二进制。

## 8. 故障排查

```bash
sudo systemctl status tsubasa-stream.service tsubasa-stream-firewall.service
sudo journalctl -u tsubasa-stream.service -n 100 --no-pager
sudo bash server/deploy-tsubasa-stream.sh doctor
sudo nft list table inet tsubasa_stream
sudo ss -lunp | grep 18447
```

- `doctor` 报 unit/二进制/许可/权限不符：重新执行 `install`（会修复本脚本管理的文件）或 `upgrade`。
- 端口冲突：换 `--port`；脚本不会停止占用该端口的其他服务。
- `open TUN`/`/dev/net/tun` 缺失：VPS 控制面板开启 TUN/TAP；容器需 `--device /dev/net/tun` 与相应 capability。
- 手机扫码后不自动连接是设计行为：APK 先校验并预览，用户确认后才保存/连接；解析失败不会自动连接。
- 中国直连下国内站绕远或名单不生效：确认首页“DNS 入口”为“默认”（或可用的“自建”公网纯 UDP 53
  解析器），并确认服务端已升级到 313.43、`doctor` 通过。默认入口不需要服务端转发器；若显式启用了
  可选转发器，再确认转发器单元为 active、`10.10.0.254:53` 可应答且 853 无 DoT。
- 卸载后客户端配置仍在 out-dir：这是有意保留，请手动销毁；重新安装会生成新密码，旧配置失效。

## 9. 相关文件

- [部署脚本](../../server/deploy-tsubasa-stream.sh)
- [离线测试](../../server/tests/test-deploy-tsubasa-stream.sh)
- [流模式 MVP 交付约定](../design/why-streams-313.md)
