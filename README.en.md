# Tsubasa Stream for Android

[简体中文](README.md) · **English**

An unofficial Android `VpnService` client for your own **Tsubasa streams** exit, built on upstream [Yamabiko](https://github.com/AFK-in-RL/yamabiko) `mobile` (pinned to **`v313.05`** on `main`) and [Tsubasa](https://github.com/AFK-in-RL/tsubasa) (`313.05`), plus a repeatable Debian 12/13 server installer.

> **Experimental, PolyForm Noncommercial 1.0.0.**
> - The latest published Release is still **[`v0.1.0`](https://github.com/Reihard/tsubasa-stream-android/releases/tag/v0.1.0)** (core `310.34`, single-device field-tested on Sony H8296 / Android 10). It is **not** overwritten or deleted.
> - **`main` is currently a `313.05` development preview**: local builds pass unit tests **78/78**, lint **0 errors**, server offline tests **334/334**, and APK checks **79/79**, but **Android real-device regression for 313.05 is NOT RUN yet**. Do not treat it as production-validated until device tests complete.
> - This project is not affiliated with upstream `AFK-in-RL`.

## What changed in this update: why pure streams instead of nested HY2 / WireGuard

Earlier experiments nested **WireGuard over Tsubasa** or **Hysteria2 (HY2) over a Tsubasa packet tunnel**, or ran **VLESS Reality** directly. We have now consolidated on **pure Tsubasa streams** where the server connects directly to the target site:

```text
Android app (VpnService TUN + app-owned routing)
    │  terminates TCP locally ── Tsubasa streams + FEC + obfs/look (over UDP)
    ▼
Your server (tsubasa-tun -mode server -streams)
    │  opens a fresh local TCP connection to the destination
    ▼
YouTube / Google / GitHub / ...
```

### Why we dropped nested HY2 / VLESS / WireGuard

- **Shortest path after the exit:** streams terminates TCP on the phone and carries streams over a loss-repairing (FEC) tunnel; the server opens a separate local TCP connection to YouTube. Packet loss on the internet leg no longer triggers end-to-end retransmissions across a ~150 ms RTT.
- **No extra proxy hop on the server:** running VLESS or HY2 on the server behind a tunnel only adds forwarding layers and an extra congestion-control loop without making the path shorter.

### Measured results on the same line (~150 ms RTT)

Interleaved 5-round tests on 2026-12-27 (30 MB Cloudflare downloads + YouTube front page):

| Path | Mean download | YouTube TTFB / total time |
| --- | --- | --- |
| **Pure streams (both ends 312.25)** | **14.21 MB/s** | **0.41–0.50 s / 0.62–0.71 s** |
| **HY2 inside Tsubasa packet tunnel** | 5.61 MB/s (~2.5× slower) | 0.51–0.55 s / 1.07–1.43 s |
| **VLESS Reality direct (TCP)** | 2.84 MB/s (~5× slower) | 0.90–3.10 s (erratic) / 2.53–5.85 s |
| **HY2 direct (UDP)** | 1.25 MB/s (~11× slower) | 0.62–1.04 s / 2.15–3.09 s |

With **both ends on 313.05** (GitHub 22.4 MB release asset used to avoid Cloudflare's 1-hour `429` speed-test rate limit): mean **10.72 MB/s**, YouTube 5/5 HTTP 200, TTFB **0.44–0.49 s**, total **0.65–0.71 s** (same-window HY2-in-tunnel 4.94 MB/s, VLESS Reality 2.32 MB/s).

Full rationale, benchmark caveats, and `look = "quic"` notes are in [`docs/design/why-streams-313.md`](docs/design/why-streams-313.md) (Chinese).

## What the app does / does not do

- **Is:** a QR-first streams client (also supports TOML file import, clipboard enrollment codes `tsubasa-stream://enroll/v1/...`, and manual editing), AES-256-GCM profile encryption in Android Keystore (`allowBackup=false`), and app-owned routing (**global / CN-direct / custom rules**, merged as `[route]`/`[names]` at connect time and locked while connected).
- **Package names:** release `dev.reihard.tsubasa.stream`, debug `dev.reihard.tsubasa.stream.debug` (coexist). `minSdk 26`, `targetSdk 35`, `arm64-v8a` only.
- **Is not:** a WireGuard client or a general-purpose proxy. It does not deploy or wrap WireGuard, HY2, VLESS, or sing-box, and does not support per-app routing `[apps]` or `socks-listen` (unsupported by upstream in system-adapter mode).
- **Transport:** `udp` (313.05 removed the standalone `tcp` channel; upstream's system-adapter mode only allows `udp`).

## Server installer (safe defaults for shared hosts)

`server/deploy-tsubasa-stream.sh` pins `tsubasa-tun 313.05` and verifies its SHA-256 before writing anything.

**Important 313.05 safety defaults:**
- **`-firewall=false` is forced.** Upstream 313.05 defaults `-firewall` to `true`, which creates an extra nft table, inserts rules into host firewall chains, and **hijacks currently unused host UDP ports** for port-switching. On a server running other UDP services that can cause interference. This script keeps NAT, forwarding, and firewall rules solely inside its own `table inet tsubasa_stream` and its own sysctl file.
- **`-multi` and per-device credentials.** Each device gets its own 256-bit password and its own `tun-addr` in `peers.toml` (up to 64 devices). Do **not** run two phones on the same device profile at once: streams TCP works, but non-streams UDP/DNS replies go to whichever session spoke most recently.
- **Cross-version `upgrade` supported.** `upgrade` preserves the port, device names, passwords, `tun-addr`s and client TOMLs while upgrading the binary in place.

```bash
# Always dry-run first. NEVER use `bash -x` (it prints passwords).
sudo bash server/deploy-tsubasa-stream.sh install --server-host 203.0.113.10 --dry-run
sudo bash server/deploy-tsubasa-stream.sh install --server-host 203.0.113.10
sudo bash server/deploy-tsubasa-stream.sh doctor
sudo bash server/deploy-tsubasa-stream.sh show-qr phone-01   # password-equivalent! Never screenshot or log

sudo bash server/deploy-tsubasa-stream.sh new-device tablet

# In-place upgrade from 310.34 / 312.25 to 313.05
sudo bash server/deploy-tsubasa-stream.sh upgrade --dry-run
sudo bash server/deploy-tsubasa-stream.sh upgrade

# Uninstall (exported TOML/PNG files are intentionally left for you to destroy)
sudo bash server/deploy-tsubasa-stream.sh uninstall
```

Details (Chinese): [`docs/guide/server-deploy.md`](docs/guide/server-deploy.md).

## Build and install

- **Published APK:** `v0.1.0` on the [Releases](https://github.com/Reihard/tsubasa-stream-android/releases/tag/v0.1.0) page (core `310.34`, certificate SHA-256 `03:BF:57:14:D7:19:8F:C5:DF:5B:11:26:2B:FF:E6:51:B3:31:2F:C8:74:07:F5:B4:C6:4A:A3:76:F6:FF:BD:02`, APK SHA-256 `230f080c733fabfe1e6d13b64466fa075a04fa67ae78eebe1c6affa6eedf4853`).
- **Build current `main` (`313.05`) yourself** in WSL / Linux with JDK 17, Android SDK Platform 35, Build-Tools 35.0.0:

```bash
bash scripts/build-stream-apk.sh                 # debug + unit tests + lint
bash scripts/build-stream-apk.sh --all           # debug + unsigned release
bash scripts/build-stream-apk.sh --all --rebuild-core   # rebuild Go core from pinned upstream (needs Go 1.27.5 + NDK 28.2.13676358)
```

Pinned sources in `versions.lock`: Yamabiko `v313.05` commit `ae31ce7755e535a6d773ce695a1a6fff30d68308`; Tsubasa Go module pseudo-version `v1.313.6-0.20261227080004-14fe23b6c97e` (matches upstream's 2026-12-27 08:04 UTC rebuilt archives, which include the `14fe23b` socket-read fix; do not change it to `v1.313.5`, which lacks that commit). Vendored AAR SHA-256: `f1652bb23e7ec5d3663e5942895e3264520c6f92b957debc40922b482051d142`.

Release builds enforce the project's release certificate fingerprint and fail verification if signed with another certificate; use debug or unsigned builds for self-testing.

## Optional domain-fronted look (`look = "quic"`) — no domain purchase or certificates needed

By default profiles use `[obfs] enabled = true` (pure random-looking bytes). On `313.05` you can instead try Chrome HTTP/3 masquerading (`look = "quic"`), where `look-name` is a borrowed site name (no DNS change, no SSL certificate needed on your server; unauthenticated probes are relayed to the real site so it presents its own certificate):

1. Edit the profile in the app, and at the **very top, before any `[table]` header**, add:
   ```toml
   look = "quic"
   look-name = "developer.mozilla.org"
   ```
2. Under `[obfs]`, set `enabled = false` (`look` and `obfs` are mutually exclusive in upstream).
3. **Never** use `www.google.com`, `www.youtube.com`, or `www.facebook.com` as `look-name` — upstream confirmed some networks drop all uplink traffic to the server IP:port for ~3 minutes upon seeing those names in a QUIC hello. Pick a site that supports HTTP/3 and opens directly from your network without a tunnel. `look` on Android is **NOT RUN** on a real device yet.

## Verification status (honest summary)

- **Verified locally (Linux/WSL):** rebuild from pinned commit OK; unit tests **78/78**; lint **0 errors / 12 warnings**; server script offline tests **334/334**; shellcheck clean; `check-apk.sh` **79/79** on debug APK. Linux desktop `mode="proxy"` interop with a `313.05` server (and mixed `313.05` client ↔ `312.25` server) verified.
- **Verified on a physical phone previously:** `v0.1.0` (`310.34`) on Sony H8296 / Android 10 (QR scan, connect, stability, CN-direct vs global, Wi-Fi off→on).
- **NOT RUN on Android for 313.05:**
  - Installing and connecting the `313.05` app build itself;
  - Idle CPU / battery (verifying that upstream issue #3's idle wake-up fix works on Android);
  - Wi-Fi ↔ cellular handover (the app currently restarts the core with backoff on default-network changes and mirrors meteredness via `setUnderlyingNetworks`; upstream's in-core roaming is not yet verified on Android);
  - `exitGrace=3s` behavior (since 312.25, `StartTunnel` can report success after 3 s even if the exit is unreachable);
  - DNS/IPv6 leak checks, custom rules on device, multi-device concurrency, and instrumentation execution.

## Security & privacy

- Profiles are encrypted in Android Keystore (`noBackupFilesDir/profile.v1`, `allowBackup=false`). Routing preferences are stored separately without passwords.
- QR codes, enrollment strings, TOML files, and `show-qr` terminal output are **password-equivalent**. Never commit them or paste them into public issues. The raw TOML editor shows plaintext (protected with `FLAG_SECURE`, autofill disabled).
- No analytics, ads, or telemetry SDKs; app-layer code writes no `Log`/`println` statements. Network activity comes only from the tunnel and optional `https://` `list` rule sets.

## Acknowledgements & license

- **[Yamabiko](https://github.com/AFK-in-RL/yamabiko)** and **[Tsubasa](https://github.com/AFK-in-RL/tsubasa)** by **AFK-in-RL** — PolyForm Noncommercial License 1.0.0.
  `Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)`
- **[aiyou1124/yamabiko-android](https://github.com/aiyou1124/yamabiko-android)** (`1073ee99`) — original `VpnService` wrapper baseline, substantially modified here.

This repository is licensed under **[PolyForm Noncommercial License 1.0.0](LICENSE)**. Noncommercial use only; commercial use requires separate authorization from upstream.
