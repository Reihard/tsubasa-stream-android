#!/usr/bin/env bash
# shellcheck disable=SC2034  # globals below are read by the sourced deploy script
# Independent QA cross-check for the App-owned routing policy:
# server-generated connection-only TOML -> enrollment QR -> real QR decode ->
# real stream-android EnrollPayload.decode -> real RouteToml.merge
# (RoutePolicy.kt, RouteStore.kt) -> independent Python tomllib oracle.
#
# Flow (all inside a throwaway temp root; no host service, nft, sysctl or network):
#   1. deploy-tsubasa-stream.sh create_device / write_device_outputs -> TOML + PNG
#   2. zbarimg -> URI -> EnrollPayload.decode -> TOML bytes must equal the TOML file
#   3. Python oracle: server TOML is connection-only (no route/names/apps/gateway)
#   4. RoutingHarness.kt (real Kotlin code, JVM): default CN-direct merge, explicit
#      CN, global, user rule/CIDR ordering ahead of the bundled lists, rejection of
#      a profile carrying legacy [route]/[names] tables, codec round-trip (incl.
#      unknown resolver fallback), validation/injection/size limits
#   5. Python tomllib oracle over the merged documents written by the harness
#
# Run as root in Linux/WSL:
#   sudo bash tests/stream-release/routing-roundtrip.sh
#
# Requires: bash, python3, qrencode, zbarimg, java (JAVA_HOME honored), unzip,
# Android SDK platform android.jar (compile-only, for RouteStore.kt's Context
# import), org.json jar and the Kotlin compiler in a warm Gradle module cache.
set -euo pipefail
umask 077

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
DEPLOY="$REPO/server/deploy-tsubasa-stream.sh"
MAIN="$REPO/stream-android/app/src/main/java/dev/reihard/tsubasa/stream"
ENROLL="$MAIN/enroll/EnrollPayload.kt"
EDITOR="$MAIN/ProfileEditor.kt"
ROUTE_POLICY="$MAIN/RoutePolicy.kt"
ROUTE_STORE="$MAIN/RouteStore.kt"
HARNESS="$HERE/RoutingHarness.kt"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "run as root: sudo bash $0" >&2
    exit 77
fi
for tool in bash python3 qrencode zbarimg sha256sum awk sed mktemp unzip; do
    command -v "$tool" >/dev/null 2>&1 || { echo "missing required tool: $tool" >&2; exit 77; }
done

if ! command -v java >/dev/null 2>&1; then
    for candidate in "${JAVA_HOME:-}" $HOME/tsubasa-tools/jdk17 $HOME/tsubasa-tools/jdk; do
        if [[ -n "$candidate" && -x "$candidate/bin/java" ]]; then
            export JAVA_HOME="$candidate"
            export PATH="$candidate/bin:$PATH"
            break
        fi
    done
fi
command -v java >/dev/null 2>&1 || { echo "missing java; set JAVA_HOME" >&2; exit 77; }

GRADLE_MODULE_CACHE=""
for candidate in "${GRADLE_CACHE:-}" /root/.gradle/caches/modules-2/files-2.1 \
    $HOME/.gradle/caches/modules-2/files-2.1 "$HOME/.gradle/caches/modules-2/files-2.1"; do
    if [[ -n "$candidate" && -d "$candidate/org.jetbrains.kotlin/kotlin-compiler-embeddable" ]]; then
        GRADLE_MODULE_CACHE="$candidate"
        break
    fi
done
[[ -n "$GRADLE_MODULE_CACHE" ]] || { echo "Kotlin compiler not found in a Gradle cache; set GRADLE_CACHE" >&2; exit 77; }

jar_of() { # <group path> <artifact> [preferred version]
    local base="$GRADLE_MODULE_CACHE/$1/$2" version="${3:-}" found=""
    if [[ -n "$version" && -d "$base/$version" ]]; then
        found="$(find "$base/$version" -name "$2-*.jar" -type f | head -1)"
    fi
    if [[ -z "$found" ]]; then
        found="$(find "$base" -name "$2-*.jar" -type f 2>/dev/null | sort -V | tail -1)"
    fi
    [[ -n "$found" ]] || return 1
    printf '%s\n' "$found"
}

COMPILER="$(jar_of org.jetbrains.kotlin kotlin-compiler-embeddable 2.2.21)" || {
    echo "kotlin-compiler-embeddable jar not found" >&2; exit 77; }
