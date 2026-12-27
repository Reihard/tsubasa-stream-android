# Bundled CN-direct domain list (third-party data)

`stream-android/app/src/main/assets/cn-direct.txt` is a flattened, pure-ASCII copy of the
`geosite:cn` domain set. It is bundled into the APK as an asset; at connect time the app
copies it into the core's state directory and hands it to the Go core as a
`list,<file>,direct` rule (wiring lives in the Kotlin code, not here). The core already
has its own China IP table, so this file contains domains only — no IPs or CIDRs.

## Source and license

- Upstream repository: <https://github.com/v2fly/domain-list-community>
- License: **MIT** (the upstream `LICENSE` is copied verbatim to [`LICENSE`](LICENSE) in
  this directory; copyright (c) 2018-2019 V2Ray, v2fly/domain-list-community contributors).
- Entry point: `data/cn`, which is exactly `include:tld-cn` + `include:geolocation-cn`
  (the same data as `geosite:cn`). All transitive `include:` files were fetched and
  flattened: **363 upstream data files** in total.
- Pinned upstream commit: `2c22408bf551d648cad456c14499ca7a508e8952` (`master`,
  committed 2026-12-25T10:43:04Z, "create category-captcha (#4547)").
- Generated: **2026-12-27 (UTC)** by `scripts/gen-cn-direct-list.py`.

## Counts for the checked-in list

| Item | Value |
| --- | --- |
| Resolved upstream entries (before dropping) | 8,704 |
| Emitted rules | **8,701** |
| `DOMAIN-SUFFIX,<domain>` rules | 8,632 |
| `DOMAIN,<domain>` rules (from upstream `full:`) | 69 |
| `regexp:` rules dropped | 3 |
| `keyword:` rules dropped | 0 |
| Invalid entries dropped | 0 |
| Header lines / total lines | 14 / 8,715 |
| File size | 236,317 bytes (pure ASCII, LF, no BOM, trailing newline) |
| Body SHA-256 (sorted entry lines, header excluded) | `d2a97221576df217917679e072dccc38a20d549dbdc083b50cf84043d783fb64` |
| Whole-file SHA-256 (includes the date-stamped header) | `6699634c6bb62383d016e0d123e715bb1de20b54cdb19338bdce85e7151013a4` |

The counts and hashes are also recorded in the file's `#` header. The core limit is
1,048,576 entries per list; 8,701 is far below it.

## How to regenerate

Run from the repository root (Python 3, stdlib only):

```powershell
python scripts/gen-cn-direct-list.py --out stream-android/app/src/main/assets/cn-direct.txt
```

That plain command fetches the current upstream `master`, records the generation date
(today, UTC) and leaves the commit line as "not pinned". To reproduce the **checked-in
file byte-for-byte** (same upstream snapshot and date), pin the commit and date:

```powershell
python scripts/gen-cn-direct-list.py --out stream-android/app/src/main/assets/cn-direct.txt `
  --commit 2c22408bf551d648cad456c14499ca7a508e8952 --date 2026-12-27
```

Useful options:

- `--cache-dir <dir>` — save every raw upstream file under `<dir>` while fetching; later
  runs reuse those files (offline capable; `--refresh` re-fetches and overwrites them).
- `--base-url <url>` — override the upstream data-directory URL
  (default `https://raw.githubusercontent.com/v2fly/domain-list-community/master/data`)
  so a local mirror can be used offline.
- `--entry <name>` — start from another upstream file (default `cn`).
- `--verdict direct|proxy` — only sets the header title (default `direct`).
- `--exclude-domains-from <list>` — remove every domain that the given generated
  list already holds (used so the direct list wins over the proxy list).
- `--commit <sha>` / `--date YYYY-MM-DD` — values recorded in the header.

### The second bundled list: `cn-proxy.txt`

The App also ships `stream-android/app/src/main/assets/cn-proxy.txt`, generated
from upstream `geolocation-!cn` (same MIT source and snapshot) with the direct
list's domains excluded, so no domain is in both. It is handed to the core as
`list,cn-proxy.txt,proxy` **before** the direct list. It exists because the core's
`names.auto` probe judges a name by whether *any* resolved address lies in the
China table, and `google.com` / `youtube.com` resolve to China-reachable nodes from
a mainland vantage point; without the explicit proxy rule they were judged
domestic and poisoned. Pinned reproduction:

