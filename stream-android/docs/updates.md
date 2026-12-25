# 版本与更新策略（stream-android）

本目录是 Tsubasa 流模式 MVP 的**固定版本**源码树，不再跟随 Yamabiko 上游自动升级：

- Android 移植基线：`aiyou1124/yamabiko-android`
  `1073ee991c71ded6b790dd7a3aab9251f253a1c9`
- Yamabiko 上游：`AFK-in-RL/yamabiko` `v310.34`
  （`90e58af184911a80f76281f2c586c2ca544f3592`）
- 仓库内 vendored 核心：`app/libs/yamabiko.aar`（由上述上游以 gomobile 绑定，
  arm64，版本 `v310.34`）；`app/libs/core-version.txt` 与
  `app/libs/licenses/` 必须与它保持一致。

继承自基线的 `.github/workflows/android.yml` 与自动发布脚本已从本目录删除/停用：
GitHub 不执行子目录 workflow，本仓库的 CI 与发布由根目录 `.github/workflows/`
与 `scripts/build-stream-apk.sh` 负责。`scripts/resolve_upstream.py`、
`scripts/test_updates.py` 仅作为上游解析逻辑的参考保留，不参与流模式构建。

升级版本时（需经 Lead 明确批准）：先更新上游 checkout 到新的固定 commit 和 tag，
运行 `bash scripts/build-stream-apk.sh --all --rebuild-core` 重新生成
`app/libs/yamabiko.aar`、`core-version.txt`、`app/libs/licenses/`，再更新
`scripts/build-stream-apk.sh` 中的 `CORE_TAG` / `UPSTREAM_COMMIT` 与根目录
`versions.lock`。不要无审查地升级 `tsubasa-tun` / Yamabiko。
