# 版本与更新策略（stream-android）

本目录是 Tsubasa 流模式 MVP 的**固定版本**源码树，不再跟随 Yamabiko 上游自动升级：

- Android 移植基线：`aiyou1124/yamabiko-android`
  `1073ee991c71ded6b790dd7a3aab9251f253a1c9`
- Yamabiko 上游：`AFK-in-RL/yamabiko` `v313.05`
  （`ae31ce7755e535a6d773ce695a1a6fff30d68308`）
- Tsubasa Go 模块：`github.com/AFK-in-RL/tsubasa v1.313.6-0.20261227080004-14fe23b6c97e`
  （**不要改成 `v1.313.5`**：`v1.313.5` tag 早于官方 08:04 UTC 给 Release 补的 socket rmem 修复
  `14fe23b`，上游 `yamabiko v313.05` 的 `go.mod` 本身即指向该伪版本）；上游 `go.mod` 要求 Go
  `1.27.5`。313 与 310/312 属于同一 wire generation（“works with any 310 or 312 at the other end”），
  客户端可先升、服务端后升。
- 仓库内 vendored 核心：`app/libs/yamabiko.aar`（由上述上游以 gomobile 绑定，
  arm64，版本 `v313.05`）；2026-12-27 已从 `ae31ce7` 重建并入库：SHA-256
  `f1652bb23e7ec5d3663e5942895e3264520c6f92b957debc40922b482051d142`，7,097,502 B，
  `libgojni.so` `3b17ad4ad6dae6e2d482fd3fe25c5dd1b4636c2ac15cfecb8d66d54a45ba800a`。
  `app/libs/core-version.txt`（`v313.05`）与 `app/libs/licenses/`（gomobile 解析到
  x/crypto v0.61.0、x/net v0.65.0、x/sys v0.51.0，新增 x/mod、x/sync、x/tools）随重建一并刷新。
- 313.05 mobile 绑定新增 `PacketFlow.ChangeSettings(settings string)`：本 App 在
  `TunnelPackets.kt` 中实现为空操作（本 App 固定出口、分流由 App 侧 `RoutePolicy` 管理，不响应核心
  mesh/切出口运行时改写）；`TunnelSettings` 新增的可选 `inside`/`names` 字段现有解析器天然兼容。

继承自基线的 `.github/workflows/android.yml` 与自动发布脚本已从本目录删除/停用：
GitHub 不执行子目录 workflow，本仓库的 CI 与发布由根目录 `.github/workflows/`
与 `scripts/build-stream-apk.sh` 负责。`scripts/resolve_upstream.py`、
`scripts/test_updates.py` 仅作为上游解析逻辑的参考保留，不参与流模式构建。

升级版本时（需经 Lead 明确批准）：先更新上游 checkout 到新的固定 commit 和 tag，
运行 `bash scripts/build-stream-apk.sh --all --rebuild-core` 重新生成
`app/libs/yamabiko.aar`、`core-version.txt`、`app/libs/licenses/`，再更新
`scripts/build-stream-apk.sh` 中的 `CORE_TAG` / `UPSTREAM_COMMIT` 与根目录
`versions.lock`。不要无审查地升级 `tsubasa-tun` / Yamabiko。