KVER="$(basename "$COMPILER" .jar)"; KVER="${KVER#kotlin-compiler-embeddable-}"
STDLIB="$(jar_of org.jetbrains.kotlin kotlin-stdlib "$KVER")" || exit 77
SCRIPT_RT="$(jar_of org.jetbrains.kotlin kotlin-script-runtime "$KVER")" || exit 77
REFLECT="$(jar_of org.jetbrains.kotlin kotlin-reflect "$KVER")" || exit 77
DAEMON="$(jar_of org.jetbrains.kotlin kotlin-daemon-embeddable "$KVER")" || exit 77
TROVE="$(jar_of org.jetbrains.intellij.deps trove4j)" || exit 77
ANNOT="$(jar_of org.jetbrains annotations)" || exit 77
COROUTINES="$(jar_of org.jetbrains.kotlinx kotlinx-coroutines-core-jvm 1.10.2)" || {
    echo "kotlinx-coroutines-core-jvm jar not found" >&2; exit 77; }
JSON_JAR="$(jar_of org.json json 20250517)" || { echo "org.json jar not found in Gradle cache" >&2; exit 77; }

ANDROID_JAR="${ANDROID_JAR:-}"
if [[ -z "$ANDROID_JAR" ]]; then
    # Standard SDK locations first (ANDROID_HOME / ANDROID_SDK_ROOT), then a
    # tsubasa-tools checkout under $HOME.
    for root in "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" "$HOME/tsubasa-tools/android"; do
        [[ -n "$root" && -f "$root/platforms/android-35/android.jar" ]] && { ANDROID_JAR="$root/platforms/android-35/android.jar"; break; }
    done
fi
if [[ -z "$ANDROID_JAR" ]]; then
for candidate in "${ANDROID_HOME:-}"/platforms/android-*/android.jar "${ANDROID_SDK_ROOT:-}"/platforms/android-*/android.jar "$HOME"/tsubasa-tools/android/platforms/android-*/android.jar; do
        [[ -f "$candidate" ]] && { ANDROID_JAR="$candidate"; break; }
    done
fi
[[ -f "$ANDROID_JAR" ]] || { echo "android.jar not found (set ANDROID_JAR)" >&2; exit 77; }
echo "kotlin_compiler=$KVER (from Gradle cache)"

TEST_ROOT="$(mktemp -d /tmp/tsubasa-routing-roundtrip.XXXXXX)"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
WORK="$TEST_ROOT/work"
OUT="$WORK/merged"
mkdir -p "$WORK" "$OUT"

# ---- 1. server side: device -> TOML + real QR PNG -------------------------------
# Sourcing is safe: the deploy script only runs its entrypoint when executed.
# shellcheck disable=SC1090
source "$DEPLOY"

OPT_ROOT="$TEST_ROOT/opt/tsubasa"
TSUBASA_DIR="$OPT_ROOT/tsubasa-stream"
STATE_DIR="$TEST_ROOT/etc/tsubasa-stream"
STATE_FILE="$STATE_DIR/state"
PEERS_FILE="$STATE_DIR/peers.toml"
DEVICE_DIR="$STATE_DIR/devices"
OUT_DIR="$TEST_ROOT/root/tsubasa-stream-configs"
mkdir -p "$DEVICE_DIR"
chmod 700 "$STATE_DIR" "$DEVICE_DIR"
SERVER_HOST="192.0.2.10"   # TEST-NET-1; never a real server
LISTEN_PORT="18447"

create_device "qa-phone"
write_device_outputs "qa-phone" "$OUT_DIR"
TOML="$OUT_DIR/qa-phone.toml"
PNG="$OUT_DIR/qa-phone.png"

# ---- 2. QR decode + independent Python oracle (URI and connection-only TOML) -----
URI="$(zbarimg --raw --quiet "$PNG")"
[[ -n "$URI" ]] || { echo "zbarimg returned no data" >&2; exit 1; }
printf '%s' "$URI" >"$WORK/uri.txt"
echo "qr_decoded_uri_chars=${#URI} toml_bytes=$(stat -c '%s' "$TOML")"

python3 - "$WORK/uri.txt" "$TOML" <<'PY'
import base64
import sys
import tomllib
import zlib

uri = open(sys.argv[1], "rb").read()
toml_bytes = open(sys.argv[2], "rb").read()
prefix = b"tsubasa-stream://enroll/v1/"
assert uri.startswith(prefix), "prefix mismatch"
body = uri[len(prefix):]
assert body and b"=" not in body and b"+" not in body and b"/" not in body, "not unpadded base64url"
raw = base64.urlsafe_b64decode(body + b"=" * (-len(body) % 4))
assert raw[:1] == b"\x78", "not an RFC1950 zlib stream"
assert zlib.decompress(raw) == toml_bytes, "inflated TOML differs from the generated TOML"
doc = tomllib.loads(toml_bytes.decode("utf-8"))
for table in ("route", "names", "apps", "gateway"):
    assert table not in doc, f"server TOML must not contain [{table}]"
for key in ("password", "exits", "active", "transport", "tun-addr", "dns", "fec", "obfs", "streams"):
    assert key in doc, f"server TOML missing connection key {key}"
