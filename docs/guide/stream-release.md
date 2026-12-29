# Tsubasa 流模式 Android 发布与 CI

本文说明流模式 APK 的版本锁、GitHub Actions 工作流、签名与发布步骤、产物验证、
许可证义务和目前尚未验证的事项。交付约定见
[流模式 MVP 交付约定](../design/why-streams-313.md)。

相关文件：

| 文件 | 作用 |
| --- | --- |
| [versions.lock](../../versions.lock) | 版本、commit、工具链、签名证书指纹与基线哈希的唯一人工维护来源（TOML） |
| [.github/workflows/stream-android.yml](../../.github/workflows/stream-android.yml) | CI：验证、构建、签名、发布 |
| [scripts/build-stream-apk.sh](../../scripts/build-stream-apk.sh) | 本地与 CI 共用的 APK 构建脚本 |
| [stream-android/](../../stream-android/) | 流模式 APK 的权威源码树 |
| [docs/guide/signing.md](stream-release.md) | 既有 Tsubasa 发布证书的生成、备份与轮换说明 |

> 状态（2026-12-29）：版本锁为 Tsubasa / Yamabiko **313.43**，默认 versionCode `100002`，
> 发布 tag `stream-v313.43-100002`。正式签名包
> `tsubasa-stream-v313.43-100002-arm64-release.apk` 已在本地构建并验证（26,501,276 B，SHA-256
> `d995d205228bb9df51984464a63fec5a8a5688ec49451d433b2b0453b597b83d`，证书指纹
> `03:BF:57:14:D7:19:8F:C5:DF:5B:11:26:2B:FF:E6:51:B3:31:2F:C8:74:07:F5:B4:C6:4A:A3:76:F6:FF:BD:02`），
> 已随 [Release stream-v313.43-100002](https://github.com/Reihard/tsubasa-stream-android/releases/tag/stream-v313.43-100002) 发布。本地门禁：单测 81/81、lint 0 error / 12 warning、`check-apk.sh`
> debug 79/79 与 signed release 78/78、QR roundtrip PASS、routing roundtrip PASS、服务端离线
> 476 passed / 0 failed。本文档描述发布机制；历史版本状态见第 10 节变更记录，仍未验证的事项见第 8 节。

## 1. 版本锁

固定组合（与 `versions.lock` 一致）：

| 项目 | 值 |
| --- | --- |
| Tsubasa | `313.43`；Go 模块 `github.com/AFK-in-RL/tsubasa v1.313.43`（见下方说明） |
| Yamabiko 上游 | tag `v313.43`，commit `00dd9aa243f1be993000579da4210e8cdd2ab021` |
| Android 移植基线 | `aiyou1124/yamabiko-android` commit `1073ee991c71ded6b790dd7a3aab9251f253a1c9` |
| 发布包名 | `dev.reihard.tsubasa.stream`（debug 为 `dev.reihard.tsubasa.stream.debug`） |
| versionCode / versionName | `<versionCode>` / `313.43-<versionCode>`；下限 `100000`，默认 `100002` |
| SDK / ABI | minSdk 26，target/compileSdk 35；仅 `arm64-v8a` |
| 工具链 | JDK 17（Temurin）、Android SDK 35、build-tools 35.0.0、NDK 28.2.13676358 |
| Gradle / AGP / Kotlin / Compose BOM | 8.10.2（wrapper 发行包 SHA-256 已锁）/ 8.7.3 / 2.2.21 / 2025.05.01 |
| gomobile / gobind | `golang.org/x/mobile v0.0.0-20261210021432-8278c22f72ca` |
| Go | 由上游 `go.mod` 决定（当前 `go 1.27.5`；本地基线用 1.27.5 验证） |
| runner | `ubuntu-24.04` |
| 发布 tag | `stream-v313.43-<versionCode>` |
| vendored core AAR | `stream-android/app/libs/yamabiko.aar`，SHA-256 `c68bf31eee5451910aec3882e550aa06e8e0a5e7ed4f9014058773a14186996e`，7,265,045 B；`jni/arm64-v8a/libgojni.so` SHA-256 `d0a65852c9faf35948159ed5b40236657c73b388c55d9e12f8c390c8e272874d`（2026-12-29 本地从 `00dd9aa` 重建） |

> 313 与 310/312 属于同一 wire generation（上游：“works with any 310 or 312 at the other end”），
> 客户端可先升、服务端后升；Go 1.27.5 是上游 `go.mod` 的要求。
> `github.com/AFK-in-RL/tsubasa v1.313.43` 是 2026-12-28 的正式 tag（含首访名称查询与 313.34 的
> 路由修复）。313.05 时期上游曾在发布后重建归档、`go.mod` 指向伪版本；313.43 已回到正常 tag。
> CI `core` job 的
> `grep -Fq "github.com/AFK-in-RL/tsubasa ${TSUBASA_GO_VERSION}" go.mod` 与此严格一致。
> `scripts/build-stream-apk.sh` 在 vendored 路径会把实际 AAR 哈希与锁文件比对，`PENDING_*` 或不匹配直接拒绝构建。

### 1.1 谁读取 `versions.lock`

- **workflow** 的 `prepare` job 用 `python3` 的 `tomllib` 读取它，并校验 schema、tag 与
  versionCode 的一致性、release 资格（见 3.1）；`jdk`、`sdk_platform`、`build_tools`、
  `ndk`、包名、versionName 前缀、tag 前缀、`release.latest`、`core.vendored_aar_sha256` 等
  都从该文件传给后续 job。**改版本只改 `versions.lock`，workflow 无需改。**
  `prepare` **不引用任何签名 secret**；签名 secrets 只在 `release` job 的第一步和签名步骤
  中读取（见 4）。
- **build job** 用锁里的工具链/SDK 值校验源码树里的 `gradle-wrapper.properties`、
  `build.gradle.kts`、`app/build.gradle.kts`、`scripts/build_core.py` 与 lock 一致，并校验
  vendored AAR 的 SHA-256。不一致会失败，防止“锁写一套、实际构建另一套”。
- **core job** 校验 pinned 上游 `go.mod` 里的 Tsubasa 版本与 `go` 版本。
- `scripts/build-stream-apk.sh` **不读取** `versions.lock`，它自带同样的常量
  （`CORE_TAG`、`BASELINE_COMMIT`、`UPSTREAM_COMMIT`、`NDK_VERSION` 等）。升级时必须同时
  修改脚本常量与本文件，并跑完整 CI；build job 的 pin 校验会发现漏改。
- `versions.lock` 中 `[toolchain]` 的 `gomobile_module`、`go_local_verified`，`[artifacts]`
  的 `dir`/`metadata`，`[baseline]` 等是**说明性/审计用**字段，不参与 workflow 逻辑。

### 1.2 升级流程（不自动跟随上游）

本工作流**没有** `schedule`，不解析 `latest`，不查询 GitHub Releases，也不会自动更新任何
版本。升级只能由人发起：

1. 选定新的 Yamabiko tag/commit 与对应的 Tsubasa 版本，在本地完成源码移植与真机/测试验证；
2. 同步修改 `versions.lock`、`scripts/build-stream-apk.sh` 常量、`stream-android/` 的 AAR /
   许可文件 / 移植说明；
3. 跑 `bash scripts/build-stream-apk.sh --rebuild-core --all` 与完整的 GitHub Actions；
4. 以新版本号发布新的 tag。已有 tag 的 Release 不会被覆盖。

## 2. 触发方式

| 事件 | 条件 | 结果 |
| --- | --- | --- |
| `push` 分支 | `main` 或 `develop`，且改动命中 `stream-android/**`、`scripts/build-stream-apk.sh`、`.github/workflows/stream-android.yml`、`versions.lock` 之一 | 运行 prepare → core → build；**不创建 Release**。versionCode 默认取 `versions.lock` 的 `version_code_default`（当前 `100002`） |
| `push` tag | tag 名匹配 `stream-v313.43-<versionCode>`，且 commit 是默认分支祖先、versionCode 大于既有 `stream-v*` tag/release | 运行 prepare → core → build → release（需 environment 审批）。**四个签名 secrets 齐全时**签名并创建 GitHub Release；全缺时 release job 警告并跳过签名/发布，只保留 debug/unsigned artifact；部分配置则失败 |
| `workflow_dispatch`（分支） | 可选输入 `version_code`（默认 `100002`） | 只构建、上传 artifact；`publish=true` 会被拒绝；`version_code` 可用来试跑其他版本号；**不进入 release job** |
| `workflow_dispatch`（tag） | 可选输入 `publish`（默认 `false`） | `version_code` 输入被忽略（以 tag 为准）；未勾选只构建 artifact（仍校验祖先）；勾选 `publish` 才进入 release job，经 environment 审批且签名成功才创建 Release |
| 其他 tag / 其他分支 | 不匹配 | 不运行 |
| `pull_request` / `schedule` | — | **不触发**（因此 fork PR 拿不到任何 secrets） |

补充：

- tag 必须严格匹配 `stream-v313.43-<数字>`；`stream-v312.26-…` 等与锁不一致的 tag 会在
  prepare 失败。tag 推送不评估 `paths` 过滤。
- **发布资格（prepare 用 `gh api` + `github.token` 只读校验，不涉及签名 secrets）**：
  - tag 指向的 commit（`github.sha`）必须是默认分支
    （`github.event.repository.default_branch`）的祖先：`compare/<sha>...<default>` 的
    status 只能是 `ahead` 或 `identical`；否则失败。**禁止从任意分支推 `stream-v*` tag 触发
    发布**。发布前必须先把提交合入默认分支。
  - 当 `publish` 为真（tag push 或 tag 上 dispatch 且勾选 `publish`）时，`versionCode`
    必须严格大于既有 `stream-v*` tag 与 GitHub Release 中的最大 versionCode；同一 tag 已有
    Release 时直接失败（不覆盖已发布 APK）。
  - `versionCode` 必须在 `[100000, 2100000000]` 内；tag 与 versionCode 一一对应。
- **发布门禁**：`release` job 使用受保护 environment `stream-release`（见 4.3），建议配置
  required reviewers，并把 deployment branches/tags 限制为 `stream-v*` tag。
- 签名 secrets 只在 `release` job 中引用；`prepare`/`core`/`build` 完全不引用 secrets。
- 并发组为 `stream-android-${{ github.ref }}`，`cancel-in-progress: false`：同一 ref 的发布
  不会被后一次运行取消。
- 顶层 `permissions: contents: read`；只有 `release` job 申请 `contents: write`。

## 3. 工作流结构

```
prepare ──┬─> core  ──┐
          └─> build ──┴─> release（仅 publish=true 且 ref 为 tag；environment 审批后才读 secrets）
```

### 3.1 `prepare`

- 读取 `versions.lock`，校验 schema、版本关系、tag 格式、versionCode 范围；
- 计算产物 stem：`tsubasa-stream-v313.43-<versionCode>-arm64`、Release tag 与是否发布；
- tag 事件：用 `gh api`（`github.token`，只读）校验 commit 是默认分支祖先；`publish` 时再
  校验 versionCode 严格大于既有 `stream-v*` tag/release 的最大值，且同一 tag 没有既有
  Release（见第 2 节）；
- **不引用任何签名 secret**；签名是否齐全由 `release` job 第一步判断；
- 把结论写入 job summary。

### 3.2 `core`（重建 core AAR，验证门禁）

- checkout 固定上游 `AFK-in-RL/yamabiko` @ `00dd9aa…` 到 `.upstream/yamabiko`；
- 用上游 `go.mod` 安装 Go，`go mod verify`、`go test -mod=readonly -count=1 ./mobile`
  （该提交的 `mobile` 包实际没有测试文件，这一步是编译验证）；
- 执行 `bash scripts/build-stream-apk.sh --rebuild-core --skip-tests --debug --build-number <code>`，
  由 gomobile 从 pinned 上游重建 `yamabiko.aar`；
- 校验 `build-info.json` 中 `core.source=rebuilt`、commit、tag 与实际 AAR SHA-256；
- 上传 artifact `<stem>-core-rebuilt`（`yamabiko.aar`、`core-version.txt`、
  `build-info.json`、`build-info.md`、`SHA256SUMS`、`rebuild-comparison.txt`）。

**取舍（Lead 2026-12-24 决定）**：发布 APK 由 `build` job 使用仓库内 vendored、SHA-256 固定的
AAR 构建；`core` job 只证明“固定上游源码可以重建”。重建 AAR 与 vendored AAR **不保证字节
一致**——`build_core.py` 会在临时副本里 `go get golang.org/x/mobile/bind@<固定版本>`，把
`x/crypto`、`x/net`、`x/sys` 等解析到比上游 `go.sum` 更新的版本。因此 workflow 只记录
`byte-identical: true/false` 并打印 notice，**不把它当硬门禁**。后续若能固定 Go 依赖图，
再升级为“重建哈希必须等于 vendored”的硬门禁。

### 3.3 `build`（测试、lint、组装 APK）

- 校验 vendored `stream-android/app/libs/yamabiko.aar` 的 SHA-256 等于 `versions.lock`；
- 校验源码树中的 Gradle wrapper SHA-256、AGP/Kotlin/Compose BOM/gomobile 版本、SDK 级别与
  ABI 均与 lock 一致；
- 不设置任何 `TSUBASA_STREAM_*` 签名环境变量，执行
  `bash scripts/build-stream-apk.sh --all --build-number <code>`，即：
  `:app:testDebugUnitTest :app:lintDebug :app:assembleDebugAndroidTest :app:assembleDebug :app:assembleRelease`；
- 校验 `build-info.json`：schema、版本、core 为 `vendored` 且哈希正确、单元测试失败/错误为
  0、lint error 为 0、instrumentation APK 已编译但未执行、release 为 unsigned；
- 校验 APK：包名/versionCode/versionName、仅 `arm64-v8a`、release 无
  `application-debuggable`、manifest `allowBackup=false` 且未设 `debuggable=true`、
  `zipalign -c -P 16 4`、含 `assets/LICENSE`、`assets/NOTICE`、
  `assets/third_party/tsubasa/{LICENSE,NOTICE}`、`assets/dependencies/Go.txt` 与
  `lib/arm64-v8a/libgojni.so`，并核对 `assets/NOTICE` 的 Required Notice 行与
  `assets/LICENSE` 首行；
- 为每个 artifact 重新生成只包含本 artifact 的 `SHA256SUMS`，上传：
  - `<stem>-debug`（14 天）：debug APK、`SHA256SUMS`、`build-info.json`、`build-info.md`；
  - `<stem>-release-unsigned`（14 天）：unsigned release APK、`SHA256SUMS`、
    `build-info.json`、`build-info.md`（其中 `release.signed=false`、`signing=unsigned`）。

### 3.4 `release`（独立签名并发布）

- `needs: [prepare, core, build]`；`if: publish == true && github.ref_type == 'tag'`；
  `environment: stream-release`（需在仓库设置中配置 required reviewers 与 deployment
  branches/tags；见 4.3）；
- 第一步 `Check signing secrets (release job only)` 才读取四个签名 secrets：
  - 四个齐全 → `mode=signed`，后续步骤执行；
  - 全缺 → `mode=unsigned`，写 warning 到日志/step summary，**跳过后续全部签名与发布步骤**
    （job 以成功结束，不创建 Release；只保留 build job 的 debug/unsigned artifact）；
  - 部分配置 → 该步直接失败，不降级、不发布；
  - `ANDROID_KEY_ALIAS` 必须等于 `versions.lock` 的 `[signing] expected_alias`（`tsubasa`）；
- 后续签名步骤仅在 `mode == signed` 时执行：
- **不 checkout、不执行仓库代码**，只下载 `-release-unsigned` artifact；重新校验
  `SHA256SUMS`、`build-info.json` 与 APK 的一致性、包名/版本/ABI/allowBackup/zipalign/
  许可资产后再签名；
- 用 `apksigner` 对 unsigned release APK 签名，输出
  `tsubasa-stream-v313.43-<code>-arm64-release.apk`；
- 校验 v2 签名方案、不是 Android Debug 证书、签名证书 SHA-256 **等于**
  `versions.lock` 中的 `[signing] expected_certificate_sha256`（证书 pin）；
- 更新 `build-info.json` / `build-info.md`：`release` 条目与 `artifacts[]` 中 release 条目
  改为签名后的文件名、大小、SHA-256、`signed=true`、`signing="apksigner (release job)"`、
  `certificateSha256`（大写冒号分隔）、`certificateDn`、`signatureSchemes={"v2": true}`；
  同步更新 `verification.artifacts[]` 中 release 的 `assertions`（替换 unsigned 断言）并新增
  `ciSigning`（证书主题/指纹、v2、工作流运行链接）；`build-info.md` 的 release 表格行、
  Verification 行与 Notes 同步改写并追加 CI signing 小节；去掉“UNSIGNED”备注；重算
  `SHA256SUMS`（只列签名 APK）；
- 上传 `<stem>-release`（30 天）：签名 APK、`SHA256SUMS`、`build-info.json`、
  `build-info.md`；
- 用 `gh release create` 创建 GitHub Release（`--latest=false`，不抢占 latest），资产为
  签名 APK、`SHA256SUMS`、`build-info.json`、`build-info.md`。Release 说明包含版本/来源、
  证书指纹、SHA-256、验证命令、许可证与 Required Notice。

> 由于 `release` job 在 tag push 时就会运行（环境审批可能先发生），**没有签名 secrets 的
> tag push 仍会进入 `release` job**，审批后只得到 warning，不会签名或发布。若不想收到这类
> 审批请求，不要推 tag，或先用分支 `workflow_dispatch` 验证构建。

## 4. 签名

### 4.1 Secrets

签名沿用 [docs/guide/signing.md](stream-release.md) 记录的现有 Tsubasa 发布证书，**不新建证书**。

四个 secret 建议只保存为受保护 environment `stream-release` 的 **Environment secrets**
（Settings → Environments → `stream-release` → Environment secrets），不要同时保存为
repository secrets：repository secrets 可以被任何引用它们的 workflow job 读取，而
environment secrets 只有在 `release` job 通过 environment 审批后才可用。

| GitHub Actions secret（`stream-release` environment） | 内容 |
| --- | --- |
| `ANDROID_KEYSTORE_BASE64` | 现有发布 keystore（`~/.tsubasa-signing/tsubasa-release.jks`）的 base64；workflow 会去掉换行后解码 |
| `ANDROID_KEYSTORE_PASSWORD` | keystore store password（`signing.properties` 的 `storePassword`） |
| `ANDROID_KEY_ALIAS` | 必须为 `tsubasa`（workflow 与 `versions.lock` 的 `expected_alias` 比对） |
| `ANDROID_KEY_PASSWORD` | key password（`signing.properties` 的 `keyPassword`；四个都必须非空） |

证书（来自 `docs/guide/signing.md`，同时写入 `versions.lock`）：

| 项目 | 值 |
| --- | --- |
| 别名 | `tsubasa` |
| 算法 | RSA 4096，SHA256withRSA |
| 有效期 | 2026-12-24 至 2056-12-16 |
| 证书 SHA-256 | `03:BF:57:14:D7:19:8F:C5:DF:5B:11:26:2B:FF:E6:51:B3:31:2F:C8:74:07:F5:B4:C6:4A:A3:76:F6:FF:BD:02` |

设置方式（示例，不要把密钥或密码贴进 issue、聊天或仓库）：

```bash
# 在 WSL 中；keystore 不进仓库。先创建 environment `stream-release` 并配置保护规则（见 4.3）。
base64 -w0 ~/.tsubasa-signing/tsubasa-release.jks > /tmp/tsubasa-release.b64
gh secret set ANDROID_KEYSTORE_BASE64 --env stream-release --repo Reihard/Tsubasa-Android < /tmp/tsubasa-release.b64
shred -u /tmp/tsubasa-release.b64
gh secret set ANDROID_KEYSTORE_PASSWORD --env stream-release --repo Reihard/Tsubasa-Android
gh secret set ANDROID_KEY_ALIAS --env stream-release --repo Reihard/Tsubasa-Android --body tsubasa
gh secret set ANDROID_KEY_PASSWORD --env stream-release --repo Reihard/Tsubasa-Android
```

若之前已在 repository 级别设置过同名 secret，应删除 repository 级别的那份，避免任何 job
绕过 environment 读取。

### 4.2 行为约定

- **四个 secrets 齐全**：`build` 仍只出 unsigned release；`release` job 在 `core` 与 `build`
  都成功、environment 审批通过后签名并（tag 触发时）发布。
- **一个都没有**：只出 debug 与 unsigned release artifact；artifact 名称、`build-info.json`、
  `SHA256SUMS`、job summary 都明确标记 `unsigned`/`debug`；`release` job 的第一步会写
  warning 并跳过签名/发布，不创建 Release。
- **只设置一部分**：`release` job 的第一步直接失败并列出缺失项，不降级、不发布。
- **证书指纹不匹配**：`release` 失败，不创建 Release。若确实要更换发布密钥，必须同时更新
  `versions.lock` 的 `expected_certificate_sha256`（以及本文件、`docs/guide/signing.md`），
  并经过 Lead 审核；不要为了“让 CI 通过”随手改 pin。
- **keystore 只在 `release` job 的签名步骤解码**到 `$RUNNER_TEMP`（`umask 077`，步骤结束
  `trap` 删除）；`prepare`/`build`/`core` job 完全不引用签名 secrets；没有 PR 触发。
  `release` job 的第一步只在内存中判断四个 secret 是否非空，不输出其值。
- **备份/轮换**：沿用 `docs/guide/signing.md`。丢失 keystore 后无法再发布可覆盖安装的更新；
  怀疑泄露时按该文处理，不要直接换 key 后覆盖发布。
- **为什么不在 build job 里签名**：Gradle 构建会执行仓库代码与依赖的构建脚本；把 keystore
  放在独立、不 checkout 代码的 `release` job 里，能把签名材料与构建环境隔离。代价是
  `release` job 需要重新校验 APK 并更新 `build-info`/`SHA256SUMS`（见 3.4）。
- 本地需要签名时，`scripts/build-stream-apk.sh` 也支持 `TSUBASA_STREAM_KEYSTORE`（或
  `TSUBASA_STREAM_KEYSTORE_BASE64`）、`TSUBASA_STREAM_KEYSTORE_PASSWORD`、
  `TSUBASA_STREAM_KEY_ALIAS`、`TSUBASA_STREAM_KEY_PASSWORD`；CI **不使用**这条路径，以免
  secrets 进入 build job。两条路径的产物命名一致（`…-release.apk`）。

### 4.3 仓库保护设置（发布前必须由管理员配置）

工作流本身只能做“tag commit 是默认分支祖先 + versionCode 单调 + 同一 tag 不重复发布 +
environment 审批”的检查；以下 GitHub 设置需要管理员在仓库里完成（本任务不修改仓库设置）：

1. **默认分支保护**：Settings → Branches → 保护默认分支（`main` 或 `develop`，以
   `github.event.repository.default_branch` 为准）：要求 PR 审核、禁止强推/删除、限制可推送
   人员；建议对 `.github/workflows/**`、`scripts/build-stream-apk.sh`、`versions.lock`、
   `stream-android/**` 启用 CODEOWNERS 审核。
2. **environment `stream-release`**：Settings → Environments → New environment →
   `stream-release`：
   - **Required reviewers**：至少 1 人（建议 2 人，并开启 Prevent self-review）；
   - **Deployment branches and tags**：选择 Selected branches and tags，只允许 tag
     `stream-v*`（`release` job 只在 tag 上运行；分支 dispatch 不会进入 release job）；
   - 把 4.1 的四个 secret 作为 **Environment secrets** 放在这里（不要放 repository
     secrets）。
3. **tag 保护**：Settings → Rules → Rulesets（或 Tag protection rules）为 `stream-v*`
   增加规则，只允许发布管理员创建/删除 tag；建议同时开启 tag/commit 签名验证（工作流目前
   **不**校验 GPG/SSH 签名，只校验 commit 在默认分支历史中）。
4. **Workflow 改动审批**：限制谁可以修改 `.github/workflows/stream-android.yml`；有写权限
   的协作者若能把恶意 workflow 推到可运行分支，仍可能绕过 environment 直接读取 repository
   secrets，因此 **签名 secrets 必须只存在于 `stream-release` environment**，并限制
   environment 审批人。
5. 不要给 fork PR 配置 secrets；本工作流没有 `pull_request` 触发，fork 也无法读取
   environment secrets。

> 上述保护规则没有配置时，`environment: stream-release` 仍会让 release job 运行，但**没有
> 审批门禁**（GitHub 对不存在的 environment 自动创建且默认无保护）。首次发布前请确认
> Settings → Environments 中已看到 `stream-release` 且规则生效。

## 5. 发布一次正式版

1. 确认 `stream-android/` 的代码、vendored AAR、许可文件与 `versions.lock` 已按变更更新，
   `scripts/build-stream-apk.sh` 常量同步；
2. 确定新的 `versionCode`（必须大于上一次发布，≥ 100000）；`versionName` 自动为
   `313.43-<versionCode>`；
3. 完成 4.3 的仓库保护设置（默认分支保护、environment `stream-release` 的 required
   reviewers 与 deployment branches/tags、`stream-v*` tag 规则、签名 secrets 只放在
   environment）；
4. 把发布提交合入**默认分支**（`main` 或 `develop`）并跑通一次分支 push 的 CI（或本地
   `--all`）；tag 必须指向默认分支历史中的 commit；
5. 在对应 commit 打并推送 tag：`stream-v313.43-<versionCode>`；versionCode 必须大于既有
   `stream-v*` tag/release；
6. CI 自动完成 prepare（发布资格检查）→ core 重建验证 → 测试/lint/assemble → 进入
   `stream-release` environment 等待审批；
7. 审批人确认来源后批准：若四个签名 secrets 已配置，CI 独立签名并创建 GitHub Release；
   若未配置，release job 写 warning 并跳过签名/发布（**不会**创建 Release，只有
   debug/unsigned artifact）；部分配置则失败；
8. 检查 Release 资产与 `SHA256SUMS`，在真机验收后分发。

也可以不推 tag：在 `stream-v313.43-<code>` 对应的 tag 上运行 `workflow_dispatch`，勾选
`publish`（默认不勾）后手动触发发布。分支上的 `workflow_dispatch` 永远不发布。

**重复发布保护**：同一个 tag 已存在 GitHub Release 时 prepare 与 release job 都会失败，
不会覆盖已发布的 APK。需要重新发布时提升 `versionCode` 并推新 tag。

**签名与上传现状**：工作流设计了独立的 CI `release` job（见 3.4），但公开仓库未配置
`ANDROID_KEYSTORE_*` secrets，签名 job 目前被跳过。已发布的正式包（含本次 313.43）均由本地
`scripts/build-stream-apk.sh --release` 用现有发布证书签名，再上传到 GitHub Release；
`check-apk.sh`、证书 pin 与 `build-info` 断言用于本地自证。审计 P1-3 指出的“本地脚本自证不足、
应由 CI 独立 job 断言”的问题仍成立，CI 独立签名 job 尚未实跑（见第 8 节）。

## 6. 产物与验证

### 6.1 名称

`<stem>` = `tsubasa-stream-v313.43-<versionCode>-arm64`。

| Artifact / 文件 | 说明 |
| --- | --- |
| `<stem>-debug` | debug APK（包名 `.debug`，debug 签名，可调试）；与 release 包共存 |
| `<stem>-release-unsigned` | unsigned release APK，仅作为 `release` job 的输入；**不可分发** |
| `<stem>-release` | 签名后的正式 APK（仅签名 secrets 齐全时） |
| `<stem>-core-rebuilt` | `core` job 从固定上游重建的 AAR 与元数据（验证证据） |
| Release 资产 | `<stem>-release.apk`、`SHA256SUMS`、`build-info.json`、`build-info.md` |

`artifacts/stream-android/` 在仓库根 `.gitignore` 中，不入库；CI 产物通过 artifact / Release
交付。unsigned 与 signed 的 APK 字节不同，SHA-256 也不同：**正式包以 Release 的
`SHA256SUMS` 为准**，不要拿 unsigned artifact 的哈希去比对签名包。

### 6.2 本地验证命令

```bash
cd <下载的 release 资产目录>
sha256sum -c SHA256SUMS
apksigner verify --verbose --print-certs tsubasa-stream-v313.43-<code>-arm64-release.apk
aapt dump badging tsubasa-stream-v313.43-<code>-arm64-release.apk | grep -E "package:|native-code|application-debuggable"
aapt dump xmltree tsubasa-stream-v313.43-<code>-arm64-release.apk AndroidManifest.xml | grep -E "allowBackup|debuggable"
zipalign -c -P 16 4 tsubasa-stream-v313.43-<code>-arm64-release.apk
unzip -l tsubasa-stream-v313.43-<code>-arm64-release.apk | grep -E "assets/(LICENSE|NOTICE|third_party|dependencies)"
```

预期：`sha256sum -c` 输出 `OK`；`apksigner` 显示 `Verifies`、v2 `true`、证书 SHA-256 为
`03:BF:57:14:…`；badging 的包名为 `dev.reihard.tsubasa.stream`、versionCode 与
versionName 正确、`native-code` 只有 `arm64-v8a`、没有 `application-debuggable`；
manifest 的 `allowBackup` 为 `0x0`；`zipalign` 无输出且退出码 0。

### 6.3 工作流中的断言（build CI 已在 develop 实跑成功；release job 未验证）

- prepare：schema、版本关系、tag 格式、versionCode 范围；tag 事件用 `gh api` 校验 commit
  是默认分支祖先；`publish` 时校验 versionCode 严格大于既有 `stream-v*` tag/release 的
  最大值、同一 tag 没有既有 Release。**prepare 不读取签名 secrets。**
- core：上游 commit、`go.mod` 中 Tsubasa/go 版本、`go mod verify`、`go test ./mobile`、
  rebuilt 元数据与实际 AAR 哈希；
- build：vendored AAR 哈希、工具链/SDK pin、单元测试与 lint 结果、`build-info` 字段
  （含 `toolchain.buildTools=35.0.0`、`verification`、`licenses`、各 artifact 的证书字段）、
  包名/版本/ABI/debuggable/allowBackup/zipalign、APK 内 `licenses.assets` 列出的全部许可
  资产（当前 27 个，含 `MavenDependencies-LICENSE`、`Apache-2.0.txt`、CameraX/ZXing/libyuv）
  与 Required Notice；
- release：第一步检查 secrets（四个齐全 / 全无则警告并跳过 / 部分失败 / alias 必须为
  `tsubasa`）；仅在齐全时执行后续：重新做 build 的 APK 断言、v2 签名、非 debug 证书、
  证书 SHA-256 pin、签名后 `zipalign`、全部许可资产、`SHA256SUMS` 重算、Release 不存在；
  签名后把 `build-info` 的 release 证书/签名方案/验证断言与 `build-info.md` 的对应行同步
  为签名后的值。

### 6.4 安装注意

- 正式包与 debug 包包名不同，可以共存；debug 包是 `debuggable=true`，**不要**在 debug
  包里导入真实服务器配置/密码（见 `docs/guide/signing.md` 的说明）；
- 与旧签名或不同包名的 APK 不能覆盖安装，需要先卸载；
- 这是流模式 MVP 的实验性构建，不是应用商店版本；真机/VPN 验收状态以仓库验证记录为准。

## 7. 许可证合规

### 7.1 许可与义务

- Yamabiko（`AFK-in-RL/yamabiko`）与 Tsubasa（`AFK-in-RL/tsubasa`）采用
  **PolyForm Noncommercial License 1.0.0**
  （<https://polyformproject.org/licenses/noncommercial/1.0.0>）；Android 移植基线
  `aiyou1124/yamabiko-android` 的 `LICENSE`/`NOTICE` 与之相同。仅限非商业用途。
- `NOTICE` 与 `third_party/tsubasa/NOTICE` 均含：
  `Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)`。
- 分发副本时，必须让接收者同时获得许可条款（或条款 URL）以及 `Required Notice:` 行；
  不得移除 `LICENSE`、`NOTICE`、`third_party/tsubasa/` 与依赖许可文本。修改/新作品同样受
  非商业条款约束。
- APK 内当前携带 **27 个许可资产**（`build-info.json` 的 `licenses.assets`）：
  `assets/LICENSE`、`assets/NOTICE`、`assets/third_party/tsubasa/{LICENSE,NOTICE}`、
  `assets/third_party/cn-direct-list/{LICENSE,README.md}`、
  `assets/dependencies/` 下的 `Go.txt`、`Apache-2.0.txt`、`MavenDependencies-LICENSE`、
  `libyuv-LICENSE`、CameraX 5 个模块、ZXing、gvisor/btree/x/*（含 `golang.org_x_exp`）等 Go 模块许可。其中
  `MavenDependencies-LICENSE` 列出 102 个 runtime Maven 模块（AndroidX、Compose、Kotlin、
  coroutines、CameraX、ZXing）并附 Apache-2.0 全文——这是 2026-12-24 stream-hardening
  （task-6）补齐的，对应审计 P1-1。CI 会断言 `licenses.assets` 中的全部路径都存在于 APK，
  并显式断言前四项、`Go.txt`、`Apache-2.0.txt`、`MavenDependencies-LICENSE`、
  `libyuv-LICENSE`；同时核对 Required Notice 行与 `LICENSE` 首行。Release 说明中也包含
  许可 URL 与 Required Notice。
- 以上是工程侧的合规检查，不构成法律意见；公开分发前应以 `stream-audit` 的审计结论为准。

### 7.2 已知缺口 / 待审计确认

- **审计结论**：[stream-release-audit.md](stream-release.md)（2026-12-24）
  当前结论为 **“不可发布”**，P0 未闭合前不应对外分发正式包。与本发布流程直接相关的有：
  P0-2 尚无正式签名 release APK、也尚未验证签名（CI 未实际跑过）；P1-1 Maven 依赖许可在
  初版审计中缺失，已由 2026-12-24 stream-hardening（task-6）补齐到 APK
  （`MavenDependencies-LICENSE` 列出 102 个 runtime 模块，另有 `Apache-2.0.txt`、
  CameraX/ZXing/libyuv 许可），仍需审计复审确认；P1-2 签名 secrets/发布绑定（本文档已按
  Lead 要求把 secrets 移入受保护 environment 并加入默认分支祖先、versionCode 单调、
  environment 审批说明，但仓库设置需管理员落实）；P1-3 本地构建脚本的签名/元数据自证不足
  （正式发布应以 CI 的独立断言为准，本地签名包只作测试）；P2-1 核心依赖漂移（见 3.2、8）。
- **Maven 依赖许可（P1-1，已做工程修复、待审计复审）**：`app/libs/licenses/` 现在包含
  `MavenDependencies-LICENSE`（102 个 runtime 模块）、`Apache-2.0.txt`、CameraX 5 个模块、
  ZXing、libyuv 等许可；`bundleLicenses` 会把这些资产打包进 APK，CI 断言全部资产存在。
  清单是否覆盖全部 runtime/传递依赖、各依赖的 NOTICE 是否完整，仍需 `stream-audit` 复审。
- **Go 依赖许可文件名**：`build_core.py` 只复制模块目录下名为 `LICENSE`、`LICENSE.txt`、
  `NOTICE` 的文件；使用 `COPYING` 等其它文件名的模块可能漏掉。需审计核对依赖清单。
- **仓库自身许可**：本仓库根目录目前没有单独的 `LICENSE`；APK 携带的是上游移植树与
  Tsubasa 的许可文本。自有代码的许可声明由项目所有者决定，审计时一并确认。
- 第三方许可文本的完整性、NOTICE 汇总与“非商业用途”分发边界，均以 `stream-audit` 报告
  （`docs/reviews/stream-release-audit.md`）为准；CI 不替代法律审计。

## 8. 未验证项与已知限制

> 2026-12-29 注：以下清单写于 2026-12-24/25 初版发布机制落地时，保留为历史记录。
> 此后本地已用现有发布证书签名并验证过正式包（310.34、313.05、313.43）；313.43 的正式签名包
> 已在本地构建并验证，并随 [Release stream-v313.43-100002](https://github.com/Reihard/tsubasa-stream-android/releases/tag/stream-v313.43-100002) 发布。CI 的 `release` job 仍未用真实 secrets
> 实跑；instrumentation 未执行，313.43 真机为 Sony H8296 / Android 10 单设备部分验证（连接、出口、国内直连），完整矩阵未跑。

工作流按契约与源码实际接口编写。已做的**本地**检查：YAML 解析、每个 `run` 块的
`bash -n`、内嵌 Python 编译；`prepare` 的分支/tag/versionCode/发布资格逻辑用 `gh` stub
模拟；`release` 的 secrets 检测逻辑模拟；用 task-6 hardening 后的真实 unsigned release APK
（`6788ca89…`）在 WSL + build-tools 35.0.0 上跑通更新后的 build job APK 校验步骤（含
`verification`、`licenses` 与当时的许可资产清单）；用**临时测试 keystore** 模拟 release job 的
`apksigner` 签名、证书解析/pin、`build-info` 新证书字段（`certificateSha256`/
`certificateDn`/`signatureSchemes`）与 `verification`/`build-info.md` 更新、`SHA256SUMS`
重算。
**以下尚未实际验证**：

1. **release/signing job 未在 GitHub Actions 上运行过**：build CI 已在 develop 实跑成功
   （run `51619491887`：prepare/core/build success），但 branch push 不触发 release job，
   也没有真实签名 secrets 的运行证据；**没有由 CI 签名并发布的 GitHub Release**。本地
   已用 Tsubasa 发布证书产出签名 release。`gh api` 的 compare/tags/releases 查询只用
   stub 测试过，未在真实 tag 发布路径上执行。
2. **未用真实 secrets 签名**：本地只用**临时测试 keystore** 验证了 `apksigner` 调用、输出
   解析（`Verifies`、v2、证书 SHA-256/主题）、证书 pin 与 `build-info` 补丁；没有用真实的
   Tsubasa 发布证书（`03:BF:57:14:…`）签过。首次配置真实 secrets 后建议先在 tag 上
   `workflow_dispatch` 并勾选 `publish` 验证；在此之前 P0-2 仍未闭合。
3. **core job 未在 ubuntu-24.04 上跑过**：Go 由 `go.mod` 安装为 1.27.3（本地用 1.27.5）。
   `stream-android` 子代理在本地用 Go 1.27.5 跑通了 `--rebuild-core --all`，重建 AAR
   SHA-256 为 `099806c96efe622ac0640201c17bdffc91726062f8b15ecd1c118f28886f14b6`，与
   vendored `2e575…` 不同（设计上不要求相等）；CI 的 Go 1.27.3 结果未验证。若依赖漂移
   导致构建失败或哈希变化，需要单独评估是否固定 Go 依赖。
4. **Android 移植树**：`stream-android` 子代理本地验证了 task-6 hardening 后的 `--all`
   （vendored AAR，无 secrets，build-tools 35.0.0，2026-12-24T15:20:25Z）：38 个单元测试
   通过、lint 0 error/12 warning；debug SHA-256 `5c282dd6…`（25,606,756 B）、unsigned
   release `6788ca89…`（22,680,379 B）。脚本现在强制使用 build-tools 35.0.0 的
   aapt2/apksigner/zipalign 回读 APK 并生成 `build-info`（含 `verification`、`licenses`、
   证书/签名方案字段）；workflow 已同步这些字段与许可断言。本任务未在 CI 复跑；若脚本/
   产物名/元数据字段再变，workflow 的断言需要继续同步。
5. **未运行 instrumentation 测试、模拟器或真机**：CI 只编译 `assembleDebugAndroidTest`，
   `build-info.checks.instrumentation.executed=false`；VPN 授权、TUN 路由、网络切换等仍需
   真机 QA。
6. **Gradle/Maven 依赖没有 lockfile 或 dependency verification**：依赖版本由
   `build.gradle.kts` 声明并即时从 google()/mavenCentral() 解析，传递依赖可能变化；构建
   也未做可复现性验证（APK 字节不保证跨机器一致）。后续可加 Gradle dependency locking /
   verification metadata。
7. **未生成 SBOM / 构建证明（attestation）**：只有 artifact、SHA256SUMS 与 build-info；
   没有 `actions/attest-build-provenance`、SLSA 或独立签名。
8. **`ubuntu-24.04` 托管镜像会漂移**：runner 自带的 SDK/命令行工具版本可能变化；workflow
   显式安装 SDK 35/build-tools 35.0.0/NDK，但镜像本身未固定 digest。
9. **`versions.lock` 部分字段仅说明性**（见 1.1）；`scripts/build-stream-apk.sh` 与 lock
   的常量是人工同步，靠 build job 的 pin 校验兜底。
10. **未验证 Release 说明/资产的渲染**：`gh release create`、`--latest=false` 与资产上传
    仅按 `gh` CLI 语义编写，未实际执行。
11. **environment / 分支 / tag 保护未配置也未验证**：`stream-release` 的 required
    reviewers、deployment branches/tags、默认分支保护与 `stream-v*` tag 规则需管理员在
    GitHub 仓库设置中完成；本任务没有仓库管理权限、也未修改仓库设置。未配置时
    `environment: stream-release` 不会自动产生审批门禁。
12. **未强制 tag/commit 签名**：工作流只校验 tag commit 是默认分支祖先与 versionCode
    单调，不校验 GPG/SSH 签名；审计 P1-2 建议的 tag 规则/签名校验需在仓库设置或后续
    workflow 迭代中补充。

## 9. 本地复现与排障

本地等价构建（WSL/Linux，仓库根目录）：

```bash
# 默认：debug + 单元测试 + lint（使用 vendored AAR，不需要 Go/上游）
bash scripts/build-stream-apk.sh

# CI build job 等价：debug + unsigned release + 测试/lint（无签名 env）
bash scripts/build-stream-apk.sh --all --build-number 100002

# CI core job 等价：先从固定上游重建 AAR；需要 Go 与上游 checkout（或用 YAMABIKO_UPSTREAM）
YAMABIKO_UPSTREAM=/path/to/yamabiko-checkout \
  bash scripts/build-stream-apk.sh --rebuild-core --skip-tests --debug --build-number 100002

# 本地签名（可选；CI 不走这条路径）
TSUBASA_STREAM_KEYSTORE_BASE64="$(base64 -w0 ~/.tsubasa-signing/tsubasa-release.jks)" \
TSUBASA_STREAM_KEYSTORE_PASSWORD=... TSUBASA_STREAM_KEY_ALIAS=tsubasa TSUBASA_STREAM_KEY_PASSWORD=... \
  bash scripts/build-stream-apk.sh --release --build-number 100002
```

环境变量：`JAVA_HOME`、`ANDROID_HOME`（或 `ANDROID_SDK_ROOT`）、`ANDROID_NDK_HOME`；
`YAMABIKO_UPSTREAM`、`TSUBASA_STREAM_BUILD_DIR`、`KEEP_WORK=1`（保留临时工作目录）。
脚本产物在 `artifacts/stream-android/`。

| 现象 | 原因 / 处理 |
| --- | --- |
| `签名 secrets 不完整，已设置: …`（release job） | 四个 `ANDROID_KEYSTORE_BASE64` / `ANDROID_KEYSTORE_PASSWORD` / `ANDROID_KEY_ALIAS` / `ANDROID_KEY_PASSWORD` 必须全有或全无；检查是否误把其中一部分放到了 environment secrets |
| `ANDROID_KEY_ALIAS 与 versions.lock [signing] expected_alias 不一致`（release job） | secret 的 alias 必须是 `tsubasa` |
| `签名证书 SHA-256 (...) 与 versions.lock 中的 ... 不一致` | secrets 里的 keystore 不是 `docs/guide/signing.md` 的现有发布证书；换回正确 keystore，或经审核后更新 `expected_certificate_sha256` |
| `tag '…' does not match stream-v313.43-<versionCode>` | tag 名不对；使用 `stream-v313.43-<数字>` |
| `versionCode … outside [100000, 2100000000]` | 提升 versionCode |
| `tag … points to …, which is not an ancestor of the default branch …` | 先把发布提交合入默认分支（`main`/`develop`），再在默认分支历史中的 commit 上打 tag；不要从未合入分支推 `stream-v*` |
| `versionCode … must be greater than the existing stream-v* tag/release versionCode (max …)` | 提升 versionCode 并使用新 tag；不要复用旧版本号 |
| `GitHub Release for tag … already exists` | 不要覆盖；提升 versionCode 并推新 tag |
| `vendored yamabiko.aar sha256 … != versions.lock …` | AAR 被改动或 lock 未同步；恢复 AAR 或完成评审后更新 `core.vendored_aar_sha256` |
| `SHA256SUMS` 校验失败 | artifact 损坏/被替换；重新运行 |
| build job 的 pin 校验失败（gradle/agp/kotlin/compose/gomobile/SDK/ABI） | 源码与 `versions.lock` 不一致；按 1.2 升级流程同步 |
| core job 失败 | 看 `go mod verify` / `go test ./mobile` / gomobile 日志；确认上游 commit 与 Go 版本；重建哈希与 vendored 不同本身不算失败 |
| `release` job 一直等待 | 受保护 environment `stream-release` 配置了 required reviewers，需要审批人批准；没有签名 secrets 时批准后也只会警告并跳过 |
| `gh … failed`（prepare） | `gh api` 只读查询失败（token 权限/仓库可见性/API 限流）；确认默认分支名与 `contents: read` 权限 |
| 没有 `-release` artifact / 没有 Release | 检查签名 secrets 是否放在 `stream-release` environment、是否齐全；查看 release job 的 warning 或失败信息 |

## 10. 变更记录

- 2026-12-24：初版。固定 Tsubasa 310.34 / Yamabiko v310.34 `90e58af…` / Android 基线
  `1073ee9…`；vendored AAR 发布 + 独立 core 重建验证；四个签名 secrets、证书 pin
  `03:BF:57:14:…`（alias `tsubasa`）；`stream-v310.34-<code>` tag 触发签名发布，无 secrets
  时只出 debug/unsigned；无 schedule / PR 触发。
- 2026-12-24（审计修订）：签名 secrets 移出 `prepare`，只在受保护 environment
  `stream-release` 的 `release` job 中读取；tag 发布新增“commit 是默认分支祖先”、
  “versionCode 严格大于既有 `stream-v*` tag/release”、“同一 tag 无既有 Release”检查；
  文档新增 environment required reviewers、deployment branches/tags、默认分支与 tag 保护
  设置说明；明确 CI 尚未在 GitHub 实际运行、没有已签名的正式 release/Release（审计 P0-2）。
- 2026-12-24（hardening 同步）：build-info 新增 `toolchain.buildTools`、每个 artifact 的
  `certificateSha256`/`certificateDn`/`signatureSchemes`、`verification`、`licenses`；
  release job 同步更新这些字段与 `build-info.md` 的 release 行/Verification/Notes；build/
  release 断言 `licenses.assets` 全部路径（24 个，含 `MavenDependencies-LICENSE` 列出的
  102 个 Maven 模块、`Apache-2.0.txt`、CameraX/ZXing/libyuv）；脚本固定 build-tools
  35.0.0 并回读 APK；本地基线更新为 38 tests / lint 0 error 12 warning、debug
  `5c282dd6…`、unsigned release `6788ca89…`。当时 CI 仍未在 GitHub 上运行。
- 2026-12-25：GitHub Actions build CI 首次实跑成功（run `51619491887`，prepare/core/build
  success；release job skipped），修复了 job env 中 `runner.temp` 和同 step 环境变量可见性
  两处 workflow 问题；本地已用 Tsubasa 发布证书签名 release APK。
- 2026-12-27：升级 Tsubasa **312.25**（Go 模块 `github.com/AFK-in-RL/tsubasa v1.312.25`）/
  Yamabiko **v312.25**（commit `f1d997df287856a0b1fd35ba2fb879c212d7e290`），Android 移植基线
  `1073ee9…` 不变；上游 `go.mod` 要求 Go **1.27.5**（原 1.27.3）。versionName 前缀改为
  `312.25`、产物 stem 改为 `tsubasa-stream-v312.25-<versionCode>-arm64`、发布 tag 改为
  `stream-v312.25-<versionCode>`。312 与 310 同一 wire generation（“works with any 310 at
  the other end”），客户端可先升、服务端后升。vendored AAR 已于同日在 WSL2 从 `f1d997df`
  重建并入库（SHA-256 `4381340e…`，6,099,340 B；`libgojni.so` `b5eec7e8…`）；本地门禁：
  单测 76/76、lint 0 error / 12 warning、服务端离线 321 passed、`check-apk.sh` 全 ok；
  debug APK `f2f500df…`。未推 CI、未签名发布、未真机回归。
- 2026-12-27：升级 Tsubasa **313.05**（官方 08:04 UTC 重建归档；Go 模块 `v1.313.6-0.20261227080004-14fe23b6c97e`）/
  Yamabiko **v313.05**（commit `ae31ce7755e535a6d773ce695a1a6fff30d68308`），Android 移植基线 `1073ee9…` 不变；
  versionName 前缀 `313.05`、产物 stem `tsubasa-stream-v313.05-<versionCode>-arm64`、发布 tag `stream-v313.05-<versionCode>`。
  适配 `PacketFlow.ChangeSettings`（空实现 + 单测）；部署脚本服务端升级到 `313.05` 并固定加 `-firewall=false`，
  支持跨版本 `upgrade`（离线测试 334 passed）。vendored AAR 重建入库（SHA-256 `f1652bb2…`，7,097,502 B；
  `libgojni.so` `3b17ad4a…`）；本地门禁：单测 **78/78**、lint **0 error / 12 warning**、`check-apk.sh` debug **79/79**；
  debug APK `3224fa70b3f7d14b4519c9acf54fb993f91bd0cab0b86a249d64fd9fb8e82a6b`，unsigned release APK
  `b70680cb914218c2ff660b37bbc7e40e13874fe25cbc0fe628e5448dfce4d794`。未签名发布、未真机回归。详见
  `docs/reviews/upgrade-313.05-assessment.md`。
- 2026-12-28：公开 Release `stream-v313.05-100001` 发布（签名 APK SHA-256
  `deefb222e31e1f462f28744b871edc926930954ca1bb1432981ee5c6f7fe4427`，26,025,214 B）。同日代码升到
  **313.33**：DNS 入口改为“默认”公共无 DoT 解析器（UltraDNS/Vercara `156.154.70.1` +
  `156.154.71.1`，查询经隧道）与“自建”（手机直连用户自己的公网解析器），旧 `tunnel`/`config`
  解码为 PUBLIC；服务端转发器改为可选（`install` 默认不装、`upgrade` 保留、`--no-dns-forwarder`
  只移除带标记文件）。
- 2026-12-29：升级 Tsubasa / Yamabiko **313.43**（Yamabiko commit `00dd9aa243f1be993000579da4210e8cdd2ab021`；
  Go 模块 `v1.313.43`）；versionName 前缀 `313.43`、产物 stem `tsubasa-stream-v313.43-<versionCode>-arm64`、
  发布 tag `stream-v313.43-<versionCode>`，`version_code_default=100002`。vendored AAR 重建入库
  （SHA-256 `c68bf31e…`，7,265,045 B；`libgojni.so` `d0a65852…`）。本地门禁：单测 81/81、lint
  0 error / 12 warning、`check-apk.sh` debug 79/79 与 signed release 78/78、QR roundtrip PASS、
  routing roundtrip PASS、服务端离线 476 passed / 0 failed。正式签名包
  `tsubasa-stream-v313.43-100002-arm64-release.apk`（SHA-256
  `d995d205228bb9df51984464a63fec5a8a5688ec49451d433b2b0453b597b83d`，26,501,276 B）已本地构建并验证，
  并随 Release `stream-v313.43-100002` 发布。适配 `Mobile.TunnelControl` 的 `*mobile.Answer{Status, Body}` 返回类型。
