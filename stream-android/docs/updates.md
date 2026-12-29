# 版本与更新策略（stream-android）

本目录是 Tsubasa 流模式 MVP 的**固定版本**源码树，不再跟随 Yamabiko 上游自动升级：

- Android 移植基线：`aiyou1124/yamabiko-android`
  `1073ee991c71ded6b790dd7a3aab9251f253a1c9`
- Yamabiko 上游：`AFK-in-RL/yamabiko` `v313.43`
  （`00dd9aa243f1be993000579da4210e8cdd2ab021`）
- Tsubasa Go 模块：`github.com/AFK-in-RL/tsubasa v1.313.43`（2026-12-28 的正式 tag，含首访
  名称查询与 313.34 的路由修复）；上游 `go.mod` 要求 Go `1.27.5`。313 与 310/312 属于同一
  wire generation（“works with any 310 or 312 at the other end”），客户端可先升、服务端后升。
- 仓库内 vendored 核心：`app/libs/yamabiko.aar`（由上述上游以 gomobile 绑定，
  arm64，版本 `v313.43`）；2026-12-29 已从 `00dd9aa` 重建并入库：SHA-256
  `c68bf31eee5451910aec3882e550aa06e8e0a5e7ed4f9014058773a14186996e`，7,265,045 B，
  `libgojni.so` `d0a65852c9faf35948159ed5b40236657c73b388c55d9e12f8c390c8e272874d`。
  `app/libs/core-version.txt`（`v313.43`）与 `app/libs/licenses/`（gomobile 的 `go get` 会把
  x/mod、x/sync、x/tools 解析到比上游 `go.sum` 更新的版本）随重建一并刷新。
- 313.05 mobile 绑定新增 `PacketFlow.ChangeSettings(settings string)`：本 App 在
  `TunnelPackets.kt` 中实现为空操作（本 App 固定出口、分流由 App 侧 `RoutePolicy` 管理，不响应核心
  mesh/切出口运行时改写）；`TunnelSettings` 新增的可选 `inside`/`names` 字段现有解析器天然兼容。
- 313.43 mobile 绑定把 `Mobile.TunnelControl` 的返回值改为
  `*mobile.Answer{Status int; Body []byte}`：`YamabikoVpnService.dumpCoreLogs` 已按新签名读取
  `Status` 与 `Body`。
- 313.33 起 DNS 入口改为两档：**默认**（PUBLIC）使用经隧道转发的公共无 DoT 解析器
  （UltraDNS/Vercara `156.154.70.1`、`156.154.71.1`），**自建**（CUSTOM）由手机直连用户自己的
  公网解析器；旧持久化值 `tunnel` / `config` 一律解码为 PUBLIC。服务端转发器改为可选，
  `install` 默认不安装，`upgrade` 保留已安装的，`--no-dns-forwarder` 只移除带脚本标记的文件。
- 版本历史：310.34（首个公开 Release）→ 312.25 → 313.05 → 313.33 → **313.43（当前）**。

继承自基线的 `.github/workflows/android.yml` 与自动发布脚本已从本目录删除/停用：
GitHub 不执行子目录 workflow，本仓库的 CI 与发布由根目录 `.github/workflows/`
与 `scripts/build-stream-apk.sh` 负责。`scripts/resolve_upstream.py`、
`scripts/test_updates.py` 仅作为上游解析逻辑的参考保留，不参与流模式构建。

升级版本时（需经 Lead 明确批准）：先更新上游 checkout 到新的固定 commit 和 tag，
运行 `bash scripts/build-stream-apk.sh --all --rebuild-core` 重新生成
`app/libs/yamabiko.aar`、`core-version.txt`、`app/libs/licenses/`，再更新
`scripts/build-stream-apk.sh` 中的 `CORE_TAG` / `UPSTREAM_COMMIT` 与根目录
`versions.lock`。不要无审查地升级 `tsubasa-tun` / Yamabiko。
