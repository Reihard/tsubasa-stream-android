# tests/stream-release — 流模式 MVP 独立验收脚本（QA 只读工具）

这些脚本只做**读取与临时沙箱**，不是构建脚本，也不修改产品代码。它们配合
[`docs/guide/stream-release.md`](../../docs/guide/stream-release.md)
（2026-12-24 发布验收）与
[`docs/guide/stream-release.md`](../../docs/guide/stream-release.md)
（2026-12-25 分流重构验收，commit 585c951）使用。全部在 WSL Ubuntu（root）验证过；
除 `check-apk.sh` 外都需要 root 以复用 `deploy-tsubasa-stream.sh` 的 root 目录安全检查。

| 脚本 | 作用 | 需要的工具 |
| --- | --- | --- |
| `roundtrip.sh` | 服务端脚本生成 TOML + 真实 `qrencode` PNG → `zbarimg` 解码 → Python 独立 oracle → **真实 `stream-android` `EnrollPayload.decode`**（Kotlin 2.2.21 从 Gradle 缓存编译）→ 字节级比对；另测 padded 形式与篡改拒绝 | bash、python3、qrencode、zbarimg、java 17、unzip、Gradle 缓存中的 Kotlin 编译器 |
| `DecodeHarness.kt` | 上面脚本编译的 JVM harness，调用真实解码器；只打印计数与固定文案，不打印 URI/TOML/密码 | 由 `roundtrip.sh` 使用 |
| `routing-roundtrip.sh` | 分流重构验收：服务端连接配置 TOML → 真实 QR PNG → `zbarimg` → 真实 `EnrollPayload.decode` → 真实 `RoutePolicy.kt`/`RouteToml`/`RoutePrefsCodec`（JVM 编译）：默认 CN 直连、全局/CN 预设、用户规则叠加、旧 `[route]`/`[names]` 拒绝、codec、注入/大小/非法规则拒绝；输出再用 Python `tomllib` 独立校验 | bash、python3、qrencode、zbarimg、java 17、unzip、Gradle 缓存中的 Kotlin 编译器与 org.json jar、Android SDK `android.jar`（仅编译 RouteStore.kt 的 Context 引用） |
| `RoutingHarness.kt` | 上面脚本编译的 JVM harness；调用真实路由代码与 `EnrollPayload.decode`，把合并后的 TOML 写到沙箱供 tomllib 校验；不打印 URI/TOML/密码 | 由 `routing-roundtrip.sh` 使用 |
| `check-apk.sh` | 用 build-tools 35.0.0 的 `aapt2`/`apksigner`/`zipalign` 独立反查 APK：包名、版本、SDK、ABI、权限、debuggable/allowBackup/fullBackupContent、导出组件、对齐、签名与证书、原生库哈希、许可 assets、Maven 许可清单、dex 中 ZXing/CameraX 存在且无 Play Services/ML Kit/Firebase | bash、java 17、unzip、strings、sha256sum |

## 运行

```bash
# 在仓库根目录，WSL Ubuntu root
sudo bash tests/stream-release/roundtrip.sh
sudo bash tests/stream-release/routing-roundtrip.sh
sudo bash tests/stream-release/check-apk.sh artifacts/stream-android/tsubasa-stream-v313.43-100002-arm64-debug.apk debug
sudo bash tests/stream-release/check-apk.sh artifacts/stream-android/tsubasa-stream-v313.43-100002-arm64-release.apk release
```

可选环境变量：`JAVA_HOME`（默认自动探测 `$HOME/tsubasa-tools/jdk17`）、
`BUILD_TOOLS`（默认 `$HOME/tsubasa-tools/android/build-tools/35.0.0`）、
`GRADLE_CACHE`（Kotlin 编译器所在的 Gradle module cache）、`ANDROID_JAR`（默认
`$HOME/tsubasa-tools/android/platforms/android-35/android.jar`，仅 `routing-roundtrip.sh`
编译 `RouteStore.kt` 时需要；运行时只用 org.json jar）。

## 说明与边界

- `roundtrip.sh` 每次运行用 `/dev/urandom` 生成一个一次性设备密码，只在
  `mktemp -d` 沙箱中写入 0600 的 TOML/PNG（目录 0700），退出时 `trap` 删除；
  不触碰 `/opt/tsubasa`、`/etc/tsubasa-stream`、systemd、nftables 或 sysctl。
- `roundtrip.sh` 从 `ProfileEditor.kt` **原样抽取** `MAX_SIZE` 与 `checkProfile`
  （去掉 CRLF），与真实的 `EnrollPayload.kt` 一起编译；`ProfileEditor.kt` 的其余
  部分依赖 Android/Compose，不在 JVM harness 中编译。抽取失败会直接报错退出。
- `routing-roundtrip.sh` 同样抽取 `checkProfile`，并编译真实的 `EnrollPayload.kt`、
  `RoutePolicy.kt`、`DirectList.kt`（仅用其纯 JVM 的 `ruleLine()`；`install` 的文件操作由
  `DirectListTest` 覆盖）、`RouteStore.kt`（仅用其纯 JVM 的 `RoutePrefsCodec`）；`RouteStore`
  的 `load/save` 依赖 Android `Context`/SharedPreferences，JVM harness 不执行它们
  （codec 往返与 `ProfileEditor` 静态检查覆盖；Android 运行时持久化需真机/模拟器）。
  输出只含状态标记与计数；合并出的 TOML 仅写入 `mktemp -d` 沙箱，退出即删。
  tomllib oracle 断言当前策略契约：默认/CN 直连 `route` 含
  `rules = [<用户规则>, "list,cn-proxy.txt,proxy", "list,cn-direct.txt,direct"]` 且
  `names = {enabled = true}`；全局 `names = {enabled = false}`（`route` 无 `rules`）；
  旧 `[route]`/`[names]` 被拒绝，不再迁移或原样保留；旧持久化的 resolver 值 `tunnel` / `config`
  解码为默认（PUBLIC）。`scripts/check-cn-direct-list.py`
  独立校验内置名单文件的格式、条目数、哈希与来源/许可证头。
- `check-apk.sh` 对 **unsigned release** 把“未签名”作为状态报告而非 FAIL（脚本
  仍以 0 退出，`signed=no`）；发布门槛要求签名 release，见验收报告。对已签名
  release 会强制校验证书 SHA-256 必须等于 pin `03:BF:…:BD:02`。
- `check-apk.sh` 对 debug 包强制校验证书为 Android Debug（`4D:DF:…:AC:CE`）。
- 真机测试（安装、授权、扫码、连接、出口 IP、网络切换、logcat、卸载）不在这些
  脚本范围内，需要一台 `adb devices` 可见的 H8296；报告里标为 NOT RUN。
