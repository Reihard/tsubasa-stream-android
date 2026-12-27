#!/usr/bin/env python3
"""Validate the bundled CN-direct list file consumed by the Tsubasa / Yamabiko core.

Usage:
    python scripts/check-cn-direct-list.py [path]

The path defaults to ``stream-android/app/src/main/assets/cn-direct.txt`` (relative
to the repository root).  Exits 0 when the file is valid, 1 otherwise, printing
every problem found.  Stdlib only.

Checks:
  * every non-comment line matches ``^(DOMAIN-SUFFIX|DOMAIN),[a-z0-9.-]+$``
  * every domain label is a valid DNS label and the domain is <= 253 chars
  * no domain appears twice (across DOMAIN and DOMAIN-SUFFIX as well)
  * entry count is within 1,000 .. 1,000,000
  * pure ASCII, no UTF-8 BOM, LF-only line endings, trailing newline
  * the header (leading '#' lines) names the source repository and the license
  * the ``# Body-SHA256:`` value in the header matches the recomputed hash of
    the entry lines (everything after the header, LF-terminated)
"""

from __future__ import annotations

import hashlib
import re
import sys
from pathlib import Path

DEFAULT_PATH = "stream-android/app/src/main/assets/cn-direct.txt"
ENTRY_RE = re.compile(r"^(DOMAIN-SUFFIX|DOMAIN),([a-z0-9.-]+)$")
LABEL_RE = re.compile(r"^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$")
SHA_RE = re.compile(r"^#\s*Body-SHA-?256:\s*([0-9a-fA-F]{64})\s*$", re.MULTILINE)
MIN_ENTRIES = 1000
MAX_ENTRIES = 1_000_000
MAX_DOMAIN_LENGTH = 253
SOURCE_MARKER = "github.com/v2fly/domain-list-community"


def main(argv: list[str]) -> int:
    if len(argv) > 2 or (len(argv) == 2 and argv[1] in ("-h", "--help")):
        print(__doc__.strip())
        return 0 if len(argv) == 2 else 1
    path = Path(argv[1]) if len(argv) == 2 else Path(DEFAULT_PATH)

    errors: list[str] = []

    try:
        data = path.read_bytes()
    except OSError as exc:
        print(f"FAIL: cannot read {path}: {exc}", file=sys.stderr)
        return 1

    if data.startswith(b"\xef\xbb\xbf"):
        errors.append("file starts with a UTF-8 BOM (must be UTF-8 without BOM)")
    non_ascii = sum(1 for byte in data if byte > 0x7F)
    if non_ascii:
        errors.append(f"file contains {non_ascii} non-ASCII byte(s); the list must be pure ASCII")
    cr_count = data.count(b"\r")
    if cr_count:
        errors.append(f"file contains {cr_count} CR byte(s); LF-only line endings are required")
    if not data.endswith(b"\n"):
        errors.append("file does not end with a newline")

    # Split on LF.  A single trailing LF is the terminator, not an empty line.
    raw_lines = data.split(b"\n")
    if raw_lines and raw_lines[-1] == b"":
        raw_lines.pop()

    header_lines: list[str] = []
    entries_started = False
    first_entry_offset: int | None = None
    offset = 0
    entry_count = 0
    suffix_count = 0
    full_count = 0
    seen_domains: dict[str, int] = {}

    for index, raw in enumerate(raw_lines, start=1):
        line = raw.decode("ascii", errors="replace")
        if raw.startswith(b"#"):
            if entries_started:
                errors.append(f"line {index}: comment line found after entries started")
            else:
                header_lines.append(line)
            offset += len(raw) + 1
            continue

        if not entries_started:
            entries_started = True
            first_entry_offset = offset

        match = ENTRY_RE.match(line)
        if match is None:
            shown = line if len(line) <= 80 else line[:80] + "..."
            errors.append(f"line {index}: invalid entry syntax: {shown!r}")
            offset += len(raw) + 1
            continue

        rule_type, domain = match.group(1), match.group(2)
        entry_count += 1
        if rule_type == "DOMAIN-SUFFIX":
            suffix_count += 1
        else:
            full_count += 1

        if len(domain) > MAX_DOMAIN_LENGTH:
            errors.append(f"line {index}: domain longer than {MAX_DOMAIN_LENGTH} chars: {domain}")
        labels = domain.split(".")
        for label in labels:
            if not LABEL_RE.match(label):
                errors.append(f"line {index}: invalid domain label {label!r} in {domain!r}")
        if domain in seen_domains:
            errors.append(
                f"line {index}: duplicate domain {domain!r} "
                f"(first seen on line {seen_domains[domain]})"
            )
        else:
            seen_domains[domain] = index
        offset += len(raw) + 1

    if not header_lines:
        errors.append("missing header: the file must start with '#' comment lines")
    else:
        header = "\n".join(header_lines)
        header_lower = header.lower()
        if "source" not in header_lower:
            errors.append("header is missing a Source line")
        if "license" not in header_lower:
            errors.append("header is missing a License line")
        if SOURCE_MARKER not in header:
            errors.append(f"header does not name the upstream source repository ({SOURCE_MARKER})")
        if "MIT" not in header:
            errors.append("header does not state the MIT license")

    if not (MIN_ENTRIES <= entry_count <= MAX_ENTRIES):
        errors.append(
            f"entry count {entry_count} is outside the sane range "
            f"{MIN_ENTRIES}..{MAX_ENTRIES}"
        )

    body_sha256: str | None = None
    header_match = SHA_RE.search("\n".join(header_lines)) if header_lines else None
    if header_match is None:
        errors.append("header is missing a '# Body-SHA-256: <64 hex>' line")
    else:
        declared = header_match.group(1).lower()
        if first_entry_offset is None:
            errors.append("cannot verify the body SHA-256: the file has no entry lines")
        else:
            actual = hashlib.sha256(data[first_entry_offset:]).hexdigest()
            body_sha256 = actual
            if declared != actual:
                errors.append(
                    f"body SHA-256 mismatch: header says {declared}, recomputed {actual}"
                )

    if errors:
        print(f"FAIL: {path} ({len(errors)} problem(s))", file=sys.stderr)
        for error in errors:
            print(f"  - {error}", file=sys.stderr)
        return 1

    print(f"OK: {path}")
    print(f"  entries: {entry_count} (DOMAIN-SUFFIX: {suffix_count}, DOMAIN: {full_count})")
    print(f"  header lines: {len(header_lines)}")
    print(f"  bytes: {len(data)}")
    print(f"  body SHA-256: {body_sha256}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
