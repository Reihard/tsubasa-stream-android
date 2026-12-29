# Tsubasa Stream for Android

[简体中文](README.md) · **English**

A self-hosted Android VPN client plus a one-command server installer that brings [Tsubasa](https://github.com/AFK-in-RL/tsubasa) **streams** mode to a phone.
One goal: **on a mainland-China network line, be fast, stay up, stay hard to fingerprint — and never route domestic sites through a foreign hop.**

> Unofficial third-party port. The core engine [Yamabiko](https://github.com/AFK-in-RL/yamabiko) and Tsubasa are maintained by AFK-in-RL;
> this project only provides the Android adaptation, the server deployment script and the routing policy.

> Latest release: **313.43-100002** — [Release stream-v313.43-100002](https://github.com/Reihard/tsubasa-stream-android/releases/tag/stream-v313.43-100002).

---

## Why this exists

### A different kind of tunnel

The common approach is to nest WireGuard, Hysteria2 or VLESS *inside* a UDP tunnel. On this line that performs poorly.
Measured on the same carrier line and the same server, five interleaved rounds:

| Path | 30 MB download, mean | First byte |
| --- | --- | --- |
| **Tsubasa streams** | **14.2 MB/s** | YouTube 0.41–0.50 s |
| HY2 inside a Tsubasa packet tunnel | 5.6 MB/s | 0.51–0.55 s |
| VLESS Reality, direct | 2.8 MB/s | 0.9–3.1 s (erratic) |
| HY2 direct, UDP | 1.25 MB/s | 0.62–1.04 s |

The difference is not the protocol brand. It is **who terminates TCP**.

- **Packet mode** (WireGuard / HY2 / VLESS nested): the tunnel carries IP packets as they are. The phone's TCP connection to the website has to
  survive end to end across a 150 ms tunnel; one lost packet waits for an end-to-end retransmission, and the connection collapses when the line jitters.
- **Streams mode**: the core on the phone **terminates TCP locally**, carries the data as streams through the tunnel, and the server
  **opens a fresh local TCP connection** to the destination. Two independent TCP legs; packet loss is repaired by the tunnel's own FEC and is
  almost invisible above. Once at the server the target is reached directly — the shortest possible path, no extra protocol needed.

This is also why the server here runs **no sing-box, no domain and no certificate**: in streams mode the server is the end of the road.

### Two problems that had to be solved

Bringing streams to Android surfaced two problems that only show up on a real device and cannot be worked around. Most of this project is about them.

**1. Routing: domestic sites must not detour through the US**

With the tunnel off, Baidu opens in 0.07 s. With every packet sent abroad, it takes 1.3–2.6 s.
The core's built-in "probe by IP ownership" asks 8.8.8.8 for each name and checks whether the answer lies in a China IP table.
But every major Chinese site has overseas CDN nodes today; seen from abroad, Baidu, QQ and Taobao all *look* foreign, so they were all sent around the world.

**2. Android Private DNS stops the lists from ever applying**

Android 9+ in its default "Private DNS: automatic" mode upgrades a VPN's `1.1.1.1` / `8.8.8.8` to **DNS-over-TLS (TCP 853)**.
DoT is a TCP stream; the core carries it like any other traffic, while the routing decision only reads **plain UDP 53** queries.
Result: 34,575 rules loaded, none ever applied. An app cannot change that system setting, so it has to be designed around.

### Principle: routing belongs to the app

The server **only connects**: it issues a QR code with password, address and transport parameters. **Routing is decided entirely by the app**
and merged into the effective config at connect time.
Same server, different policy per phone; switch servers without touching routing; the policy never leaks into the QR code.

Client and server **upgrade together**, and the server regenerates device profiles after an upgrade. So the app carries no
"migrate an old config" logic — a profile with a legacy routing table is rejected with a clear message instead of being silently guessed at.

---

## What it does now

### Two decisions on the home screen

```
Networking   [Global]  [China direct ✓]
DNS entry    [Default ✓]  [Custom]        ← only under "China direct"
▸ Advanced rules (0)                       ← collapsed by default
```

| Mode | Behaviour |
| --- | --- |
| **Global** | Everything through the server; DNS resolved inside the tunnel; no routing decisions at all. |
| **China direct** (default) | **Two** bundled domain lists decide: major foreign sites → via the server; domestic sites → direct. Anything neither covers falls back to the core's IP-ownership check. |

**Why two lists**: with only a "China direct" list, `google.com` / `youtube.com` are misjudged as domestic by the core's probe (they have reachable nodes in China)
and then resolved by a mainland DNS to poisoned addresses. So 25,874 foreign domains are **explicitly sent through the tunnel** first, then 8,701 domestic
domains are marked direct — both ahead of the probe. Lists come from [v2fly/domain-list-community](https://github.com/v2fly/domain-list-community)
(MIT, the same data as sing-box's `geosite:cn`), bundled in the APK, usable offline.

### DNS entry: getting around Android Private DNS

Since the system upgrades the VPN's DNS to DoT, hand it an address **it cannot upgrade** — a resolver that answers plain UDP 53 only and does not listen on 853.

- **Default**: points at two public resolvers that offer no DoT — UltraDNS (Vercara) `156.154.70.1` + `156.154.71.1`, plain UDP 53.
  The core carries the queries **through the tunnel** to the server, which resolves them upstream — not poisonable, not upgradable. **No server-side forwarder is needed**, and it works right after install.
- **Custom**: a **public IPv4 address on your own server** (any resolver, as long as it answers plain UDP 53 and presents no valid DoT certificate on 853).
  The phone reaches it **directly**, outside the tunnel, so the exit IP never appears in DNS queries.

Legacy persisted `tunnel` / `config` values decode to "Default". The server script's DNS forwarder is now **optional**: `install` does not install one by default,
`upgrade` keeps an already-installed one, `--dns-forwarder` installs it explicitly, and `--no-dns-forwarder` removes only files carrying the script's marker.

**How DNS actually splits** (done by the core, nothing to configure): names on the domestic list → Alibaba `223.5.5.5` / Tencent `119.29.29.29` directly,
yielding local CDN IPs; everything else → plain UDP 53 through the tunnel to the default public resolvers, yielding clean IPs. Domestic names use domestic DNS, foreign names use foreign DNS.

### Advanced rules: patching the lists

Intranet names, sites the lists get wrong, domains you want blocked — add a few rules under the collapsed "Advanced rules". They are **layered on top of China direct**; no mode switching.

- Rules: `suffix,example.com,direct` · `domain,host.example.com,proxy` · `keyword,ads,block` · `list,https://…/rules.txt,direct`
- Direct IPv4 CIDRs: `10.0.0.0/8`
- Targets: `direct` / `proxy` / `block`
- **User rules are rendered before the bundled lists.** The core picks the longest suffix, and at equal length the rule written first wins, so your rule overrides a same-name list entry.

Measured on the device: adding `suffix,bilibili.com,proxy` moved Bilibili from direct to via the server, and the core's decision log names your rule as the reason.

### Also

- Three import paths (QR / TOML file / pasted enrollment code); the profile is stored encrypted with Android Keystore AES-GCM, never shows the password, excluded from backup.
- Server script: `install` / `upgrade` / `status` / `doctor` / `new-device` / `show-qr` / `uninstall`, all with `--dry-run`.
  It manages only its own `tsubasa-stream` resources and leaves other services on the host alone; `doctor` covers the service, firewall, TUN, DNS and licences
  (no forwarder is installed by default; when the optional forwarder is enabled it also checks that it listens, really answers, and does not offer DoT).
- Core upgraded to Tsubasa / Yamabiko **313.43** (Yamabiko commit `00dd9aa…`); keeps the 313.05 `PacketFlow.ChangeSettings` adaptation,
  so on a network change the core reconnects by itself and keeps streams.

---

## Real-device results

> The table below is **313.05-era** device measurement, kept as historical data. The 313.43 local gates are under [Building](#building) and in the release notes.

Sony H8296 · Android 10 · **Private DNS left on "automatic"** (the hardest, and the realistic, case)

| Scenario | Result |
| --- | --- |
| Fresh install, zero configuration, connect | System DNS automatically points at the tunnel forwarder; Baidu / Taobao / gov.cn direct, TTFB **0.04–0.16 s**; Google / YouTube / GitHub clean via the exit; `google generate_204` = 204 |
| Same line before the fix | Baidu TTFB **1.3–2.6 s** (everything via the US) |
| Exit per path | Domestic sites `58.215.x.x` (local ISP) · foreign sites via the Los Angeles exit — each on its own |
| Advanced-rule override | User rule `suffix,bilibili.com,proxy` beat the list's direct; decision `by="suffix,bilibili.com,proxy"` |
| Legacy config | A TOML with `[route]` is refused on import, red banner, save blocked |
| Idle CPU (screen off) | 313.05 about **1%** of one core (310.34 about 16%) |
| Blackout recovery | After a **155 s** bidirectional blackout, the open long-lived connection never closed, 10/10 probes alive, resumed within 1 s |
| YouTube in Chrome | Page and video streams all through the tunnel, `proxy=42 failed=0` |

---

## Quick start

### 1. Server (root, Debian 12/13, TUN capable)

```bash
sudo bash server/deploy-tsubasa-stream.sh install --dry-run --server-host vpn.example.net   # see what it would do
sudo bash server/deploy-tsubasa-stream.sh install --server-host vpn.example.net             # install
sudo bash server/deploy-tsubasa-stream.sh show-qr phone-01                                   # scan this on the phone (it is a secret)
sudo bash server/deploy-tsubasa-stream.sh new-device tablet                                 # add another device
sudo bash server/deploy-tsubasa-stream.sh doctor                                            # self-check
```

The install does **not** deploy a DNS forwarder by default: the default DNS entry uses public resolvers carried through the tunnel, so no server-side forwarder is needed.
If you want the old in-tunnel forwarder (`10.10.0.254:53`, plain UDP, nothing on 853), pass `--dns-forwarder`.
Full details in the [server install guide](docs/guide/stream-server-install.md).

### 2. Phone

1. Install the signed release APK (see [Releases](https://github.com/Reihard/tsubasa-stream-android/releases)) or build it yourself.
2. Open the app → **Scan to connect** → scan the server QR → confirm the preview (password hidden) → save.
3. **Just tap "Connect".** China direct + the default DNS entry is the default; nothing to change.
4. Add a few rules under "Advanced rules" if you need them; when you change servers, scan again — routing settings stay.

The QR code and profile files are as sensitive as a password: no screenshots, no pasting into chats or commits.

---

## Building

JDK 17 · Android SDK 35 · NDK 28.2.13676358 · Go 1.27.x

```bash
bash scripts/build-stream-apk.sh --all                 # debug + unsigned release + unit tests + lint
bash scripts/build-stream-apk.sh --all --build-number 100002
```

Artifacts land in `artifacts/stream-android/` with `SHA256SUMS` and `build-info.json`. A signed release needs the `TSUBASA_STREAM_KEYSTORE*` environment variables (never committed).
CI rebuilds the AAR from the pinned upstream commit as a gate; a `stream-v*` tag triggers the signed release. See [release & CI](docs/guide/stream-release.md).

```bash
sudo bash server/tests/test-deploy-tsubasa-stream.sh   # server script offline tests (476)
sudo bash tests/stream-release/check-apk.sh <apk> debug
sudo bash tests/stream-release/routing-roundtrip.sh    # server TOML → QR → real decode → app merge → independent tomllib check
```

---

## Repository layout

| Path | Purpose |
| --- | --- |
| `stream-android/` | Android sources (`dev.reihard.tsubasa.stream`); the two bundled lists live in `app/src/main/assets/` |
| `server/deploy-tsubasa-stream.sh` | Server install / upgrade / status / doctor / QR / uninstall, including the optional DNS forwarder |
| `server/tests/` | Offline tests for the server script |
| `scripts/build-stream-apk.sh` | Build, tests, lint, APK verification |
| `scripts/gen-cn-direct-list.py` · `check-cn-direct-list.py` | List generation and validation (deterministic, reproducible) |
| `tests/stream-release/` | Independent QA: APK verification, QR round-trip |
| `versions.lock` | Pins for Tsubasa / Yamabiko / toolchain / signing certificate |
| `.github/workflows/stream-android.yml` | Build and signed release |
| `docs/guide/` · `docs/design/` | Install, release and design notes |

## Known limitations

- `arm64-v8a` only, `minSdk 26`.
- A device without a SIM cannot exercise Wi-Fi↔cellular switching. The underlying logic (the core polls its exit address every second and reconnects by itself, keeping streams) is verified on Linux; the Android device run is still pending.
- Per-app routing (`[apps]`) and `socks-listen` are not adapted.
- Server-side `-look quic` (QUIC browser camouflage) is not wired into the installer yet; it is mutually exclusive with `-obfs` and needs its own evaluation.

## Licence

The Yamabiko core, Tsubasa and this port use **PolyForm Noncommercial 1.0.0**: personal research, experimentation and non-commercial use; commercial use needs separate permission.
The bundled domain lists come from v2fly/domain-list-community (MIT). The APK ships every third-party licence.
Please keep `Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)`.
