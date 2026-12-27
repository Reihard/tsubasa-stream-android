#!/usr/bin/env python3
"""Generate the bundled CN-direct domain list for the Tsubasa / Yamabiko core.

The source is the MIT-licensed v2fly/domain-list-community repository.  We start
at ``data/cn`` (the same data as ``geosite:cn``), recursively expand every
``include:`` directive (with attribute filtering), drop ``regexp:`` /
``keyword:`` / invalid rules, convert ``full:`` rules to ``DOMAIN,`` and
``domain:`` / bare rules to ``DOMAIN-SUFFIX,``, then write a deterministic,
pure-ASCII list file that the Go core can load with ``list,<file>,direct``.

Core list-file semantics (verified against the Go parser):
  * ``DOMAIN-SUFFIX,example.com`` matches example.com and all subdomains.
  * ``DOMAIN,example.com`` is ALSO suffix semantics inside a list file.
  * ``#`` starts a comment, blank lines are skipped, BOM and CRLF are tolerated.
  * ``full:``, ``regexp:``, ``include:`` and CIDR lines are NOT list syntax.
    A single bad line makes the whole list fail at StartTunnel, so everything
    emitted here is strictly validated.

Usage:
    python scripts/gen-cn-direct-list.py --out stream-android/app/src/main/assets/cn-direct.txt

Stdlib only.  No third-party packages are required.
"""

from __future__ import annotations

import argparse
import datetime as _dt
import hashlib
import re
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

DEFAULT_BASE_URL = "https://raw.githubusercontent.com/v2fly/domain-list-community/master/data"
DEFAULT_OUT = "stream-android/app/src/main/assets/cn-direct.txt"
DEFAULT_ENTRY = "cn"
SOURCE_REPO = "https://github.com/v2fly/domain-list-community"
SOURCE_REF = "master"
LICENSE_LINE = "MIT (Copyright (c) 2018-2019 V2Ray; v2fly/domain-list-community contributors)"
FETCH_TIMEOUT_SECONDS = 60
FETCH_ATTEMPTS = 3
MAX_DROP_RATIO = 0.01  # more than 1% dropped entries is treated as a source error

# Include names become cache file names; keep them to a safe, flat subset.
# Upstream list names may contain '!' (e.g. 'geolocation-!cn', 'category-ai-!cn').
NAME_RE = re.compile(r"^[A-Za-z0-9!][A-Za-z0-9._!-]*$")
# A DNS label: 1-63 chars, alnum at both ends, hyphens only inside.
LABEL_RE = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")

RULE_PREFIXES = ("domain", "full", "regexp", "keyword")


def _die(message: str) -> "NoReturn":  # type: ignore[name-defined]
    print("error: " + message, file=sys.stderr)
    raise SystemExit(1)


class Entry:
    """One rule from an upstream data file, before flattening."""

    __slots__ = ("kind", "value", "attrs")

    def __init__(self, kind: str, value: str, attrs: frozenset[str]) -> None:
        self.kind = kind  # domain | full | regexp | keyword | unknown
        self.value = value
        self.attrs = attrs  # attributes without the leading '@', lower-cased

    def key(self) -> tuple:
        # Mirror upstream RoughEntries dedup: type:value:@attrs.  Domain values
        # are case-insensitive; regexp/keyword bodies keep their original case.
        value = self.value.lower() if self.kind in ("domain", "full") else self.value
        return (self.kind, value, tuple(sorted(self.attrs)))


class Include:
    __slots__ = ("name", "must", "ban")

    def __init__(self, name: str, must: tuple[str, ...], ban: tuple[str, ...]) -> None:
        self.name = name
        self.must = must  # @attr tokens that the entry must carry
        self.ban = ban  # @-attr tokens that the entry must NOT carry


class ParsedFile:
    __slots__ = ("entries", "includes")

    def __init__(self) -> None:
        self.entries: list[Entry] = []
        self.includes: list[Include] = []


