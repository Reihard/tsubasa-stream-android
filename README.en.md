# Tsubasa Stream for Android

**English** · [简体中文](README.md)

<!-- Badge area placeholder. Do not publish placeholder badges: before release, point these at real CI runs, Releases, and LICENSE.
[![CI](https://img.shields.io/badge/CI-TODO-lightgrey)](https://github.com/Reihard/Tsubasa-Android/actions)
[![Release](https://img.shields.io/badge/release-TODO-lightgrey)](https://github.com/Reihard/Tsubasa-Android/releases)
[![License](https://img.shields.io/badge/license-PolyForm%20Noncommercial%201.0.0-blue)](LICENSE)
-->

**Tsubasa Stream for Android** connects an Android phone to a Tsubasa streams exit that you run yourself. It is a QR-first streams client built on the vendored Yamabiko core (`v310.34`), plus a repeatable deployment script for a self-hosted Debian server. The app imports a connection profile by QR code (or TOML file, clipboard, or manual editing), stores it encrypted with Android Keystore, and routes traffic from inside Android's `VpnService` to a `tsubasa-tun` server running in streams mode. It is **not** a WireGuard client and not a general-purpose proxy app.

> **Project status: Experimental / single-device field-tested.**
> The current code has been verified on a physical device only on **Android 10 (Sony H8296)**; **Android 11 and later is untested**, and so are Android 8.0–9 (`minSdk 26` is the build floor, not evidence of testing). Verified on the device: installing and connecting the signed release, reconnect stability, both CN-direct and global routing, and the full camera-scan flow. Recovery after Wi-Fi off → on was verified on a debug build. Not yet verified on the device: custom rules, DNS/IPv6 leaks, Wi-Fi ↔ cellular handover, metering changes, legacy profile migration, positive clipboard import, and more — see [Known limitations / not verified](#known-limitations--not-verified).
>
> The current server script passes **321 offline assertions**, but it has **not** been reinstalled on a real server since routing policy moved into the app on 2026-12-25. The last real install used the older script on 2026-12-24 and was removed afterwards. The project's acceptance verdict remains a **conditional NO-GO**: until the remaining unverified items pass, treat it as suitable for testing and self-evaluation, not as a production release. Do not treat this as a production-validated VPN.

## What this is / What it is not

The repository contains a **streams client** and a matching **server deployment script**:

| Path | What it is |
| --- | --- |
| `stream-android/` | Android client source (Kotlin + Jetpack Compose, `VpnService`) with the vendored Yamabiko `v310.34` core AAR embedded (`arm64-v8a` only) |
| `server/deploy-tsubasa-stream.sh` | Standalone deployment script for Debian 12/13: pins `tsubasa-tun 310.34` and sets up systemd, the TUN device, nftables NAT, per-device credentials, and QR codes |
| `scripts/build-stream-apk.sh` | APK build, tests, lint, and artifact inspection (WSL/Linux) |
| `versions.lock` | Single source of truth for versions, commits, toolchain, and core AAR hashes |

At a high level, the app runs the Yamabiko core inside Android's `VpnService` and talks to the Tsubasa streams server over UDP. The server is a separate `tsubasa-tun -mode server -streams` process with its own TUN device, systemd service, nftables table, and sysctl file.

```text
┌─────────────────────────── Android (arm64-v8a) ───────────────────────────┐
│  Tsubasa Stream app                                                       │
│    Profile inputs: QR scan / TOML file / clipboard code / manual edit     │
│    VpnService ── Yamabiko core (vendored AAR, v310.34)                    │
└─────────────────────────────────┬─────────────────────────────────────────┘
                                  │ UDP · Tsubasa streams (FEC + obfs)
                                  ▼
                    tsubasa-tun -mode server -streams
                     own systemd service · TUN + nftables NAT
                                  │
                                  ▼
                               Internet
```

### Relationship to yamabiko-android

The Android wrapper is a port of [aiyou1124/yamabiko-android](https://github.com/aiyou1124/yamabiko-android) at commit `1073ee99` (an unofficial `VpnService` wrapper around the same core); the `VpnService`/packet-pump structure comes from there and has been changed substantially since. Credit for the starting point belongs to aiyou1124.

Yamabiko and Tsubasa themselves are AFK-in-RL projects and are used here as pinned upstream artifacts. This repository adds its own package name, VPN lifecycle changes, routing policy, QR and clipboard import, and the server deployment script. Other Android wrappers exist in the ecosystem; this README does not attempt to catalog them.

**Architecture note.** The app runs Yamabiko's own `mobile` package directly inside `VpnService` (gomobile binding, upstream Go code unchanged): TUN packets go to the core through `PacketFlow`, and the core itself handles FEC, obfs, streams and split routing. There is no tun2socks, gVisor or other user-space protocol stack in between, so the config format and routing semantics (`[route]` / `[names]`) on Android are identical to desktop Yamabiko.

**This is:**

- An Android client that does **Tsubasa streams** and nothing else, together with the Linux server deployment script that goes with it.
- An app that **owns the routing policy** (global / CN-direct / custom rules). The server generates connection settings only and writes no routing preferences.

**This is not:**

- **A WireGuard client.** The server is Tsubasa streams only; this is not a WireGuard installer and does not use tsubasa-tun -gateway. `wg-android/` is a historical archive from an earlier "WireGuard over Tsubasa" approach (a copy of the official WireGuard Android client source), and `wg-src/`, `poc/`, and similar directories are abandoned explorations. None of them are part of the current build, tests, or release.
- Not a general-purpose proxy or subscription client: no WireGuard, HY2, VLESS, sing-box, or other protocols, and no deployment for them.
- Not Tsubasa or Yamabiko upstream itself: the core and `tsubasa-tun` are pinned upstream artifacts; this project contributes the Android wrapper, the routing policy, and the deployment script.
- Not a hosted VPN service: there are no accounts or subscriptions, and you need your own server and network.

### Configuration inputs

| Entry point (UI label) | How it works | Notes |
| --- | --- | --- |
| **Scan to connect** (`扫码连接`) / **Scan a new code** (`扫码更换配置`) | Scan a QR code with the camera | The main path. The code comes from the server's `show-qr` or from the `<name>.png` written at install time |
| **Import profile** (`导入配置文件`) / **Import another profile** (`导入其他配置`) | Pick a Yamabiko TOML with the system file picker | Handy when you copy a TOML file onto the phone first |
| **Paste code** (`粘贴配置码`) | Paste text of the form `tsubasa-stream://enroll/v1/...` | Fallback entry point. The prefix is not read; the decoder validates the payload. The system clipboard is not cleared |
| **Fill in manually from the example** (`按示例手动填写`) | Edit a template in the TOML editor | Advanced / fallback entry point. The editor shows the raw profile, including the password (see [Security & privacy](#security--privacy)) |

Every entry point leads to a **preview** first (the password is not shown); the profile is saved only after you confirm it. Nothing is saved or connected automatically.

The wire format for QR codes and enrollment codes is frozen:

```text
tsubasa-stream://enroll/v1/<base64url(zlib(TOML))>
```

The payload is a UTF-8 TOML connection profile; zlib is a standard RFC 1950 stream, and base64url carries no `=` padding. The decoded size limit is 256 KiB. A QR code carries only connection and transport fields, for example:

```toml
password = "<64-hex-from-your-server>"
exits = ["main=203.0.113.10:23456"]
active = "main"
transport = "udp"
# tun-addr, dns, [fec], [obfs], [streams], and similar fields are generated by the server script.
```

> The `203.0.113.10` above is an RFC 5737 documentation address and the port is a placeholder. Use the `<name>.toml` that `show-qr` / the script actually generated.

## Screenshots

<!-- TODO: screenshot -->

No public screenshots yet. **Do not** use a screenshot that shows a real server address, a QR code, a password, or the raw profile.

## Features

### Routing (app side)

| Mode | Behavior | Generated `[route]` |
| --- | --- | --- |
| **Global** | All IPv4 traffic goes through the server | `domestic = "none"`, `split = "client"`, `ipv6 = "block"` |
| **CN direct** (the default) | Built-in China IPv4 ranges go direct; everything else goes through the server | `domestic = "cn"`, `split = "client"`, `ipv6 = "block"` |
| **Custom rules** | Your own rules (`suffix` / `domain` / `keyword` / `list`) and extra direct IPv4 CIDRs, optionally with the CN-direct ranges enabled | `split = "client"` and `ipv6 = "block"` are fixed; the rest comes from your rules |

- The server-generated profile contains only connection and transport fields. On connect, the app merges the current routing policy into the profile to produce the final TOML, which is used only in-process.
- **The routing mode cannot be changed while connected**; disconnect first. The mode selector and rule editor are disabled while connecting or disconnecting.
- **Legacy profile migration:** if an older server-generated profile carries `[route]` / `[names]`, the app keeps them verbatim as "custom rules" instead of silently dropping them.
- `domestic = "cn"` uses a built-in China **IPv4 CIDR table**, not a geosite domain database. Per-app routing via `[apps]` and `socks-listen` are **not supported** in the current VpnService adapter mode. `list` rules accept only `https://` text rule sets; local sidecar files and `.dat` / `.mrs` / `.srs` formats are not supported.

### Client

- **QR onboarding:** CameraX preview with local ZXing decoding, no Play Services dependency. Camera permission is requested only when you open the scanner; after a denial the app offers retry, open settings, or switch to file import.
- **Clipboard import:** **Paste code** on the home screen reads the first item on the system clipboard and feeds it into the same decode and preview flow as scanning. The value is not logged or echoed, and a clipboard-sourced preview reminds you to clear the clipboard after saving.
- **Network handover recovery:** the app tracks the default underlying network and passes it to the system via `VpnService.setUnderlyingNetworks`. When the network actually changes or the metering state changes, it debounces, restarts the core, and rebuilds the TUN device. The Wi-Fi off → on round trip has been verified on a device; Wi-Fi ↔ cellular has not.
- **Encrypted storage:** the connection profile (including the password) is encrypted with an AES-256-GCM key held in Android Keystore, and the ciphertext is written to `noBackupFilesDir`. The key never leaves the Keystore. The routing policy is stored separately in `SharedPreferences` without any password or server address.
- **Foreground service:** the VPN runs as a foreground service; its notification offers a Disconnect action and has private visibility. The raw profile is not carried in the app UI, notifications, Intents, or saved state.
- **Local logging:** the app-layer source has no `Log` / `println` calls, and the release APK was checked for core debug log markers and signing-related environment variable names (see [Security & privacy](#security--privacy)).

### Server

- Installs only the pinned `tsubasa-tun 310.34` and verifies the archive and binary SHA-256 before installation. `--tsubasa-bin` and `--tsubasa-url` are alternate sources for the same pinned bytes.
- Manages its own systemd service, firewall loader unit, nftables table `inet tsubasa_stream`, sysctl file, binary directory, and state directory. It does not touch existing tunnels or WireGuard / sing-box services.
- **Per-device credentials:** each device gets its own 256-bit random password (64 hex characters) and tunnel address, up to 64 devices. `new-device` takes effect through a peers reload without interrupting existing devices.
- `install` is repeatable and idempotent (it does not rotate passwords or restart healthy services). `upgrade` preserves the host, port, devices, passwords, and output directory, and rolls back its changes on failure (apt packages excepted).
- `uninstall` removes only the script's own resources. Client files already exported as `<name>.toml` / `<name>.png` are **not removed** and must be destroyed by you.
- `status` / `doctor` perform read-only status checks and self-checks (units, binary hash, permissions, license text, TUN device, nftables table, and so on).

## Quick start

### Prerequisites

- **Server:** a publicly reachable Debian 12/13 host with root / `sudo`, systemd, nftables, and a kernel with `/dev/net/tun` (enable TUN/TAP in your VPS control panel if needed). The chosen UDP port must be reachable from the internet. Installation runs `apt-get` as needed for `nftables`, `iproute2`, `qrencode`, `python3`, `curl`, and similar packages.
- **Android phone:** `arm64-v8a`, Android 8.0 (API 26) or later; **in practice validated on Android 10 only**. A camera is needed only for QR scanning; file import and manual entry work without one.
- No WireGuard or other VPN client needs to be installed.

### 1. Server

Run these from the repository root on the server. `203.0.113.10` below is an RFC 5737 documentation address used only as an example; replace it with your public hostname or IP:

```bash
# 0) Dry run: print the plan without downloading anything, writing files, or changing services
sudo bash server/deploy-tsubasa-stream.sh install --dry-run --server-host 203.0.113.10

# 1) Install for real: creates the first device phone-01 by default and writes <name>.toml and <name>.png
sudo bash server/deploy-tsubasa-stream.sh install --server-host 203.0.113.10

# 2) Read-only self-checks
sudo bash server/deploy-tsubasa-stream.sh status
sudo bash server/deploy-tsubasa-stream.sh doctor

# 3) Show the QR code in the terminal (this output is as sensitive as the password; do not redirect it to logs or chat)
sudo bash server/deploy-tsubasa-stream.sh show-qr phone-01

# 4) Add a second device with its own password and tunnel address
sudo bash server/deploy-tsubasa-stream.sh new-device tablet
sudo bash server/deploy-tsubasa-stream.sh show-qr tablet
```

Notes:

- Subcommands that need root: `install`, `upgrade`, `uninstall`, `new-device`, `show-qr`, `doctor` (just use `sudo`); `status` is a read-only query. `--dry-run` works for every subcommand, `--help` prints full usage, and `--version` prints the script and `tsubasa-tun` versions.
- Common `install` options: `--server-host HOST` (the public IPv4 or hostname clients connect to; if omitted, the default route's global IPv4 is detected automatically — set it explicitly on multi-homed or NAT hosts), `--port PORT` (UDP listen port; default in the script), `--out-dir DIR` (where the TOML/PNG files go), `--device NAME` (name of the first device, default `phone-01`), `--tsubasa-bin PATH` / `--tsubasa-url URL` (alternate sources for the same pinned binary), and `--dry-run`.
- To upgrade or uninstall: `sudo bash server/deploy-tsubasa-stream.sh upgrade --dry-run` then `upgrade` without `--dry-run`; the same applies to `uninstall --dry-run` / `uninstall`.
- The output directory is mode 0700 and `<name>.toml` / `<name>.png` are 0600. **Those files, the QR codes, and the terminal output of `show-qr` are all equivalent to the password.**

### 2. Client

1. Download the signed `tsubasa-stream-v310.34-*-arm64-release.apk` from GitHub Releases. If the Releases page does not offer an installable build yet, build one as described under [Build](#build). Debug APKs are for testing only, carry a `.debug` package suffix, and can be installed alongside the release.
2. Install the APK (allow installation from unknown sources in your browser or file manager).
3. Open the app, tap **Scan to connect** (`扫码连接`), allow camera permission when prompted, and scan the QR code shown by `show-qr` or the `<name>.png` exported by the server.
4. Check the server details on the preview screen (the password is not shown) and tap **Save profile** (`保存配置`). Nothing connects at this stage.
5. On the home screen choose a routing mode (the default is **CN direct**), tap **Connect VPN** (`连接 VPN`), and allow Android's system VPN consent dialog.
6. After that, just open the app and connect; no further scan is needed. Disconnect before switching routing mode.

If scanning is unavailable, use **Import profile** (`导入配置文件`), **Paste code** (`粘贴配置码`), or **Fill in manually from the example** (`按示例手动填写`) on the home screen. The flow is the same: import → preview → save → connect.

## Build

Building the client is supported on **WSL / Linux (bash) only**, not in a native Windows shell.

Requirements: **JDK 17**, Android SDK Platform 35, and Build-Tools 35.0.0 (`aapt2`, `apksigner`, `zipalign`), with `JAVA_HOME` and `ANDROID_HOME` (or `ANDROID_SDK_ROOT`) set. The exact versions are pinned in [`versions.lock`](versions.lock).

```bash
# Run from the repository root
bash scripts/build-stream-apk.sh                 # debug APK + unit tests + lint
bash scripts/build-stream-apk.sh --all           # debug + release (release is unsigned without signing material)
bash scripts/build-stream-apk.sh --release --build-number 100001
```

Artifacts are written to `artifacts/stream-android/`: the APK(s), `SHA256SUMS`, `build-info.json`, and `build-info.md`. The build script copies the source into a private work directory before compiling and does not modify source files in the repository.

### Core AAR (pinned version)

- The default is the vendored `stream-android/app/libs/yamabiko.aar`, built from Yamabiko **`v310.34`** (commit `90e58af184911a80f76281f2c586c2ca544f3592`). Its hash and provenance are recorded in the `[core]` section of `versions.lock`. A normal build needs neither Go nor upstream source.
- To rebuild it, pass `--rebuild-core`. That needs Go (the version is set by the upstream `go.mod`; currently 1.27.x), NDK `28.2.13676358`, and the upstream source at the pinned commit (`YAMABIKO_UPSTREAM` may point at an existing checkout; otherwise the commit is shallow-cloned into the build cache). `build-info.json` records `core.source` as `vendored` or `rebuilt`.
- A rebuilt AAR is not guaranteed to be byte-identical to the vendored one: Go dependencies such as `x/crypto` can resolve to newer versions than the upstream `go.sum` records. The CI `core` job therefore checks only that the pinned upstream commit can be rebuilt, and release APKs use the vendored AAR.

### Release signing (optional)

Without signing environment variables, the release artifact is `...-release-unsigned.apk`. Signing material **never enters the repository** (`.gitignore` ignores `*.jks` / `*.keystore` / `*.p12` / `*.pem`, and so on). Signing is supplied at build time through environment variables (variable names only; never commit real paths):

```text
TSUBASA_STREAM_KEYSTORE
TSUBASA_STREAM_KEYSTORE_PASSWORD
TSUBASA_STREAM_KEY_ALIAS
TSUBASA_STREAM_KEY_PASSWORD          # optional; defaults to KEYSTORE_PASSWORD
TSUBASA_STREAM_KEYSTORE_BASE64       # optional; replaces the KEYSTORE path
```

If only some of the signing variables are set, the script fails outright instead of silently downgrading. Note that the build script embeds a **SHA-256 assertion for the project's release certificate**: a release signed with your own certificate fails verification. For self-testing, use a debug build, or leave the signing variables unset for an unsigned release.

Package names: release is `dev.reihard.tsubasa.stream`, debug is `dev.reihard.tsubasa.stream.debug` (they can coexist). `versionName` is `310.34-<buildNumber>` (default 100000); `minSdk 26`, `targetSdk 35`, `arm64-v8a` only.

The CI workflow is [`.github/workflows/stream-android.yml`](.github/workflows/stream-android.yml). It builds and validates, and conditionally signs and publishes on `stream-v*` tags. The signing release job has not been verified end to end; see [Known limitations / not verified](#known-limitations--not-verified).

## Security & privacy

- **Encrypted profile storage:** the connection profile (Yamabiko TOML) contains the password and is encrypted with an AES-256-GCM key in Android Keystore (alias `yamabiko-profile-v1`, generated by the Keystore and never leaving it). The ciphertext is stored at `noBackupFilesDir/profile.v1`. `allowBackup=false` and full backup and device transfer are disabled, so cloud backup does not carry the file.
- **Routing policy stored separately:** the routing mode, rules, and extra direct CIDRs live in the `SharedPreferences` `route-policy` file, with no password or server address. It is excluded from backup as well.
- **QR codes, enrollment codes, and TOML are password-equivalent:** do not redirect `show-qr` output to logs, and do not screenshot, paste into chat, or commit them. Do not run the installer with `bash -x`, which prints command arguments (including passwords). Normal installer logs omit passwords; exported TOML/PNG files are 0600 and their directory is 0700.
- **Uninstalling keeps exported profiles:** `uninstall` intentionally leaves `<name>.toml` / `<name>.png` in the output directory. Destroy them yourself.
- **Camera recognition happens on-device:** camera permission is requested only when you enter the scanner. `ImageAnalysis` reads only the in-memory Y luminance plane and hands it to local ZXing; no photo is saved, no frame is uploaded, and nothing is logged. Exception details from failed frames are not logged either. Camera scanning does not depend on Google Play Services.
- **Clipboard:** the clipboard is read only when you tap **Paste code**, and only the first item. The content is not logged and does not enter saved state, Intents, or error messages. The system clipboard is never modified or cleared (the preview suggests clearing it manually after saving).
- **The editor shows plaintext:** the TOML editor is a raw text editor. When you open it, you see the password in your own profile, and the text is readable by the accessibility tree (`KeyboardType.Password` only changes the soft keyboard type; it does not mask). The editor enables `FLAG_SECURE` and disables autofill. Do not open it in an untrusted environment, and do not grant accessibility access to untrusted apps. The home screen summary does not show the password.
- **No telemetry, analytics, or advertising SDKs:** a scan of the Java/Kotlin sources in `stream-android/app/src/main` found no calls or dependencies for `OkHttp`, `HttpURLConnection`, `Retrofit`, `URL.openConnection`, `WebView`, or common analytics / crash-reporting SDKs. See `stream-android/app/build.gradle.kts` for the dependency list. The app-layer `java.net.URI` use only validates that `list` rules are `https://` URLs; it makes no request.
- **All network behavior comes from the Yamabiko core:** the tunnel itself and, when custom rules configure `list`, on-demand downloads of `https://` text rule sets by the core. The core is shipped as a vendored binary AAR; scanning app-layer source is not a complete audit of the upstream Go core, and this repository does not re-publish or modify upstream network behavior.
- **Logging:** app-layer source (`app/src/main`) has no `Log` / `println` calls. Inspection of the release artifact found no core debug log markers (such as `verbose = true`), `TsubasaVpn` / `Mobile.logs`, or signing-related environment variable names. These are static findings for the current artifact, not a full security audit of the upstream binary and not a protection guarantee for a compromised runtime (a rooted device, a malicious accessibility app).
- **Security properties not yet verified:** DNS / IPv6 leaks and behavior during Wi-Fi ↔ cellular handover have not been verified on a device; see the next section.

## Known limitations / not verified

This list states the current status plainly. Evaluate it yourself before publishing or using the project.

| Item | Status |
| --- | --- |
| Android versions and devices | Device testing has been on **Sony H8296 / Android 10** only (signed release and debug). Android 11+ is untested; Android 8.0–9 meets `minSdk 26` but is **untested**; other OEM ROMs are untested |
| Idle CPU / battery | **Not measured.** Upstream has confirmed that the v310.34 core burns noticeable CPU when idle because of frequent timer wake-ups ([upstream issue #3](https://github.com/AFK-in-RL/yamabiko/issues/3), about 16 % of one core measured on Android); the fix is in upstream's development tree and is not in 310.34. This project pins 310.34 and is therefore affected too; re-verify after bumping the core. |
| Wi-Fi ↔ cellular handover | **Untested**; the test device has no SIM. Only the Wi-Fi off → on round trip was verified (connection survives, no reconnect loop) |
| DNS / IPv6 leaks | **Untested**. All three modes emit `ipv6 = "block"`, but that is not evidence that no leak exists |
| Custom-rule mode | **Not tested on a device**; rendering, merging, validation, and error messages are covered only by JVM unit tests and a standalone round-trip harness |
| Metering changes | **Untested** (the code reconnects when the default network's meteredness changes) |
| Legacy profile migration (`[route]` / `[names]`) | **Not tested on a device**; covered only by unit tests and a standalone harness |
| UI locked while connected | Implemented at both the ViewModel and UI layers, with unit tests and static checks; runtime behavior is **untested** |
| Clipboard import | Code and unit tests are done; on-device negative paths (empty / invalid content) PASS, but the **positive end-to-end path is NOT RUN** |
| Instrumentation tests | Compiled, **not executed** |
| Real-world QR scanning robustness | One successful sample only; distance, angle, low light, and multiple codes are not covered |
| Server deployment of the current version | The current script (after the 2026-12-25 routing move) passes **321 offline assertions** but has not been reinstalled on a real server. The last real install used the **older** script on 2026-12-24; it was uninstalled and cleaned up after verification |
| `new-device` / `upgrade` / rollback paths | Offline tests only; not verified item by item on a real deployment |
| `show-qr` combined with a real phone | Script-generated QR codes pass an offline round trip; `show-qr` terminal output combined with a phone scan has not been verified end to end on a real deployment |
| Signed release pipeline | GitHub Actions `prepare` / `core` / `build` have succeeded, but the signing `release` job and a public Release have **not** been verified end to end; the repository documentation records no published Release yet |
| `arm64-v8a` only | No 32-bit ARM or x86_64 devices |
| Per-app routing and `socks-listen` | `[apps]` and `socks-listen` are **not supported** in the current VpnService adapter mode |
| CN-direct granularity and performance | `domestic = "cn"` is a built-in China IPv4 CIDR table, not a geosite domain database. On Android 10 many direct CIDRs go through the core's userspace direct path, and throughput needs to be measured again on a device |
| `list` rules | `https://` text rule sets only; local sidecar files and `.dat` / `.mrs` / `.srs` formats are not supported |
| QUIC masquerading | Upstream `-look quic` is not integrated into the server script or the Android client (the current build uses `-streams`, `-fec`, `-obfs`) |
| Profile editor | The raw TOML editor shows the password in plaintext and exposes it to the accessibility tree (see [Security & privacy](#security--privacy)) |
| Self-signed releases | The build script pins the project's release certificate fingerprint, so a self-signed release fails verification; use debug or unsigned builds for self-testing |

## Acknowledgements & license

### Acknowledgements

- **[Yamabiko](https://github.com/AFK-in-RL/yamabiko)** (AFK-in-RL) — the Yamabiko core embedded in this project, pinned to tag `v310.34`, commit `90e58af184911a80f76281f2c586c2ca544f3592`. License: **PolyForm Noncommercial License 1.0.0**.
- **[Tsubasa](https://github.com/AFK-in-RL/tsubasa)** (AFK-in-RL) — upstream of the `tsubasa-tun` server and the wire protocol, pinned to `v310.34`. License: **PolyForm Noncommercial License 1.0.0**.
- **[yamabiko-android](https://github.com/aiyou1124/yamabiko-android)** — the Android port baseline for `stream-android/` (commit `1073ee991c71ded6b790dd7a3aab9251f253a1c9`). This repository builds on that structure with changes to the package name, VPN lifecycle, routing policy, QR and clipboard import, and more. License: **PolyForm Noncommercial License 1.0.0**.
- Other Android dependencies (AndroidX, Jetpack Compose, CameraX, ZXing core, Kotlin Coroutines, etc.) are distributed with their licenses inside the APK under `assets/LICENSE`, `assets/NOTICE`, `assets/third_party/`, and `assets/dependencies/`.

The upstream Required Notice is:

```text
Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)
```

When distributing, keep the upstream and third-party `LICENSE`, `NOTICE`, and license files.

### License

**The entire repository is licensed under the [PolyForm Noncommercial License 1.0.0](LICENSE), consistent with the upstream Yamabiko and Tsubasa projects.** See [NOTICE](NOTICE) for the required notice.

#### What this license means

You may use, modify, and redistribute this software for noncommercial purposes, provided you pass along the license terms and the required NOTICE with any copies. Commercial use requires a separate license from the licensor — for the upstream Yamabiko and Tsubasa components, contact the upstream author (AFK-in-RL) for authorization. PolyForm Noncommercial is a source-available license, not an OSI-approved open-source license. This paragraph is a plain-language summary, not legal advice; the [license text](LICENSE) governs.

## Docs

The public README links only design and guide documents that are suitable for public release as they stand:

| Document | What it covers |
| --- | --- |
| [Routing policy ownership](docs/design/stream-routing-app-policy.md) | The server generates connection settings only; routing policy belongs to the app. Conventions for the three modes, legacy profile migration, and limits |
