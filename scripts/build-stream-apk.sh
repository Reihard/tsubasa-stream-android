#!/usr/bin/env bash
# Build the Tsubasa stream-mode Android APK(s) from the authoritative
# stream-android/ tree. Intended to run under WSL/Linux (bash + JDK 17).
#
#   bash scripts/build-stream-apk.sh                 # debug + unit tests + lint
#   bash scripts/build-stream-apk.sh --all           # debug + release (unsigned without secrets)
#   bash scripts/build-stream-apk.sh --release       # release only
#   bash scripts/build-stream-apk.sh --rebuild-core  # rebuild the Go AAR from pinned upstream first
#
# The repository tree is never modified: sources are copied to a private work
# directory, built there, and only APKs plus build metadata are written back to
# artifacts/stream-android/. Signing material is read from the environment and
# is never written into the repository.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/stream-android"
ART="$ROOT/artifacts/stream-android"

CORE_TAG="v313.05"
BASELINE_COMMIT="1073ee991c71ded6b790dd7a3aab9251f253a1c9"
UPSTREAM_COMMIT="ae31ce7755e535a6d773ce695a1a6fff30d68308"
UPSTREAM_REPO="https://github.com/AFK-in-RL/yamabiko.git"
NDK_VERSION="28.2.13676358"
# Pinned Android build-tools (versions.lock: build_tools = "35.0.0"). aapt2,
# apksigner and zipalign are used for the APK read-back assertions below.
BUILD_TOOLS_VERSION="35.0.0"
# Release signing certificate fingerprint pinned by versions.lock and
# versions.lock [signing]. A locally signed release with any other certificate
# fails verification instead of being reported as a release artifact.
RELEASE_CERT_SHA256="03:BF:57:14:D7:19:8F:C5:DF:5B:11:26:2B:FF:E6:51:B3:31:2F:C8:74:07:F5:B4:C6:4A:A3:76:F6:FF:BD:02"

VARIANT=""
BUILD_NUMBER="${BUILD_NUMBER:-100000}"
SKIP_TESTS=0
REBUILD_CORE=0

usage() {
    cat <<'EOF'
Usage: bash scripts/build-stream-apk.sh [options]

Options:
  --debug                 Build the debug APK (default).
  --release               Build the release APK (signed only if signing env is complete,
                          otherwise unsigned; the script reports which).
  --all                   Build debug and release.
  --build-number N        Android versionCode / versionName suffix (default $BUILD_NUMBER or 100000).
  --skip-tests            Do not run unit tests, lint or assembleDebugAndroidTest.
  --rebuild-core          Rebuild app/libs/yamabiko.aar from pinned Yamabiko upstream
                          (commit ae31ce77...; uses $YAMABIKO_UPSTREAM, else
                          stream-android/.upstream/yamabiko if present, else clones the
                          pinned commit into the build cache).
  -h, --help              Show this help.

Environment:
  JAVA_HOME, ANDROID_HOME (or ANDROID_SDK_ROOT), ANDROID_NDK_HOME
  ANDROID_HOME/build-tools/35.0.0 must contain aapt2, apksigner and zipalign.
  BUILD_NUMBER            Default versionCode when --build-number is not given.
  YAMABIKO_UPSTREAM       Upstream checkout used by --rebuild-core.
  TSUBASA_STREAM_BUILD_DIR  Cache/work root (default $HOME/.cache/tsubasa-stream-android).
  KEEP_WORK=1             Keep the temporary build directory after a successful run.
  TSUBASA_STREAM_KEYSTORE, TSUBASA_STREAM_KEYSTORE_PASSWORD,
  TSUBASA_STREAM_KEY_ALIAS, TSUBASA_STREAM_KEY_PASSWORD  (optional; release signing)
  TSUBASA_STREAM_KEYSTORE_BASE64  (optional alternative to TSUBASA_STREAM_KEYSTORE; decoded
                                   into a private temporary file and removed afterwards;
                                   never passed to tests/lint)

Outputs: artifacts/stream-android/tsubasa-stream-v313.05-<code>-arm64-{debug,release,release-unsigned}.apk,
         SHA256SUMS, build-info.json, build-info.md

Every APK is read back with build-tools 35.0.0 (aapt2/apksigner/zipalign): package,
versionCode/versionName, SDK range, arm64-only native libs, manifest
debuggable/allowBackup/fullBackupContent flags, license assets, zipalign and
signature state must match. A signed release must carry the pinned release
certificate fingerprint; otherwise the build fails.
EOF
}

die() { echo "error: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug) VARIANT="debug"; shift ;;
        --release) VARIANT="release"; shift ;;
        --all) VARIANT="all"; shift ;;
        --build-number)
            [[ $# -ge 2 ]] || die "--build-number needs a value"
            BUILD_NUMBER="$2"; shift 2 ;;
        --build-number=*) BUILD_NUMBER="${1#*=}"; shift ;;
        --skip-tests) SKIP_TESTS=1; shift ;;
        --rebuild-core) REBUILD_CORE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown argument: $1" ;;
    esac
done
VARIANT="${VARIANT:-debug}"
[[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]] || die "build number must be a positive integer: $BUILD_NUMBER"
(( BUILD_NUMBER >= 1 && BUILD_NUMBER <= 2100000000 )) || die "build number is outside the Android versionCode range"
[[ -d "$SRC/app" ]] || die "stream-android/ source tree not found at $SRC"
[[ -f "$SRC/app/libs/yamabiko.aar" ]] || die "missing vendored core AAR: $SRC/app/libs/yamabiko.aar"