class Generator:
    def __init__(
        self,
        base_url: str,
        cache_dir: Path | None,
        refresh: bool,
        warnings: list[str],
    ) -> None:
        self.base_url = base_url.rstrip("/")
        self.cache_dir = cache_dir
        self.refresh = refresh
        self.warnings = warnings
        self.text_cache: dict[str, str] = {}
        self.parsed: dict[str, ParsedFile] = {}
        self.resolved: dict[str, dict[tuple, Entry]] = {}
        self.resolving: list[str] = []

    # ---- fetching -------------------------------------------------------
    def fetch_text(self, name: str) -> str:
        if name in self.text_cache:
            return self.text_cache[name]
        if not NAME_RE.match(name) or ".." in name or "/" in name or "\\" in name:
            _die(f"unsafe include name {name!r}")
        url = self.base_url + "/" + name
        cache_path = self.cache_dir / name if self.cache_dir is not None else None

        data: bytes | None = None
        if cache_path is not None and cache_path.is_file() and not self.refresh:
            data = cache_path.read_bytes()
        else:
            last_error: Exception | None = None
            for attempt in range(1, FETCH_ATTEMPTS + 1):
                try:
                    request = urllib.request.Request(
                        url,
                        headers={"User-Agent": "tsubasa-cn-direct-list-generator/1.0"},
                    )
                    with urllib.request.urlopen(request, timeout=FETCH_TIMEOUT_SECONDS) as response:
                        data = response.read()
                    last_error = None
                    break
                except Exception as exc:  # URLError, HTTPError, timeout, ...
                    last_error = exc
                    if attempt < FETCH_ATTEMPTS:
                        time.sleep(attempt * 2)
            if data is None:
                if cache_path is not None and cache_path.is_file():
                    print(
                        f"warning: fetch failed for {url} ({last_error}); using cached copy",
                        file=sys.stderr,
                    )
                    data = cache_path.read_bytes()
                else:
                    _die(
                        f"failed to fetch {url} after {FETCH_ATTEMPTS} attempts: "
                        f"{last_error!r}. No cached copy is available; refusing to fabricate a list."
                    )
            if cache_path is not None:
                cache_path.parent.mkdir(parents=True, exist_ok=True)
                cache_path.write_bytes(data)

        try:
            text = data.decode("utf-8-sig")
        except UnicodeDecodeError as exc:
            _die(f"{name}: upstream file is not valid UTF-8: {exc}")
        self.text_cache[name] = text
        return text

    # ---- parsing --------------------------------------------------------
    def parse(self, name: str) -> ParsedFile:
        if name in self.parsed:
            return self.parsed[name]
        text = self.fetch_text(name)
        parsed = ParsedFile()
        for line_number, raw_line in enumerate(text.splitlines(), start=1):
            line = raw_line.split("#", 1)[0].strip()
            if not line:
                continue
            parts = line.split()
            head = parts[0]
            if head == "include:" or head.startswith("include:"):
                self._parse_include(name, line_number, head, parts, parsed)
                continue

            kind = "domain"
            value = head
            if ":" in head:
                prefix, _, rest = head.partition(":")
                if prefix in RULE_PREFIXES:
                    kind = prefix
                    value = rest
                else:
                    # Unknown rule type: keep it so it is counted and dropped.
                    kind = "unknown"
                    value = head

            attrs: set[str] = set()
            for token in parts[1:]:
                if token.startswith("@"):
                    attrs.add(token[1:].lower())
                elif token.startswith("&"):
                    # Affiliation metadata; irrelevant when flattening.
                    continue
                else:
                    self.warnings.append(
                        f"{name}:{line_number}: ignored unknown field {token!r}"
                    )
            parsed.entries.append(Entry(kind, value, frozenset(attrs)))

        self.parsed[name] = parsed
        return parsed

    def _parse_include(
        self, name: str, line_number: int, head: str, parts: list[str], parsed: ParsedFile
    ) -> None:
        if head == "include:":
            rest = parts[1:]
        else:
            rest = [head[len("include:") :]] + parts[1:]
        if not rest or not rest[0]:
            self.warnings.append(f"{name}:{line_number}: empty include directive ignored")
            return
        target = rest[0]
        must: list[str] = []
        ban: list[str] = []
        for token in rest[1:]:
            if token.startswith("@"):
                attr = token[1:].lower()
                if attr.startswith("-"):
                    # '@-attr' bans entries carrying the attribute 'attr'.
                    # Upstream data uses e.g. 'include:jd @-!cn', which bans
                    # the literal attribute '!cn' (entries cast out of cn lists).
                    ban.append(attr[1:])
                else:
                    must.append(attr)
            elif token.startswith("&"):
                continue
            else:
                self.warnings.append(
                    f"{name}:{line_number}: ignored unknown include field {token!r}"
                )
        parsed.includes.append(Include(target, tuple(must), tuple(ban)))

    # ---- include expansion ---------------------------------------------
    @staticmethod
    def _matches(entry: Entry, include: Include) -> bool:
        # Upstream isMatchAttrFilters: entries with no attributes only match an
        # unfiltered include; otherwise every @attr must be present and every
        # @-attr must be absent.  A bare include (no filters) matches everything.
        if not include.must and not include.ban:
            return True
        for attr in include.must:
            if attr not in entry.attrs:
                return False
        for attr in include.ban:
            if attr in entry.attrs:
                return False
        return True

    def resolve(self, name: str) -> dict[tuple, Entry]:
        if name in self.resolved:
            return self.resolved[name]
        if name in self.resolving:
            cycle = " -> ".join(self.resolving + [name])
            _die(f"circular include detected: {cycle}")
        self.resolving.append(name)
        try:
            parsed = self.parse(name)
            rough: dict[tuple, Entry] = {}
            for entry in parsed.entries:
                rough[entry.key()] = entry
            for include in parsed.includes:
                source = self.resolve(include.name)
                for entry in source.values():
                    if self._matches(entry, include):
                        rough[entry.key()] = entry
            self.resolved[name] = rough
            return rough
        finally:
            self.resolving.pop()


