# 服务端安装、升级与安全说明（tsubasa-tun 313.43）

本文对应公开仓库的 `server/deploy-tsubasa-stream.sh`（`tsubasa-tun 313.43`）。脚本设计目标：**只管理自己这一份资源，绝不影响同一台服务器上的其它服务**。

## 1. 固定的版本与哈希

| 项目 | 值 |
| --- | --- |
| 版本 | `tsubasa-tun 313.43`（wire protocol 2，generation 310；可与 310/312 客户端互通） |
| linux-amd64 归档 SHA-256 | `7602b5024d66b56d0b546d570c5fe7ea928478d445b0319ab530f4db08e890ae` |
| linux-amd64 `tsubasa-tun` SHA-256 | `18b40c89d8d9f7c409e771290a0ba9bc9ad5b3cd671a638f21e1580ac78be4e4` |
| linux-arm64 归档 SHA-256 | `b46975a6e4e631561d805ec0cbf4b2b7e7526247db7478835fb0f6bb0d698d6e` |
| linux-arm64 `tsubasa-tun` SHA-256 | `e6bc249cbfcff4296b0d8ff1aec51e70c5a8aed648fd75a47c098eeaad0f61e1` |

归档哈希对应上游 2026-12-28 发布的官方 v313.43 Release；官方 `SHA256SUMS-313.43` 文件自身的
SHA-256 为 `cf76ce492cb23249552ca9e7a695f4420dc31db47a5d14a5554f7383b925a521`。

`--tsubasa-bin` / `--tsubasa-url` 只用于替换**同一份固定字节**的获取来源；哈希或 `-version` 输出不符会在写入前拒绝。

## 2. 脚本管理的资源（全部是独立命名）

| 资源 | 值 |
| --- | --- |
| systemd 服务 | `tsubasa-stream.service`（主服务）与 `tsubasa-stream-firewall.service`（只加载/删除自己的 nft 表） |
| 可选 DNS 转发器（仅 `--dns-forwarder`） | `tsubasa-stream-dns-addr.service`（给 TUN 加 `10.10.0.254/32`）与 `tsubasa-stream-dns.service`（只监听隧道地址 UDP 53，无 DoT/853）；**默认不安装** |
| 二进制与许可 | `/opt/tsubasa/tsubasa-stream/tsubasa-tun`、`LICENSE`、`NOTICE`（0755 / 0644） |
| 状态与凭据目录 | `/etc/tsubasa-stream/`（0700）：`state`、`peers.toml`、`nftables.nft`、`devices/<name>` |
| nftables 表 | 仅 `table inet tsubasa_stream`（从不 `flush ruleset`，不修改宿主机其它表） |
| sysctl 文件 | `/etc/sysctl.d/99-tsubasa-stream.conf`（带本脚本标记；卸载时按原值恢复） |
| 默认监听 | UDP `0.0.0.0:18447`（`--port` 可改） |
| 客户端输出目录 | `/root/tsubasa-stream-configs/`（0700）：`<name>.toml`（0600）、`<name>.png`（0600） |

服务端实际启动参数（固定）：
```text
-mode server -listen 0.0.0.0:<端口> -tun-addr 10.10.0.1/24 -tun tsubasa-stream \
-fec -obfs -streams -multi -peers /etc/tsubasa-stream/peers.toml -transport udp -firewall=false
```

### 为什么不传 `-gateway`、且强制 `-firewall=false`

- 不传 `-gateway`：避免 `tsubasa-tun` 自己在宿主机 iptables/nft 里建 NAT/FORWARD 规则并在退出时清理，与宿主机防火墙所有权打架。转发和 NAT 由内核加脚本自己的 `table inet tsubasa_stream` 完成。
- 强制 `-firewall=false`：313.05 上游默认 `-firewall=true` 会自建 `tsubasa_<端口>` nft 表、往宿主机拒绝链插规则，**并接管宿主机当前空闲的 UDP 端口**用于被封端口切换。这会干扰同一台机器上的其它 UDP 服务，因此脚本明确关闭它。
- `-obfs`：313.05 服务端在开启时会自动应答带 obfs 的客户端；脚本保留 `-obfs` 标志以明确声明用途（客户端默认 `[obfs] enabled=true`）。如果客户端改用 `look = "quic"`，服务端不需要改任何参数即可自动识别并回落到真实网站。

## 3. 常用操作

所有修改类命令都支持先加 `--dry-run` 预览计划。**不要用 `bash -x` 运行安装脚本**（会打印含密码的变量）。