# --- Toolchain (no machine-specific paths hard-coded; local WSL defaults only) ---
if [[ -z "${JAVA_HOME:-}" && -d "$HOME/tsubasa-tools/jdk17" ]]; then
    export JAVA_HOME="$HOME/tsubasa-tools/jdk17"
fi
if [[ -z "${ANDROID_HOME:-}" ]]; then
    if [[ -n "${ANDROID_SDK_ROOT:-}" ]]; then
        export ANDROID_HOME="$ANDROID_SDK_ROOT"
    elif [[ -d "$HOME/tsubasa-tools/android" ]]; then
        export ANDROID_HOME="$HOME/tsubasa-tools/android"
    fi
fi
if [[ -z "${ANDROID_NDK_HOME:-}" && -n "${ANDROID_HOME:-}" && -d "$ANDROID_HOME/ndk/$NDK_VERSION" ]]; then
    export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/$NDK_VERSION"
fi
if [[ -z "${GOROOT:-}" && -d "$HOME/tsubasa-tools/go" ]]; then
    export GOROOT="$HOME/tsubasa-tools/go"
fi
[[ -n "${JAVA_HOME:-}" && -x "$JAVA_HOME/bin/java" ]] || die "JAVA_HOME must point to JDK 17 (set JAVA_HOME)"
[[ -n "${ANDROID_HOME:-}" && -d "$ANDROID_HOME" ]] || die "ANDROID_HOME must point to the Android SDK"
BUILD_TOOLS="$ANDROID_HOME/build-tools/$BUILD_TOOLS_VERSION"
for tool in aapt2 apksigner zipalign; do
    [[ -x "$BUILD_TOOLS/$tool" ]] || \
        die "missing Android build-tools $BUILD_TOOLS_VERSION tool $BUILD_TOOLS/$tool (install 'build-tools;$BUILD_TOOLS_VERSION')"
done
PATH="$JAVA_HOME/bin:$PATH"
PATH="$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools:$PATH"
if [[ -n "${GOROOT:-}" && -d "$GOROOT/bin" ]]; then PATH="$GOROOT/bin:$PATH"; fi
PATH="$HOME/tsubasa-tools/bin:$PATH"
export PATH
export GOWORK=off
export GOTOOLCHAIN="${GOTOOLCHAIN:-auto}"

JAVA_VERSION="$(java -version 2>&1 | head -n 1)"
case "$JAVA_VERSION" in
    *'"17.'*|*' 17.'*) ;;
    *) echo "warning: expected JDK 17, found: $JAVA_VERSION" >&2 ;;
esac
GO_VERSION="$(go version 2>/dev/null || true)"
if (( REBUILD_CORE )) && [[ -z "$GO_VERSION" ]]; then
    die "--rebuild-core needs Go on PATH (or GOROOT=$HOME/tsubasa-tools/go)"
fi

# --- Work directory (source tree stays authoritative and untouched) ---
BUILD_ROOT="${TSUBASA_STREAM_BUILD_DIR:-$HOME/.cache/tsubasa-stream-android}"
WORK="$BUILD_ROOT/work"
LOG_DIR="$BUILD_ROOT/logs"
mkdir -p "$LOG_DIR" "$ART"
LOG="$LOG_DIR/build-$(date -u +%Y%m%dT%H%M%SZ)-$$.log"
exec > >(tee -a "$LOG") 2>&1
KEY_DIR=""
cleanup() {
    local rc=$?
    if [[ -n "$KEY_DIR" && -d "$KEY_DIR" ]]; then rm -rf "$KEY_DIR"; fi
    if (( rc == 0 )); then
        if [[ "${KEEP_WORK:-0}" != "1" ]]; then rm -rf "$WORK"; fi
    else
        echo "Build failed (exit $rc). Work directory kept for inspection: $WORK" >&2
        echo "Log: $LOG" >&2
    fi
}
trap cleanup EXIT

echo "== Tsubasa stream APK build =="
echo "repo: $ROOT"
echo "variant: $VARIANT  buildNumber: $BUILD_NUMBER  core: $CORE_TAG"
echo "log: $LOG"
echo "java: $JAVA_VERSION"
if [[ -n "$GO_VERSION" ]]; then echo "go: $GO_VERSION"; fi
echo "ANDROID_HOME: $ANDROID_HOME"
if [[ -n "${ANDROID_NDK_HOME:-}" ]]; then echo "ANDROID_NDK_HOME: $ANDROID_NDK_HOME"; fi

rm -rf "$WORK"
mkdir -p "$WORK"
# Copy tracked + vendored inputs, but never VCS data, prior build output or local config.
tar -C "$SRC" \
    --exclude='./.git' --exclude='./.gradle' --exclude='./.kotlin' --exclude='./.upstream' \
    --exclude='build' --exclude='./app/libs/emulator-enabled' --exclude='./local.properties' \
    -cf - . | tar -C "$WORK" -xf -
if [[ -n "${ANDROID_HOME:-}" ]]; then
    printf 'sdk.dir=%s\n' "$ANDROID_HOME" > "$WORK/local.properties"
fi

