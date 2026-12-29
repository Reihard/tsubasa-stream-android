# 分流策略归属调整（2026-12-25）

> 2026-12-27 更新：独立的“自定义规则”模式已移除；联网方式为“全局上网 / 中国直连”二选一，
> 中国直连下新增“DNS 入口”与默认折叠的“高级规则”。客户端与服务端需一起升级。
>
> 2026-12-29 更新（当前版本 313.43）：DNS 入口自 313.33 起改为“默认 / 自建”两档——默认使用
> 经隧道转发的公共无 DoT 解析器（UltraDNS/Vercara `156.154.70.1` + `156.154.71.1`），不需要
> 服务端转发器；自建由手机直连用户自己的公网解析器。旧 `tunnel`/`config` 解码为“默认”。

## 决定

- **服务器安装脚本只生成连接配置**：服务器地址/端口、密码、`tun-addr`、传输参数
  （FEC/obfs/streams）等；**不生成 `[route]` 路由策略**（也不生成 `[names]`/`[apps]`）。
  服务端升级后重新生成设备配置。
- **路由策略由 Android App 决定并保存**：联网方式为 `全局上网`（GLOBAL）与 `中国直连`
  （CN_DIRECT，默认）；独立的 `自定义规则` 模式已移除，用户规则作为“高级规则”叠加在
  中国直连之上。
- 扫码导入的 TOML 只含连接字段；App 在连接时把当前分流策略合并成最终 TOML 交给
  Yamabiko 核心。
- **客户端与服务端一起升级**：导入带 `[route]`/`[names]` 的旧服务端 TOML 会被拒绝，提示
  `该配置包含旧版服务端的 [route]/[names] 表，请升级服务端后重新生成配置。`
  不再迁移或原样保留旧表。

## 两种联网方式与 DNS 入口

| 联网方式 | 生成的 `[route]` | 生成的 `[names]` |
| --- | --- | --- |
| 全局上网（GLOBAL） | `domestic = "none"`、`split = "client"`、`ipv6 = "block"`，无 `rules` | `enabled = false` |
| 中国直连（CN_DIRECT，默认） | `domestic = "cn"`、`split = "client"`、`ipv6 = "block"`、`rules = [<用户规则>, "list,cn-proxy.txt,proxy", "list,cn-direct.txt,direct"]`，可选 `direct = [<用户直连 CIDR>]` | `enabled = true` |

- **DNS 入口**（仅中国直连）：`默认`（PUBLIC）= 系统 DNS 指向两个不提供 DoT 的公共解析器
  UltraDNS（Vercara）`156.154.70.1` + `156.154.71.1`（纯 UDP 53）；核心把查询经隧道送到
  服务器，由服务器向上游解析。**不需要服务端转发器**：`server/deploy-tsubasa-stream.sh`
  的 `install` 默认不再安装转发器（`--dns-forwarder` 可选安装，`upgrade` 保留已安装的，
  `--no-dns-forwarder` 只移除带脚本标记的文件）。
  `自建`（CUSTOM）= 用户填写自己服务器上的一个公网 IPv4 解析器地址（必须提供纯 UDP 53 且
  不在 853 提供 DoT）；查询由手机直连该地址、不进隧道，出口 IP 不会出现在 DNS 查询中。
  旧持久化值 `tunnel` / `config` 解码为默认（PUBLIC）。
- 为什么需要 DNS 入口：Android 9+ Private DNS“自动”会把 `1.1.1.1`/`8.8.8.8` 升级为
  DoT（TCP 853）；核心把 DoT 当作普通 TCP 流经隧道送达，而名称台只读取 UDP 53，名单因此
  永远不生效。App 无权修改系统设置，只能决定下发给系统的解析器地址（配置里的 `dns` 行
  保持不变）。
- 全局上网没有名称规则，始终使用配置里的 `dns`。
- 可选的旧式隧道内转发器仍绑定 `10.10.0.254:53`（纯 UDP 53，无 DoT）；默认入口不指向任何
  隧道内地址。
- **高级规则**（仅中国直连，默认折叠）：用户规则 `suffix`/`domain`/`keyword`/`list` →
  `direct`/`proxy`/`block`，以及直连 IPv4 CIDR，叠加在中国直连之上；渲染顺序为用户规则在前，
  随后 `list,cn-proxy.txt,proxy`、`list,cn-direct.txt,direct`。核心按最长后缀优先，等长时
  先写入者生效。
- 内置名单（MIT，v2fly/domain-list-community）：`cn-proxy.txt` 25,874 条 → proxy；
  `cn-direct.txt` 8,701 条 → direct（已从 proxy 名单移除 85 个重叠域名）。重新生成见
  `stream-android/third_party/cn-direct-list/README.md`。
- 首次使用默认 **中国直连 + DNS 入口“默认”**；连接期间不能切换，需要先断开。

## 测试

- 2026-12-25：服务器脚本测试、App 单元测试、debug/unsigned release 构建。
- 2026-12-27 真机（Sony H8296，Android 10，Private DNS 自动，313.05 时期，DNS 入口当时为
  “隧道”）：全新安装默认策略下，国内站直连 TTFB 0.04–0.16 s，国外站干净经出口，`google` 返回 204。
- 2026-12-29：升级 313.43；本地门禁：单测 81/81、lint 0 error / 12 warning、`check-apk.sh`
  debug 79/79 与 signed release 78/78、QR roundtrip PASS、routing roundtrip PASS、服务端离线
  476 passed / 0 failed。313.43 的正式签名包已本地构建并验证，并随 Release `stream-v313.43-100002` 发布。

## 注意

- `domestic = "cn"` 使用核心内置的中国 IPv4 网段表（IP 级兜底），国内**域名**由 App 内置
  双名单负责；两者配合，缺一不可。
- `[apps]` 按应用分流、`socks-listen` 在当前 VpnService 适配器模式仍不支持。
- 服务器生成二维码仍只包含连接配置（含密码）；路由偏好不需要也不应该出现在二维码中。