```powershell
python scripts/gen-cn-direct-list.py --out stream-android/app/src/main/assets/cn-proxy.txt `
  --entry "geolocation-!cn" --verdict proxy `
  --exclude-domains-from stream-android/app/src/main/assets/cn-direct.txt `
  --commit 2c22408bf551d648cad456c14499ca7a508e8952 --date 2026-12-27
```

Result: 25,874 rules (DOMAIN-SUFFIX 24,443, DOMAIN 1,431), 85 domains excluded as
also present in the direct list, body SHA-256
`37a9fe5578188238bbe906502d9891326dbf0d0eaee9ba4643ccabb8e14c0432`.
Validate it with the same checker: `python scripts/check-cn-direct-list.py stream-android/app/src/main/assets/cn-proxy.txt`.

The generator prints a summary (unique suffix count, full count, regexp/keyword/invalid
dropped, total bytes, body SHA-256). It exits non-zero without writing anything if more
than 1% of resolved entries would be dropped, if a fetch fails with no cached copy, or if
an include cycle is detected.

The output is deterministic for the same upstream snapshot: entries are sorted, the body
is hashed over the sorted LF-terminated entry lines without the header, and the header
only adds the upstream commit, the generation date and the counts. Two runs on the same
date with the same `--commit`/`--date` and the same upstream files are byte-identical.
Upstream changes (or a new date) change the header — and possibly the body hash; the body
hash is the stable fingerprint of the rule set itself.

## How to validate

```powershell
python scripts/check-cn-direct-list.py
```

`scripts/check-cn-direct-list.py` re-reads the asset (or a path passed as its first
argument) and asserts: every non-comment line matches `^(DOMAIN-SUFFIX|DOMAIN),[a-z0-9.-]+$`,
every label is valid, no duplicate domains, 1,000–1,000,000 entries, pure ASCII, no BOM,
LF-only line endings, header contains source and license, and the `Body-SHA256` in the
header equals the recomputed hash of the entry lines. It exits 0 on success and 1 with
clear messages otherwise.

## Core list-file format caveats (verified against the Go parser)

- A bare domain line `example.com` is a **suffix** rule: it matches `example.com` and
  every subdomain (label-boundary; `notexample.com` does not match).
- `DOMAIN-SUFFIX,example.com` has the same suffix semantics.
- `DOMAIN,example.com` **also** has suffix semantics inside list files — there is no
  exact-only form. Upstream `full:` entries are therefore converted to `DOMAIN,<host>`
  (documentation value only; they still match subdomains).
- `full:example.com` is **not** a recognized list-file prefix. Emitting it would fail
  validation and make the whole list error at StartTunnel. This file never contains
  `full:` lines.
- `regexp:` lines are dropped (3 in this snapshot); `keyword:` lines would be dropped too
  (none in this snapshot). `include:` lines are expanded recursively before shipping,
  with upstream attribute filtering: `include:name @attr` keeps only entries carrying
  `@attr`; `include:name @-attr` excludes entries carrying `@attr` (upstream data uses
  e.g. `@-!cn`); a bare `include:name` includes everything. Include cycles are an error.
- IPv4 CIDR lines are accepted by the core as networks but none are emitted here (the
  core already has its own China IP table). This file contains only `DOMAIN-SUFFIX,` and
  `DOMAIN,` lines.
- The core tolerates `#`, `//` and `;` comments, trailing ` # comment`, blank lines, a
  UTF-8 BOM and CRLF. This file uses none of those: it is pure ASCII, LF-only, without a
  BOM, with a trailing newline, and its only comments are the `#` header lines.
- **One bad line fails the whole list** and the core fails to start (VPN won't connect).
  That is why every emitted domain is strictly validated and why
  `scripts/check-cn-direct-list.py` exists.
- Single-label TLD entries are allowed (`DOMAIN-SUFFIX,cn` covers all of `.cn`, including
  `gov.cn`); `tld-cn` contributes the Chinese TLDs such as `cn`, `baidu`, `taobao`, etc.

## Notes

- This directory and the generated asset are derived data; do not hand-edit
  `cn-direct.txt`. Change the generator and regenerate instead.
- Upstream data is MIT-licensed; keep [`LICENSE`](LICENSE) with any redistribution.