assert len(doc["password"]) == 64 and all(c in "0123456789abcdef" for c in doc["password"])
assert doc["fec"].get("enabled") is True and doc["obfs"].get("enabled") is True
assert doc["streams"].get("tcp") is True and doc["streams"].get("udp") is False
print(f"PYTHON_ORACLE_OK connection_only toml_bytes={len(toml_bytes)} uri_chars={len(uri)}")
PY

# ---- 3. compile the real decoder + real routing code, run the JVM harness --------
{
    echo "package dev.reihard.tsubasa.stream"
    echo
    grep -m1 '^private const val MAX_SIZE' "$EDITOR" | tr -d '\r'
    echo
    awk '/^internal fun checkProfile\(/{found=1} found{print} found && /^}\r?$/{exit}' "$EDITOR" | tr -d '\r'
} >"$WORK/CheckProfile.kt"
grep -q '^internal fun checkProfile(' "$WORK/CheckProfile.kt" || { echo "could not extract checkProfile" >&2; exit 1; }
grep -q '^}$' "$WORK/CheckProfile.kt" || { echo "checkProfile extraction is incomplete" >&2; exit 1; }

CLASSES="$WORK/classes"
mkdir -p "$CLASSES"
COMPILER_CP="$COMPILER:$STDLIB:$SCRIPT_RT:$REFLECT:$DAEMON:$TROVE:$ANNOT:$COROUTINES"
if ! java -cp "$COMPILER_CP" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
    -nowarn -no-stdlib -jvm-target 17 \
    -classpath "$STDLIB:$REFLECT:$ANDROID_JAR:$JSON_JAR" -d "$CLASSES" \
    "$ENROLL" "$WORK/CheckProfile.kt" "$ROUTE_POLICY" "$MAIN/DirectList.kt" "$ROUTE_STORE" "$HARNESS" \
    >"$WORK/kotlinc.log" 2>&1; then
    echo "Kotlin compilation of the routing harness failed:" >&2
    cat "$WORK/kotlinc.log" >&2
    exit 1
fi

java -cp "$CLASSES:$STDLIB:$JSON_JAR" qa.RoutingHarnessKt "$WORK/uri.txt" "$TOML" "$OUT"

# ---- 4. independent tomllib oracle over the merged documents ---------------------
python3 - "$TOML" "$OUT" <<'PY'
import json
import pathlib
import re
import sys
import tomllib

server = tomllib.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
out = pathlib.Path(sys.argv[2])
password = server["password"]

def load(name):
    text = (out / name).read_text(encoding="utf-8")
    doc = tomllib.loads(text)  # must be valid TOML
    for table in ("route", "names"):
        assert len(re.findall(rf"(?m)^\[{table}\]$", text)) == 1, f"{name}: expected exactly one [{table}]"
        assert not re.search(rf"(?m)^\[{table}\.", text), f"{name}: unexpected [{table}.*] subtable"
    assert "apps" not in doc and "gateway" not in doc, f"{name}: apps/gateway must not be generated"
    for key in ("password", "exits", "active", "transport", "tun-addr", "dns", "fec", "obfs", "streams"):
        assert doc.get(key) == server[key], f"{name}: connection field {key} changed"
    assert password not in json.dumps(doc["route"]) and password not in json.dumps(doc["names"]), \
        f"{name}: password leaked into routing tables"
    return doc

d = load("default.toml")
# CN direct: the App-owned policy bundles the direct domain list and disables the
# core's IP-ownership probe (names.auto), which misclassifies Chinese sites that
# resolve to overseas CDN IPs. Unmatched names go through the tunnel; the core's
# built-in China IP table stays the only IP-level fallback.
assert d["route"] == {"domestic": "cn", "split": "client", "ipv6": "block", "rules": ["list,cn-proxy.txt,proxy", "list,cn-direct.txt,direct"]}, d["route"]
assert d["names"] == {"enabled": True}, d["names"]

g = load("global.toml")
assert g["route"] == {"domestic": "none", "split": "client", "ipv6": "block"}, g["route"]
# Global: no name rules, so the desk is off and every question goes through the tunnel without a probe.
assert g["names"] == {"enabled": False}, g["names"]

c = load("cn.toml")
assert c["route"] == d["route"] and c["names"] == d["names"]

cu = load("cn-user.toml")
assert cu["route"] == {
    "domestic": "cn",
    "split": "client",
    "ipv6": "block",
    "rules": [
        "suffix,corp.internal,direct",
        "list,cn-proxy.txt,proxy",
        "list,cn-direct.txt,direct",
    ],
    "direct": ["10.0.0.0/8"],
}, cu["route"]
assert cu["names"] == {"enabled": True}, cu["names"]

print("PYTHON_TOMLLIB_OK merged docs: default, global, cn, cn-user")
print(f"PYTHON_ORACLE_OK default_route={d['route']} names={d['names']}")
PY

echo "ROUTING_ROUNDTRIP_PASS server connection TOML -> QR -> decoder -> App merge (real Kotlin) -> tomllib"