# --- Optional: rebuild the Go core from the pinned upstream commit ---
CORE_SOURCE="vendored"
if (( REBUILD_CORE )); then
    upstream="${YAMABIKO_UPSTREAM:-}"
    if [[ -z "$upstream" ]]; then
        if [[ -d "$SRC/.upstream/yamabiko" ]]; then
            upstream="$SRC/.upstream/yamabiko"
        else
            upstream="$BUILD_ROOT/upstream-yamabiko"
        fi
    fi
    if [[ ! -f "$upstream/go.mod" ]]; then
        if [[ -d "$upstream" && -n "$(ls -A "$upstream" 2>/dev/null || true)" ]]; then
            die "YAMABIKO_UPSTREAM=$upstream is not a Yamabiko checkout"
        fi
        echo "== Cloning pinned Yamabiko $UPSTREAM_COMMIT =="
        mkdir -p "$upstream"
        git -C "$upstream" init -q
        git -C "$upstream" remote add origin "$UPSTREAM_REPO" 2>/dev/null || true
        git -C "$upstream" fetch --depth=1 origin "$UPSTREAM_COMMIT"
        git -C "$upstream" checkout -q FETCH_HEAD
    fi
    actual_upstream="$(git -C "$upstream" rev-parse HEAD 2>/dev/null || true)"
    [[ "$actual_upstream" == "$UPSTREAM_COMMIT" ]] || \
        die "YAMABIKO_UPSTREAM ($upstream) is '${actual_upstream:-not a git checkout}', expected pinned $UPSTREAM_COMMIT"
    echo "== Rebuilding core AAR from $upstream =="
    ( cd "$WORK" && bash scripts/build-core.sh "$upstream" "$CORE_TAG" )
    CORE_SOURCE="rebuilt"
fi
[[ -f "$WORK/app/libs/yamabiko.aar" ]] || die "core AAR missing after preparation"
[[ "$(cat "$WORK/app/libs/core-version.txt")" == "$CORE_TAG" ]] || \
    die "core-version.txt does not match $CORE_TAG"
AAR_SHA="$(sha256sum "$WORK/app/libs/yamabiko.aar" | awk '{print $1}')"
echo "core AAR: source=$CORE_SOURCE sha256=$AAR_SHA"
if [[ "$CORE_SOURCE" == "vendored" ]]; then
    # The vendored AAR must be the one versions.lock pins. Without this check a
    # stale AAR (e.g. the previous upstream) would be packed into an APK whose
    # versionName/BuildConfig already name the new core. A "PENDING_*" pin means
    # the lock was bumped but the AAR has not been rebuilt yet: refuse to build.
    LOCK_AAR_SHA="$(python3 - "$ROOT/versions.lock" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    print(tomllib.load(f)["core"]["vendored_aar_sha256"])
PY
)"
    case "$LOCK_AAR_SHA" in
        PENDING_*) die "versions.lock core.vendored_aar_sha256 is '$LOCK_AAR_SHA': rebuild the AAR from $CORE_TAG and backfill the lock before building" ;;
    esac
    [[ "$AAR_SHA" == "$LOCK_AAR_SHA" ]] || \
        die "app/libs/yamabiko.aar sha256=$AAR_SHA does not match versions.lock core.vendored_aar_sha256=$LOCK_AAR_SHA (rebuild with --rebuild-core and update the lock, or restore the pinned AAR)"
fi

# --- Signing environment (keystore stays outside the repository) ---
# Copy signing inputs into shell variables and remove them from the process
# environment immediately: test/lint workers and unrelated child processes must
# never inherit keystore material. The signed release build is a separate
# Gradle invocation below that receives the variables only for that command.
SIGNING_KEYSTORE="${TSUBASA_STREAM_KEYSTORE:-}"
SIGNING_STORE_PASSWORD="${TSUBASA_STREAM_KEYSTORE_PASSWORD:-}"
SIGNING_KEY_ALIAS="${TSUBASA_STREAM_KEY_ALIAS:-}"
SIGNING_KEY_PASSWORD="${TSUBASA_STREAM_KEY_PASSWORD:-}"
SIGNING_KEYSTORE_BASE64="${TSUBASA_STREAM_KEYSTORE_BASE64:-}"
unset TSUBASA_STREAM_KEYSTORE TSUBASA_STREAM_KEYSTORE_PASSWORD TSUBASA_STREAM_KEY_ALIAS \
    TSUBASA_STREAM_KEY_PASSWORD TSUBASA_STREAM_KEYSTORE_BASE64

SIGNING_SET=0
if [[ -n "$SIGNING_KEYSTORE" || -n "$SIGNING_KEYSTORE_BASE64" ]]; then
    SIGNING_SET=$((SIGNING_SET + 1))
fi
for value in "$SIGNING_STORE_PASSWORD" "$SIGNING_KEY_ALIAS"; do
    if [[ -n "$value" ]]; then SIGNING_SET=$((SIGNING_SET + 1)); fi
done
if (( SIGNING_SET == 3 )); then
    SIGNING_COMPLETE=1
elif (( SIGNING_SET == 0 )); then
    SIGNING_COMPLETE=0
else
    die "incomplete release signing environment: set TSUBASA_STREAM_KEYSTORE (or TSUBASA_STREAM_KEYSTORE_BASE64), TSUBASA_STREAM_KEYSTORE_PASSWORD and TSUBASA_STREAM_KEY_ALIAS together (TSUBASA_STREAM_KEY_PASSWORD defaults to the store password), or unset all of them for an unsigned release"
fi
SIGNING_FROM_BASE64=0
if (( SIGNING_COMPLETE )); then
    if [[ -n "$SIGNING_KEYSTORE" ]]; then
        [[ -f "$SIGNING_KEYSTORE" ]] || die "TSUBASA_STREAM_KEYSTORE does not point to a readable file"
    else
        SIGNING_FROM_BASE64=1
    fi
fi

# --- Gradle phase 1: tests/lint/instrumentation compile and unsigned or debug
# APKs. No signing material is present in the environment of this invocation.
WANT_DEBUG=0
WANT_RELEASE=0
case "$VARIANT" in
    debug) WANT_DEBUG=1 ;;
    release) WANT_RELEASE=1 ;;
    all) WANT_DEBUG=1; WANT_RELEASE=1 ;;
    *) die "invalid variant: $VARIANT" ;;
