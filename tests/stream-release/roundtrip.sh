#!/usr/bin/env bash
# shellcheck disable=SC2034  # globals below are read by the sourced deploy script
# Independent QA cross-check for the Tsubasa stream enrollment QR contract.
#
# Flow (all inside a throwaway temp root; no host service, nft, sysctl or network):
#   deploy-tsubasa-stream.sh create_device / write_device_outputs
#     -> generated TOML + real qrencode PNG
#     -> real zbarimg decode -> URI
#     -> independent Python oracle (prefix, base64url, RFC1950 zlib, byte equality)
#     -> real stream-android EnrollPayload.decode compiled for the JVM by this script
#     -> decoded TOML bytes must equal the generated TOML byte-for-byte
#     -> padded form accepted, tampered form rejected with a fixed message
#
# Run as root in Linux/WSL:
#   sudo bash tests/stream-release/roundtrip.sh
#
# Requires: bash, python3, qrencode, zbarimg, java (JAVA_HOME honored) and a warm
# Gradle module cache containing the Kotlin compiler (GRADLE_CACHE overrides the
# search path). No network access is needed.
set -euo pipefail
umask 077

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
DEPLOY="$REPO/server/deploy-tsubasa-stream.sh"
DECODER="$REPO/stream-android/app/src/main/java/dev/reihard/tsubasa/stream/enroll/EnrollPayload.kt"
EDITOR="$REPO/stream-android/app/src/main/java/dev/reihard/tsubasa/stream/ProfileEditor.kt"
ROUTE_POLICY="$REPO/stream-android/app/src/main/java/dev/reihard/tsubasa/stream/RoutePolicy.kt"
DIRECT_LIST="$REPO/stream-android/app/src/main/java/dev/reihard/tsubasa/stream/DirectList.kt"
HARNESS="$HERE/DecodeHarness.kt"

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
# Kotlin 2.2's embeddable compiler uses coroutines internally.
COROUTINES="$(jar_of org.jetbrains.kotlinx kotlinx-coroutines-core-jvm 1.10.2)" || {
    echo "kotlinx-coroutines-core-jvm jar not found" >&2; exit 77; }
echo "kotlin_compiler=$KVER (from Gradle cache)"

TEST_ROOT="$(mktemp -d /tmp/tsubasa-stream-roundtrip.XXXXXX)"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
WORK="$TEST_ROOT/work"
mkdir -p "$WORK"

# ---- 1. server side: generate a device, TOML and a real QR PNG ------------------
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
echo "toml_mode=$(stat -c '%a' "$TOML") png_mode=$(stat -c '%a' "$PNG") out_dir_mode=$(stat -c '%a' "$OUT_DIR")"

# ---- 2. real QR decode: PNG -> URI (never printed) -------------------------------
URI="$(zbarimg --raw --quiet "$PNG")"
[[ -n "$URI" ]] || { echo "zbarimg returned no data" >&2; exit 1; }
printf '%s' "$URI" >"$WORK/uri.txt"
echo "qr_decoded_uri_chars=${#URI}"

# ---- 3. independent Python oracle: the QR bytes are the canonical enrollment URI --
python3 - "$WORK/uri.txt" "$TOML" <<'PY'
import base64
import sys
import zlib

uri = open(sys.argv[1], "rb").read()
toml = open(sys.argv[2], "rb").read()
prefix = b"tsubasa-stream://enroll/v1/"
assert uri.startswith(prefix), "prefix mismatch"
body = uri[len(prefix):]
assert body, "empty body"
assert b"=" not in body and b"+" not in body and b"/" not in body, "not unpadded base64url"
raw = base64.urlsafe_b64decode(body + b"=" * (-len(body) % 4))
assert raw[:1] == b"\x78", "not an RFC1950 zlib stream (first byte 0x78)"
out = zlib.decompress(raw)
assert out == toml, "inflated TOML differs from the generated TOML"
canonical = prefix + base64.urlsafe_b64encode(zlib.compress(toml, 9)).rstrip(b"=")
assert uri == canonical, "QR content is not the canonical encoding of the TOML"
print(f"PYTHON_ORACLE_OK toml_bytes={len(toml)} uri_chars={len(uri)} zlib_first=0x{raw[0]:02x}")
PY

# ---- 4. Android decoder: real EnrollPayload.kt + verbatim checkProfile -----------
{
    echo "package dev.reihard.tsubasa.stream"
    echo
    # checkProfile uses this file-level constant from ProfileEditor.kt.
    grep -m1 '^private const val MAX_SIZE' "$EDITOR" | tr -d '\r'
    echo
    # checkProfile is a pure function inside ProfileEditor.kt (which also imports
    # Android/Compose classes). Copy it verbatim so the decoder sees the real check.
    # The repo may be checked out with CRLF; normalize line endings for the compiler.
    awk '/^internal fun checkProfile\(/{found=1} found{print} found && /^}\r?$/{exit}' "$EDITOR" | tr -d '\r'
} >"$WORK/CheckProfile.kt"
grep -q '^internal fun checkProfile(' "$WORK/CheckProfile.kt" || { echo "could not extract checkProfile" >&2; exit 1; }
grep -q '^}$' "$WORK/CheckProfile.kt" || { echo "checkProfile extraction is incomplete" >&2; exit 1; }

CLASSES="$WORK/classes"
mkdir -p "$CLASSES"
COMPILER_CP="$COMPILER:$STDLIB:$SCRIPT_RT:$REFLECT:$DAEMON:$TROVE:$ANNOT:$COROUTINES"
if ! java -cp "$COMPILER_CP" org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
    -nowarn -no-stdlib -jvm-target 17 -classpath "$STDLIB:$REFLECT" -d "$CLASSES" \
    "$DECODER" "$ROUTE_POLICY" "$DIRECT_LIST" "$WORK/CheckProfile.kt" "$HARNESS" >"$WORK/kotlinc.log" 2>&1; then
    echo "Kotlin compilation of the decoder harness failed:" >&2
    cat "$WORK/kotlinc.log" >&2
    exit 1
fi

java -cp "$CLASSES:$STDLIB" qa.DecodeHarnessKt "$WORK/uri.txt" "$TOML"

echo "ROUNDTRIP_PASS server QR -> zbarimg -> EnrollPayload.decode == TOML (byte-exact)"