```bash
# 预览并安装（默认创建 phone-01）
sudo bash server/deploy-tsubasa-stream.sh install --server-host 203.0.113.10 --dry-run
sudo bash server/deploy-tsubasa-stream.sh install --server-host 203.0.113.10

# 自检与状态
sudo bash server/deploy-tsubasa-stream.sh status
sudo bash server/deploy-tsubasa-stream.sh doctor

# 显示二维码（等同密码，请只在本人终端查看，不要截图或贴到聊天）
sudo bash server/deploy-tsubasa-stream.sh show-qr phone-01

# 新增独立设备（新密码 + 新隧道 IP，不轮换旧设备凭据）
sudo bash server/deploy-tsubasa-stream.sh new-device laptop
sudo bash server/deploy-tsubasa-stream.sh show-qr laptop

# 从旧版本（如 310.34 / 312.25 / 313.05）原地升级二进制到本脚本固定的 313.43
sudo bash server/deploy-tsubasa-stream.sh upgrade --dry-run
sudo bash server/deploy-tsubasa-stream.sh upgrade
sudo bash server/deploy-tsubasa-stream.sh doctor

# 可选：显式安装旧式隧道内 DNS 转发器（10.10.0.254:53，纯 UDP）；或只移除带本脚本标记的文件
sudo bash server/deploy-tsubasa-stream.sh install --server-host 203.0.113.10 --dns-forwarder
sudo bash server/deploy-tsubasa-stream.sh upgrade --no-dns-forwarder

# 卸载（保留 /root/tsubasa-stream-configs 下导出的 TOML/PNG，请手动销毁）
sudo bash server/deploy-tsubasa-stream.sh uninstall --dry-run
sudo bash server/deploy-tsubasa-stream.sh uninstall
```

### 跨版本 `upgrade` 的行为

- `upgrade` 会保留原有 `server-host`、端口、设备名、密码、`tun-addr`、`peers.toml` 和客户端 TOML，只替换固定版本的新二进制并更新 unit（加 `-multi -firewall=false` 等参数），随后重启 **且仅重启 `tsubasa-stream.service`**。
- 脚本刻意只通过重载自己的 nft 表（`delete table inet tsubasa_stream` 后重建该表）来更新防火墙，不会触碰宿主机其他 `nft` 表。
- **DNS 转发器可选**：`install` 默认不安装（App 默认 DNS 入口用经隧道转发的公共解析器，不需要它）；
  `upgrade` 不带选项时保留已安装的转发器、对从未安装的部署不新增；`--dns-forwarder` 强制安装，
  `--no-dns-forwarder` 只移除带本脚本标记的转发器文件与 unit（外来同名文件不会被删除或覆盖）。

## 4. 客户端配置归属

服务器只生成连接/传输字段（`password`、`exits`、`transport`、`tun-addr`、`dns`、`[fec]`、`[obfs]`、`[streams]`）。

分流规则（全局上网 / 中国直连，以及中国直连下的“高级规则”）**由 Android App 决定**并存在手机本地。App 连接时用 `RoutePolicy.merge` 把当前分流策略作为 `[route]` / `[names]` 合并进连接配置传给 Yamabiko 核心；服务端生成的 TOML 不包含 `[route]`、`[names]`、`[apps]` 或 `[gateway]`。

DNS 入口同样由 App 选择：**默认** = 经隧道转发的公共无 DoT 解析器（UltraDNS/Vercara
`156.154.70.1` + `156.154.71.1`，不需要服务端转发器）；**自建** = 手机直连用户自己的公网解析器
（出口 IP 不会出现在 DNS 查询中）。旧持久化值 `tunnel` / `config` 解码为“默认”。

## 5. 安全与并发注意事项

1. **每台设备独立凭据**：最多 64 台设备。切勿让两台设备同时在线时使用同一个 `<name>` 配置（相同 `tun-addr`）：streams 的 TCP 流能正常区分，但 UDP/DNS 回程会被服务端交给最近发包的会话，导致另一台设备网络异常。给第二台设备用 `new-device`。
2. **二维码和 TOML 等同密码**：文件权限为 0600；泄露后目前没有内置的密码轮换子命令，最直接的办法是备份后重装或手动更换 `devices/<name>` 密码并更新 `peers.toml`（更推荐的做法是规划好设备清单后使用 `new-device` 分发）。
3. **卸载不会删除导出的配置**：`<name>.toml` 和 `<name>.png` 需要手动删除或销毁。