esac
GRADLE_ARGS=(--no-daemon --console=plain "-PcoreVersion=$CORE_TAG" "-PbuildNumber=$BUILD_NUMBER")
PHASE1=()
if (( SKIP_TESTS == 0 )); then
    PHASE1+=(":app:testDebugUnitTest" ":app:lintDebug" ":app:assembleDebugAndroidTest")
fi
if (( WANT_DEBUG )); then PHASE1+=(":app:assembleDebug"); fi
SIGNED_RELEASE_BUILD=0
if (( WANT_RELEASE )); then
    if (( SIGNING_COMPLETE )); then
        SIGNED_RELEASE_BUILD=1
    else
        PHASE1+=(":app:assembleRelease")
    fi
fi
if (( ${#PHASE1[@]} > 0 )); then
    echo "== Gradle (no signing environment): ${PHASE1[*]} =="
    ( cd "$WORK" && bash gradlew "${GRADLE_ARGS[@]}" "${PHASE1[@]}" )
fi

# --- Gradle phase 2: signed release only. The keystore is decoded just before
# this build (never before tests/lint) into a private 0700 directory; the base64
# value is not exported to Gradle and is dropped from this shell afterwards.
if (( SIGNED_RELEASE_BUILD )); then
    if (( SIGNING_FROM_BASE64 )); then
        KEY_PARENT="${XDG_RUNTIME_DIR:-$BUILD_ROOT}"
        if [[ ! -d "$KEY_PARENT" || ! -w "$KEY_PARENT" ]]; then KEY_PARENT="$BUILD_ROOT"; fi
        KEY_DIR="$(mktemp -d "$KEY_PARENT/tsubasa-keystore.XXXXXX")"
        chmod 700 "$KEY_DIR"
        if ! ( umask 077; printf '%s' "$SIGNING_KEYSTORE_BASE64" | base64 -d > "$KEY_DIR/release.keystore" ); then
            die "TSUBASA_STREAM_KEYSTORE_BASE64 is not valid base64"
        fi
        [[ -s "$KEY_DIR/release.keystore" ]] || die "decoded keystore is empty"
        chmod 600 "$KEY_DIR/release.keystore"
        SIGNING_KEYSTORE="$KEY_DIR/release.keystore"
    fi
    unset SIGNING_KEYSTORE_BASE64
    echo "== Gradle (signed release): :app:assembleRelease =="
    ( cd "$WORK" && \
        TSUBASA_STREAM_KEYSTORE="$SIGNING_KEYSTORE" \
        TSUBASA_STREAM_KEYSTORE_PASSWORD="$SIGNING_STORE_PASSWORD" \
        TSUBASA_STREAM_KEY_ALIAS="$SIGNING_KEY_ALIAS" \
        TSUBASA_STREAM_KEY_PASSWORD="${SIGNING_KEY_PASSWORD:-$SIGNING_STORE_PASSWORD}" \
        bash gradlew "${GRADLE_ARGS[@]}" :app:assembleRelease )
fi

# --- Collect APKs under stable names. Only the variant/file pairs are passed
# to the metadata step; every reported field is read back from the APK there.
CODE="$BUILD_NUMBER"
BASE="tsubasa-stream-v${CORE_TAG#v}-$CODE-arm64"
DEBUG_SRC="$WORK/app/build/outputs/apk/debug/app-debug.apk"
RELEASE_DIR="$WORK/app/build/outputs/apk/release"
SPECS=""
APK_FILES=()
if (( WANT_DEBUG )); then
    [[ -f "$DEBUG_SRC" ]] || die "missing debug APK: $DEBUG_SRC"
    rm -f "$ART/$BASE-debug.apk"
    install -m 0644 "$DEBUG_SRC" "$ART/$BASE-debug.apk"
    APK_FILES+=("$BASE-debug.apk")
    SPECS+="debug|$BASE-debug.apk"$'\n'
fi
if (( WANT_RELEASE )); then
    rm -f "$ART/$BASE-release.apk" "$ART/$BASE-release-unsigned.apk"
    if (( SIGNED_RELEASE_BUILD )); then
        [[ -f "$RELEASE_DIR/app-release.apk" ]] || die "missing signed release APK (check signing environment)"
        install -m 0644 "$RELEASE_DIR/app-release.apk" "$ART/$BASE-release.apk"
        APK_FILES+=("$BASE-release.apk")
        SPECS+="release|$BASE-release.apk"$'\n'
    else
        [[ -f "$RELEASE_DIR/app-release-unsigned.apk" ]] || die "missing unsigned release APK"
        install -m 0644 "$RELEASE_DIR/app-release-unsigned.apk" "$ART/$BASE-release-unsigned.apk"
        APK_FILES+=("$BASE-release-unsigned.apk")
        SPECS+="release|$BASE-release-unsigned.apk"$'\n'
        echo "note: release APK is UNSIGNED (no TSUBASA_STREAM_* signing environment); sign it before distribution." >&2
    fi
fi
[[ ${#APK_FILES[@]} -gt 0 ]] || die "no APK was produced"

# --- Read back every APK with pinned build-tools 35.0.0, assert identity and
# derive build-info from the APK itself (aapt2/apksigner/zipalign), then write
# SHA256SUMS / build-info.json / build-info.md.
export BI_ART_DIR="$ART" BI_WORK_DIR="$WORK" BI_VARIANT="$VARIANT" BI_BUILD_NUMBER="$CODE" \
    BI_VERSION_NAME="${CORE_TAG#v}-$CODE" BI_CORE_TAG="$CORE_TAG" BI_CORE_SOURCE="$CORE_SOURCE" \
    BI_AAR_SHA="$AAR_SHA" BI_UPSTREAM_COMMIT="$UPSTREAM_COMMIT" BI_BASELINE_COMMIT="$BASELINE_COMMIT" \
    BI_JAVA_VERSION="$JAVA_VERSION" BI_GO_VERSION="$GO_VERSION" BI_NDK_VERSION="${ANDROID_NDK_HOME:-}" \
    BI_SKIP_TESTS="$SKIP_TESTS" BI_SPECS="$SPECS" BI_SIGNED="$SIGNING_COMPLETE" BI_LOG="$LOG" \
    BI_BUILD_TOOLS="$BUILD_TOOLS" BI_BUILD_TOOLS_VERSION="$BUILD_TOOLS_VERSION" \
    BI_RELEASE_CERT_SHA256="$RELEASE_CERT_SHA256"
python3 - <<'PY'
import datetime, glob, hashlib, json, os, re, subprocess, zipfile, xml.etree.ElementTree as ET

art = os.environ["BI_ART_DIR"]
work = os.environ["BI_WORK_DIR"]
build_tools = os.environ["BI_BUILD_TOOLS"]
build_tools_version = os.environ["BI_BUILD_TOOLS_VERSION"]
aapt2 = os.path.join(build_tools, "aapt2")
apksigner = os.path.join(build_tools, "apksigner")
zipalign = os.path.join(build_tools, "zipalign")
specs = [line.split("|") for line in os.environ["BI_SPECS"].splitlines() if line.strip()]
release_cert = os.environ["BI_RELEASE_CERT_SHA256"]
build_number = int(os.environ["BI_BUILD_NUMBER"])
version_name = os.environ["BI_VERSION_NAME"]
signed_release_expected = os.environ["BI_SIGNED"] == "1"

def fail(message):
    raise SystemExit("APK verification failed: " + message)

def run_tool(cmd):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def colon_hex(digest):
    d = digest.strip().replace(":", "").lower()
    return ":".join(d[i:i + 2].upper() for i in range(0, len(d), 2))

def manifest_attr(tree, name):
    m = re.search(rf":{re.escape(name)}\(0x[0-9a-f]+\)=([^\n]+)", tree)
    return m.group(1).strip() if m else None

def bool_attr(tree, name):
    v = manifest_attr(tree, name)
    if v is None:
        return None
    if v == "true":
        return True
    if v == "false":
        return False
    fail(f"unexpected {name} value in AndroidManifest.xml: {v!r}")

def verify_apk(variant, file):
    path = os.path.join(art, file)
    if not os.path.isfile(path):
        fail(f"missing artifact {file}")
    expected_package = "dev.reihard.tsubasa.stream.debug" if variant == "debug" else "dev.reihard.tsubasa.stream"
    expected_debuggable = variant == "debug"
    expected_signed = True if variant == "debug" else signed_release_expected
    assertions = []

    # aapt2 badging: package, versions, SDK range, ABI
    r = run_tool([aapt2, "dump", "badging", path])
    if r.returncode != 0:
        fail(f"aapt2 dump badging failed for {file}: {r.stdout[-500:]}")
    badging = r.stdout
    m = re.search(r"^package: name='([^']+)' versionCode='([^']+)' versionName='([^']+)'", badging, re.M)
    if not m:
        fail(f"cannot parse package identity from {file}")
    package, version_code, version_name_actual = m.group(1), int(m.group(2)), m.group(3)
    if package != expected_package:
        fail(f"{file}: package {package!r} != expected {expected_package!r}")
    if version_code != build_number:
        fail(f"{file}: versionCode {version_code} != expected {build_number}")
    if version_name_actual != version_name:
        fail(f"{file}: versionName {version_name_actual!r} != expected {version_name!r}")
    for key, expected in (("minSdkVersion", "26"), ("targetSdkVersion", "35")):
        mm = re.search(rf"^{key}:'([^']+)'", badging, re.M)
        if not mm or mm.group(1) != expected:
            fail(f"{file}: {key} is {mm.group(1) if mm else None!r}, expected {expected!r}")
    native = re.search(r"^native-code:(.*)$", badging, re.M)
    abis = re.findall(r"'([^']+)'", native.group(1)) if native else []
    if abis != ["arm64-v8a"]:
        fail(f"{file}: native-code {abis} != ['arm64-v8a']")
    assertions.append("aapt2 badging: package, versionCode, versionName, minSdk 26, targetSdk 35, arm64-v8a only")

    # aapt2 xmltree: manifest security flags
    r = run_tool([aapt2, "dump", "xmltree", "--file", "AndroidManifest.xml", path])
    if r.returncode != 0:
        fail(f"aapt2 dump xmltree failed for {file}: {r.stdout[-500:]}")
    tree = r.stdout
    debuggable = bool_attr(tree, "debuggable")
    if expected_debuggable:
        if debuggable is not True:
            fail(f"{file}: debuggable={debuggable}, expected true for the debug variant")
    elif debuggable not in (None, False):
        fail(f"{file}: release manifest has debuggable=true")
    allow_backup = bool_attr(tree, "allowBackup")
    if allow_backup is not False:
        fail(f"{file}: allowBackup={allow_backup}, expected false")
    full_backup = bool_attr(tree, "fullBackupContent")
    if full_backup is not False:
        fail(f"{file}: fullBackupContent={full_backup}, expected false")
    assertions.append("manifest: debuggable matches variant, allowBackup=false, fullBackupContent=false")

    # zip: native libs, core binding, license assets
    with zipfile.ZipFile(path) as apk:
        names = set(apk.namelist())
        libs = sorted(n for n in names if n.startswith("lib/"))
        if not libs or any(not n.startswith("lib/arm64-v8a/") for n in libs):
            fail(f"{file}: unexpected native libraries: {libs}")
        if "lib/arm64-v8a/libgojni.so" not in names:
            fail(f"{file}: lib/arm64-v8a/libgojni.so missing")
        with zipfile.ZipFile(os.path.join(work, "app/libs/yamabiko.aar")) as aar:
            expected_so = aar.read("jni/arm64-v8a/libgojni.so")
        if apk.read("lib/arm64-v8a/libgojni.so") != expected_so:
            fail(f"{file}: libgojni.so differs from the core AAR used for this build")
        required = {
            "assets/LICENSE": os.path.join(work, "LICENSE"),
            "assets/NOTICE": os.path.join(work, "NOTICE"),
            "assets/third_party/tsubasa/LICENSE": os.path.join(work, "third_party/tsubasa/LICENSE"),
            "assets/third_party/tsubasa/NOTICE": os.path.join(work, "third_party/tsubasa/NOTICE"),
        }
        deps_dir = os.path.join(work, "app/libs/licenses")
        for dep in sorted(os.listdir(deps_dir)):
            required[f"assets/dependencies/{dep}"] = os.path.join(deps_dir, dep)
        for asset, source in required.items():
            if asset not in names:
                fail(f"{file}: missing license asset {asset}")
            with open(source, "rb") as f:
                if apk.read(asset) != f.read():
                    fail(f"{file}: license asset {asset} differs from {source}")
        # Explicitly require the Maven license bundle and its key texts, not
        # just "whatever happens to be in app/libs/licenses/".
        required_names = [
            "Go.txt", "Apache-2.0.txt", "MavenDependencies-LICENSE", "libyuv-LICENSE",
            "com.google.zxing_core-LICENSE",
            "androidx.camera_camera-core-LICENSE", "androidx.camera_camera-camera2-LICENSE",
            "androidx.camera_camera-lifecycle-LICENSE", "androidx.camera_camera-view-LICENSE",
            "androidx.camera_camera-video-LICENSE",
        ]
        for name in required_names:
            asset = f"assets/dependencies/{name}"
            if asset not in names:
                fail(f"{file}: required license asset {asset} missing")
            if len(apk.read(asset)) < 500:
                fail(f"{file}: required license asset {asset} is unexpectedly small")
        summary = apk.read("assets/dependencies/MavenDependencies-LICENSE").decode("utf-8")
        for needle in (
            "Apache License, Version 2.0",
            "androidx.camera:camera-core:1.4.2",
            "androidx.camera:camera-camera2:1.4.2",
            "androidx.camera:camera-lifecycle:1.4.2",
            "androidx.camera:camera-view:1.4.2",
            "androidx.camera:camera-video:1.4.2",
            "com.google.zxing:core:3.5.4",
            "androidx.activity:activity:1.10.1",
            "androidx.compose.ui:ui:1.8.2",
            "androidx.compose.material3:material3-android:1.3.2",
            "androidx.core:core-ktx:1.16.0",
            "org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2",
            "org.jetbrains.kotlin:kotlin-stdlib:2.2.21",
        ):
            if needle not in summary:
                fail(f"{file}: MavenDependencies-LICENSE is missing {needle!r}")
        module_count = len(re.findall(r"^[a-z0-9_.-]+:[a-z0-9_.-]+:[^ ]+ — ", summary, re.M))
        if module_count < 100:
            fail(f"{file}: MavenDependencies-LICENSE lists only {module_count} runtime modules")
        assertions.append(f"zip: only arm64-v8a native libs, libgojni.so matches the core AAR, {len(required)} license assets match build inputs, Maven summary lists {module_count} runtime modules")

    # zipalign with the pinned build-tools
    r = run_tool([zipalign, "-c", "-P", "16", "4", path])
    if r.returncode != 0:
        fail(f"{file}: zipalign check failed: {r.stdout[-500:]}")
    assertions.append("zipalign -c -P 16 4")

    # apksigner: signed state is derived from the APK, not from build inputs
    r = run_tool([apksigner, "verify", "--verbose", "--print-certs", path])
    actual_signed = r.returncode == 0
    if actual_signed != expected_signed:
        fail(f"{file}: apksigner rc={r.returncode}, signed={actual_signed}, expected signed={expected_signed}: {r.stdout[-500:]}")
    certificate_sha256 = None
    certificate_dn = None
    signature_schemes = None
    signing = "unsigned"
    if actual_signed:
        signers = re.findall(r"^Number of signers: (\d+)", r.stdout, re.M)
        if not signers or int(signers[0]) != 1:
            fail(f"{file}: expected exactly one signer, got {signers}")
        cert = re.search(r"^Signer #1 certificate SHA-256 digest: ([0-9a-fA-F:]+)", r.stdout, re.M)
        dn = re.search(r"^Signer #1 certificate DN: (.+)$", r.stdout, re.M)
        if not cert or not dn:
            fail(f"{file}: cannot parse signer certificate from apksigner output")
        certificate_sha256 = colon_hex(cert.group(1))
        certificate_dn = dn.group(1).strip()
        v2 = re.search(r"^Verified using v2 scheme \(APK Signature Scheme v2\): (true|false)", r.stdout, re.M)
        if not v2 or v2.group(1) != "true":
            fail(f"{file}: APK Signature Scheme v2 was not verified")
        signature_schemes = {"v2": True}
        if variant == "release" and certificate_sha256 != colon_hex(release_cert):
            fail(f"{file}: release signer certificate SHA-256 {certificate_sha256} != pinned {colon_hex(release_cert)}")
        signing = "gradle-release-signing" if variant == "release" else "android-debug-keystore"
        assertions.append(f"apksigner: signed, 1 signer, v2, certificate {certificate_sha256}" + (" (matches pinned release certificate)" if variant == "release" else ""))
    else:
        assertions.append("apksigner: unsigned (as expected)")

    return {
        "variant": variant,
        "file": file,
        "sha256": sha256(path),
        "sizeBytes": os.path.getsize(path),
        "signed": actual_signed,
        "signing": signing,
        "package": package,
        "versionCode": version_code,
        "versionName": version_name_actual,
        "debuggable": bool(debuggable),
        "certificateSha256": certificate_sha256,
        "certificateDn": certificate_dn,
        "signatureSchemes": signature_schemes,
    }, assertions

artifacts = []
verification_artifacts = []
for variant, file in specs:
    artifact, assertions = verify_apk(variant, file)
    artifacts.append(artifact)
    verification_artifacts.append({"variant": variant, "file": file, "assertions": assertions})

with zipfile.ZipFile(os.path.join(art, artifacts[0]["file"])) as z:
    license_assets = sorted(
        n for n in z.namelist()
        if n in ("assets/LICENSE", "assets/NOTICE")
        or n.startswith("assets/third_party/")
        or n.startswith("assets/dependencies/")
    )
    summary_text = z.read("assets/dependencies/MavenDependencies-LICENSE").decode("utf-8")
    maven_module_count = len(re.findall(r"^[a-z0-9_.-]+:[a-z0-9_.-]+:[^ ]+ — ", summary_text, re.M))

with open(os.path.join(art, "SHA256SUMS"), "w", encoding="utf-8", newline="\n") as f:
    for a in artifacts:
        f.write(f"{a['sha256']}  {a['file']}\n")

checks = {"unitTests": {"ran": False}, "lint": {"ran": False}, "instrumentation": {"compiled": False, "executed": False}}
if os.environ["BI_SKIP_TESTS"] == "0":
    files = glob.glob(os.path.join(work, "app/build/test-results/testDebugUnitTest/TEST-*.xml"))
    if not files:
        raise SystemExit("no JUnit XML results found after testDebugUnitTest")
    totals = {"tests": 0, "failures": 0, "errors": 0, "skipped": 0}
    for path in files:
        root = ET.parse(path).getroot()
        for key in totals:
            totals[key] += int(root.attrib.get(key, "0"))
    checks["unitTests"] = {"ran": True, "passed": totals["tests"] - totals["failures"] - totals["errors"] - totals["skipped"], **totals}
    lint_xml = os.path.join(work, "app/build/reports/lint-results-debug.xml")
    if os.path.isfile(lint_xml):
        root = ET.parse(lint_xml).getroot()
        counts = {}
        for issue in root.findall("issue"):
            sev = issue.attrib.get("severity", "Unknown")
            counts[sev] = counts.get(sev, 0) + 1
        checks["lint"] = {"ran": True, "errors": counts.get("Error", 0) + counts.get("Fatal", 0),
                          "warnings": counts.get("Warning", 0), "bySeverity": counts}
    else:
        raise SystemExit("lint XML report not found after lintDebug")
    checks["instrumentation"] = {"compiled": True, "executed": False}

notes = [
    "Built in a temporary copy of stream-android/; the repository source tree is the authoritative source.",
    "Instrumentation tests are compiled (unless --skip-tests) but not executed on a device or emulator.",
    "Vendor-specific behavior (real VPN consent, TUN routing, network handover) needs device QA.",
    "Artifact identity, manifest flags, native libraries, license assets, alignment and signature state in this file were read back from each APK with build-tools " + build_tools_version + " (aapt2/apksigner/zipalign) and asserted; they are not copied from build inputs.",
]
if any(a["variant"] == "release" and not a["signed"] for a in artifacts):
    notes.append("Release APK is UNSIGNED: no signing material was provided; sign it before distribution.")

info = {
    "schema": "tsubasa-stream-android-build/v1",
    "builtAt": datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
    "buildNumber": build_number,
    "versionName": version_name,
    "variant": os.environ["BI_VARIANT"],
    "core": {
        "tag": os.environ["BI_CORE_TAG"],
        "source": os.environ["BI_CORE_SOURCE"],
        "aarFile": "app/libs/yamabiko.aar",
        "aarSha256": os.environ["BI_AAR_SHA"],
        "upstreamCommit": os.environ["BI_UPSTREAM_COMMIT"],
    },
    "baseline": {"repo": "https://github.com/aiyou1124/yamabiko-android", "commit": os.environ["BI_BASELINE_COMMIT"]},
    "toolchain": {
        "java": os.environ["BI_JAVA_VERSION"],
        "go": os.environ["BI_GO_VERSION"] or None,
        "ndk": os.environ["BI_NDK_VERSION"] or None,
        "buildTools": build_tools_version,
        "gradle": "8.10.2",
        "androidGradlePlugin": "8.7.3",
        "kotlin": "2.2.21",
        "compileSdk": 35,
        "minSdk": 26,
        "targetSdk": 35,
    },
    "verification": {
        "tool": f"Android build-tools {build_tools_version} (aapt2, apksigner, zipalign)",
        "releaseCertificateSha256": release_cert,
        "artifacts": verification_artifacts,
    },
    "licenses": {
        "assets": license_assets,
        "mavenSummary": "assets/dependencies/MavenDependencies-LICENSE",
        "mavenModulesListed": maven_module_count,
    },
    "checks": checks,
    "artifacts": artifacts,
    "debug": next((a for a in artifacts if a["variant"] == "debug"), None),
    "release": next((a for a in artifacts if a["variant"] == "release"), None),
    "notes": notes,
}
with open(os.path.join(art, "build-info.json"), "w", encoding="utf-8", newline="\n") as f:
    json.dump(info, f, ensure_ascii=False, indent=2)
    f.write("\n")

def yn(v):
    return "yes" if v else "no"

lines = [
    "# Build info — Tsubasa 流模式 (stream mode) Android",
    "",
    f"Generated: {info['builtAt']} · schema `{info['schema']}` · machine-readable version: [build-info.json](build-info.json)",
    "",
    "## Artifacts",
    "",
    "| Variant | File | Size (bytes) | SHA-256 | Package | versionCode / versionName | Debuggable | Signed |",
    "| --- | --- | ---: | --- | --- | --- | --- | --- |",
]
for a in artifacts:
    lines.append(f"| {a['variant']} | `{a['file']}` | {a['sizeBytes']:,} | `{a['sha256']}` | `{a['package']}` | {a['versionCode']} / `{a['versionName']}` | {yn(a['debuggable'])} | {a['signing']} |")
lines += [
    "",
    "## Provenance",
    "",
    f"- Android baseline: `aiyou1124/yamabiko-android` @ `{os.environ['BI_BASELINE_COMMIT']}` (ported into `stream-android/`)",
    f"- Yamabiko upstream: `AFK-in-RL/yamabiko` @ `{os.environ['BI_UPSTREAM_COMMIT']}` (tag `{os.environ['BI_CORE_TAG']}`)",
    f"- Core tag: `{os.environ['BI_CORE_TAG']}`; source: **{os.environ['BI_CORE_SOURCE']}**; `app/libs/yamabiko.aar` SHA-256 `{os.environ['BI_AAR_SHA']}`",
    "- `core.source=vendored` means the AAR checked in under `stream-android/app/libs/` was used; `rebuilt` means `--rebuild-core` rebuilt it from the pinned upstream checkout.",
    "",
    "## Verification (read back from the APK)",
    "",
    f"- Tools: Android build-tools {build_tools_version} — aapt2, apksigner, zipalign.",
    f"- Pinned release certificate SHA-256: `{release_cert}`.",
]
for a in artifacts:
    if a["signed"]:
        lines.append(f"- `{a['file']}`: signed=yes, certificate SHA-256 `{a['certificateSha256']}`, DN `{a['certificateDn']}`, signature scheme v2 verified.")
    else:
        lines.append(f"- `{a['file']}`: signed=no (unsigned).")
lines += [
    "- Asserted for every APK: package, versionCode, versionName, minSdk/targetSdk, only arm64-v8a native libs, libgojni.so matches the core AAR, manifest debuggable matches variant, allowBackup=false, fullBackupContent=false, all license assets present and byte-identical to build inputs, zipalign -c -P 16 4, signature state from apksigner.",
    "",
    "## Licenses",
    "",
    f"- {len(license_assets)} license files are bundled under `assets/` (top-level LICENSE/NOTICE, `third_party/tsubasa/**`, `dependencies/**`).",
    f"- `assets/dependencies/MavenDependencies-LICENSE` lists {maven_module_count} runtime Maven modules (AndroidX, Compose, Kotlin, kotlinx-coroutines, CameraX, ZXing) with the Apache License 2.0 full text; CameraX/libyuv and ZXing have separate license files.",
    "- Go module licenses remain in `assets/dependencies/` (Go, gvisor, btree, x/*); Tsubasa LICENSE/NOTICE are under `assets/third_party/tsubasa/`.",
    "",
    "## Toolchain",
    "",
    f"- Java: {os.environ['BI_JAVA_VERSION']}",
    f"- Go: {os.environ['BI_GO_VERSION'] or 'not on PATH'}",
    f"- Gradle 8.10.2, Android Gradle Plugin 8.7.3, Kotlin 2.2.21, compileSdk 35, minSdk 26, targetSdk 35",
    f"- Android build-tools: {build_tools_version}",
    f"- NDK: {os.environ['BI_NDK_VERSION'] or 'not set'}",
    "",
    "## Checks",
    "",
]
ut = checks["unitTests"]
lines.append(f"- Unit tests: {'PASS ' + str(ut.get('passed', 0)) + ', FAIL ' + str(ut.get('failures', 0)) + ', ERR ' + str(ut.get('errors', 0)) + ', SKIP ' + str(ut.get('skipped', 0)) + ' (' + str(ut.get('tests', 0)) + ' total)' if ut['ran'] else 'not run (--skip-tests)'}")
lint = checks["lint"]
lines.append(f"- Android lint: {'errors ' + str(lint['errors']) + ', warnings ' + str(lint['warnings']) if lint['ran'] else 'not run (--skip-tests)'}")
lines.append(f"- Instrumentation APK: {'compiled, NOT executed' if checks['instrumentation']['compiled'] else 'not compiled'}")
lines += ["", "## Notes", ""] + [f"- {n}" for n in notes] + [""]
with open(os.path.join(art, "build-info.md"), "w", encoding="utf-8", newline="\n") as f:
    f.write("\n".join(lines))
PY

echo "== Outputs =="
for f in "${APK_FILES[@]}"; do
    echo "$ART/$f"
done
echo "$ART/SHA256SUMS"
echo "$ART/build-info.json"
echo "$ART/build-info.md"
echo "== SHA-256 =="
(cd "$ART" && sha256sum "${APK_FILES[@]}")