def normalize_domain(raw: str) -> str | None:
    """Lower-case, punycode-encode IDN labels, validate.  None means drop."""
    value = raw.strip().lower()
    if value.endswith("."):
        value = value[:-1]
    if not value:
        return None
    if any(ord(ch) > 127 for ch in value):
        try:
            value = value.encode("idna").decode("ascii").lower()
        except (UnicodeError, ValueError):
            return None
    if len(value) > 253:
        return None
    for label in value.split("."):
        if not LABEL_RE.match(label):
            return None
    return value


VERDICT_TITLES = {
    "direct": "Chinese-domain direct list",
    "proxy": "Foreign-domain proxy list",
}


def build_header(
    commit: str | None,
    date: str,
    entry: str,
    verdict: str,
    suffix_count: int,
    full_count: int,
    regexp_dropped: int,
    keyword_dropped: int,
    invalid_dropped: int,
    excluded: int,
    body_sha256: str,
) -> str:
    total = suffix_count + full_count
    lines = [
        f"# {VERDICT_TITLES[verdict]} for the Tsubasa / Yamabiko core.",
        "# Generated by: scripts/gen-cn-direct-list.py",
        f"# Source: {SOURCE_REPO} (data/{entry}, includes flattened recursively)",
        f"# Upstream ref: {SOURCE_REF}",
    ]
    if commit:
        lines.append(f"# Upstream commit: {commit}")
    else:
        lines.append(f"# Upstream commit: not pinned (files fetched {date} UTC)")
    lines.extend(
        [
            f"# License: {LICENSE_LINE}",
            f"# Generated: {date} (UTC)",
            f"# Entries: {total} (DOMAIN-SUFFIX: {suffix_count}, DOMAIN: {full_count})",
            f"# Dropped: regexp={regexp_dropped}, keyword={keyword_dropped}, invalid={invalid_dropped}",
            f"# Excluded: {excluded} (also present in the China direct list; direct wins)",
            "# Body-SHA256: " + body_sha256,
            "#   (SHA-256 of the entry lines below: sorted, LF-terminated, header excluded)",
            "# Core format: DOMAIN-SUFFIX,example.com matches example.com and all subdomains;",
            "#   DOMAIN,example.com is ALSO suffix semantics inside a list file (full: converted).",
            "#   No regexp, include, keyword, IP/CIDR, full: or bare lines are emitted.",
        ]
    )
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Generate the bundled CN-direct domain list from v2fly/domain-list-community."
    )
    parser.add_argument("--out", default=DEFAULT_OUT, help=f"output file (default: {DEFAULT_OUT})")
    parser.add_argument(
        "--base-url",
        default=DEFAULT_BASE_URL,
        help="base URL of the upstream data directory (default: %(default)s)",
    )
    parser.add_argument(
        "--cache-dir",
        default=None,
        help="directory to store raw fetched upstream files; reused on later runs (offline capable)",
    )
    parser.add_argument("--commit", default=None, help="upstream commit SHA to record in the header")
    parser.add_argument(
        "--date",
        default=None,
        help="generation date (UTC, YYYY-MM-DD) recorded in the header; default: today (UTC)",
    )
    parser.add_argument("--entry", default=DEFAULT_ENTRY, help="upstream entry file to expand (default: cn)")
    parser.add_argument(
        "--verdict",
        choices=("direct", "proxy"),
        default="direct",
        help="what the list is for; only affects the header text (default: direct)",
    )
    parser.add_argument(
        "--exclude-domains-from",
        default=None,
        help="a generated list file whose domains are removed from this one (direct wins over proxy)",
    )
    parser.add_argument(
        "--refresh",
        action="store_true",
        help="ignore existing --cache-dir files and re-fetch from --base-url",
    )
    args = parser.parse_args(argv)

    date = args.date or _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%d")
    if not DATE_RE.match(date):
        _die(f"--date must be YYYY-MM-DD, got {date!r}")

    cache_dir = Path(args.cache_dir) if args.cache_dir else None
    warnings: list[str] = []
    generator = Generator(args.base_url, cache_dir, args.refresh, warnings)

    rough = generator.resolve(args.entry)

    regexp_dropped = 0
    keyword_dropped = 0
    invalid_dropped = 0
    invalid_samples: list[str] = []
    # domain -> True if any 'full' rule exists (DOMAIN, wins over DOMAIN-SUFFIX,)
    domains: dict[str, bool] = {}
    for entry in rough.values():
        if entry.kind == "regexp":
            regexp_dropped += 1
            continue
        if entry.kind == "keyword":
            keyword_dropped += 1
            continue
        if entry.kind not in ("domain", "full"):
            invalid_dropped += 1
            if len(invalid_samples) < 10:
                invalid_samples.append(f"{entry.kind}:{entry.value}")
            continue
        domain = normalize_domain(entry.value)
        if domain is None:
            invalid_dropped += 1
            if len(invalid_samples) < 10:
                invalid_samples.append(entry.value)
            continue
        if entry.kind == "full":
            domains[domain] = True
        else:
            domains.setdefault(domain, False)

    total_entries = len(rough)
    dropped = regexp_dropped + keyword_dropped + invalid_dropped
    suffix_count = sum(1 for is_full in domains.values() if not is_full)
    full_count = sum(1 for is_full in domains.values() if is_full)

    print(f"resolved entries (before dropping): {total_entries}")
    print(f"upstream files parsed: {len(generator.parsed)}")
    print(f"warnings: {len(warnings)}")
    for warning in warnings[:10]:
        print("  warning: " + warning, file=sys.stderr)
    if invalid_samples:
        print("invalid samples: " + ", ".join(invalid_samples), file=sys.stderr)

    if total_entries == 0:
        _die(f"entry {args.entry!r} resolved to zero rules; refusing to write an empty list")

    drop_ratio = dropped / total_entries
    if drop_ratio > MAX_DROP_RATIO:
        _die(
            f"{dropped}/{total_entries} resolved entries ({drop_ratio:.2%}) were dropped "
            f"(regexp={regexp_dropped}, keyword={keyword_dropped}, invalid={invalid_dropped}); "
            f"this exceeds the {MAX_DROP_RATIO:.0%} sanity threshold. Refusing to write the list."
        )

    excluded = 0
    if args.exclude_domains_from:
        exclude_path = Path(args.exclude_domains_from)
        if not exclude_path.is_file():
            _die(f"--exclude-domains-from: no such file {exclude_path}")
        keepouts = set()
        for raw in exclude_path.read_text(encoding="ascii").splitlines():
            head, _, domain = raw.partition(",")
            if head in ("DOMAIN", "DOMAIN-SUFFIX"):
                keepouts.add(domain.strip())
        if not keepouts:
            _die(f"--exclude-domains-from: no domains found in {exclude_path}")
        before = len(domains)
        domains = {d: f for d, f in domains.items() if d not in keepouts}
        excluded = before - len(domains)
        if not domains:
            _die(f"every entry of {args.entry!r} is also in {exclude_path}; nothing left")
        suffix_count = sum(1 for is_full in domains.values() if not is_full)
        full_count = sum(1 for is_full in domains.values() if is_full)

    entry_lines = sorted(
        ("DOMAIN," if is_full else "DOMAIN-SUFFIX,") + domain
        for domain, is_full in domains.items()
    )
    body = ("\n".join(entry_lines) + "\n").encode("ascii")
    body_sha256 = hashlib.sha256(body).hexdigest()
    header = build_header(
        args.commit,
        date,
        args.entry,
        args.verdict,
        suffix_count,
        full_count,
        regexp_dropped,
        keyword_dropped,
        invalid_dropped,
        excluded,
        body_sha256,
    )
    output = header.encode("ascii") + body

    out_path = Path(args.out)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(output)

    print(f"unique DOMAIN-SUFFIX rules: {suffix_count}")
    print(f"unique DOMAIN (full) rules: {full_count}")
    print(f"regexp dropped: {regexp_dropped}")
    print(f"keyword dropped: {keyword_dropped}")
    print(f"invalid dropped: {invalid_dropped}")
    print(f"excluded (in direct list): {excluded}")
    print(f"total bytes: {len(output)}")
    print(f"body SHA-256: {body_sha256}")
    print(f"wrote: {out_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
