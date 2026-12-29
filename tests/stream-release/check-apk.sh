#!/usr/bin/env bash
# Independent QA read-back of a built Tsubasa stream APK (not a build script).
# Every fact is read from the APK with Android build-tools; nothing is copied from
# build-info.json. The script prints PASS/FAIL lines and exits non-zero on any FAIL.
#
# Usage (Linux/WSL):
#   sudo bash tests/stream-release/check-apk.sh <apk> [debug|release]
# Env:
#   BUILD_TOOLS   build-tools directory (default: pinned 35.0.0 location)
#   JAVA_HOME     JDK 17 for apksigner (auto-detected if java is not on PATH)
#
# Expected values are the frozen release contract:
#   package   dev.reihard.tsubasa.stream (debug suffix .debug)
#   version   100002 / 313.43-100002, minSdk 26, targetSdk 35, arm64-v8a only
#              (override with EXPECTED_VERSION_CODE / EXPECTED_VERSION_NAME)
#   release certificate SHA-256 (when signed) 03:BF:...:BD:02
#   debug certificate SHA-256 (Android Debug) 4D:DF:...:AC:CE
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
APK="${1:-}"
VARIANT="${2:-}"
if [[ -z "$APK" ]]; then echo "usage: check-apk.sh <apk> [debug|release]" >&2; exit 64; fi
[[ -f "$APK" ]] || { echo "no such APK: $APK" >&2; exit 64; }
APK="$(cd "$(dirname "$APK")" && pwd)/$(basename "$APK")"
if [[ -z "$VARIANT" ]]; then
    case "$(basename "$APK")" in
        *-debug.apk) VARIANT=debug ;;
        *release*.apk) VARIANT=release ;;
        *) echo "cannot infer variant from filename; pass debug|release" >&2; exit 64 ;;
    esac
fi
[[ "$VARIANT" == debug || "$VARIANT" == release ]] || { echo "variant must be debug or release" >&2; exit 64; }

BUILD_TOOLS="${BUILD_TOOLS:-$HOME/tsubasa-tools/android/build-tools/35.0.0}"
if [[ ! -x "$BUILD_TOOLS/aapt2" ]]; then
    echo "aapt2 not found under BUILD_TOOLS=$BUILD_TOOLS" >&2
    exit 77
fi
if ! command -v java >/dev/null 2>&1; then
    for candidate in "${JAVA_HOME:-}" $HOME/tsubasa-tools/jdk17 $HOME/tsubasa-tools/jdk; do
        if [[ -n "$candidate" && -x "$candidate/bin/java" ]]; then
            export JAVA_HOME="$candidate"
            export PATH="$candidate/bin:$PATH"
            break
        fi
    done
fi
command -v java >/dev/null 2>&1 || { echo "java not found; set JAVA_HOME" >&2; exit 77; }
for tool in unzip sha256sum strings awk sed grep mktemp cmp; do
    command -v "$tool" >/dev/null 2>&1 || { echo "missing required tool: $tool" >&2; exit 77; }
done

AAPT2="$BUILD_TOOLS/aapt2"
APKSIGNER="$BUILD_TOOLS/apksigner"
ZIPALIGN="$BUILD_TOOLS/zipalign"

TMP="$(mktemp -d /tmp/tsubasa-apk-check.XXXXXX)"
trap 'rm -rf -- "$TMP"' EXIT

PASS=0
FAIL=0
declare -a FAILURES=()
ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); FAILURES+=("$*"); printf '  FAIL %s\n' "$*"; }
expect_eq() { # description actual expected
    if [[ "$2" == "$3" ]]; then ok "$1 ($2)"; else bad "$1: got '$2', want '$3'"; fi
}
expect_contains() { # description haystack needle
    if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1: missing '$3'"; fi
}
expect_absent() { # description haystack needle
    if grep -qF -- "$3" <<<"$2"; then bad "$1: found '$3'"; else ok "$1"; fi
}

echo "APK: $APK"
echo "variant: $VARIANT"
echo "build-tools: $($AAPT2 version 2>/dev/null | head -1 || true)"

# ---- identity and digest ---------------------------------------------------------
SHA="$(sha256sum "$APK" | awk '{print $1}')"
SIZE="$(stat -c '%s' "$APK")"
echo "sha256=$SHA size=$SIZE"
SUMS="$(dirname "$APK")/SHA256SUMS"
if [[ -f "$SUMS" ]]; then
    LISTED="$(grep -F "  $(basename "$APK")" "$SUMS" | awk '{print $1}' | head -1)"
    if [[ -n "$LISTED" ]]; then expect_eq "sha256 matches SHA256SUMS" "$SHA" "$LISTED"; else bad "SHA256SUMS has no entry for $(basename "$APK")"; fi
else
    echo "  note no SHA256SUMS next to the APK"
fi

# ---- aapt2 badging ---------------------------------------------------------------
$AAPT2 dump badging "$APK" >"$TMP/badging.txt" 2>"$TMP/badging.err" || { echo "aapt2 badging failed"; cat "$TMP/badging.err" >&2; exit 1; }
BADGING="$(cat "$TMP/badging.txt")"
PKG_LINE="$(grep -m1 '^package:' "$TMP/badging.txt")"
echo "$PKG_LINE"
PKG_NAME="$(sed -n "s/^package: name='\([^']*\)'.*/\1/p" <<<"$PKG_LINE")"
PKG_CODE="$(sed -n "s/^package: .*versionCode='\([^']*\)'.*/\1/p" <<<"$PKG_LINE")"
PKG_NAME_VERSION="$(sed -n "s/^package: .*versionName='\([^']*\)'.*/\1/p" <<<"$PKG_LINE")"
if [[ "$VARIANT" == debug ]]; then EXPECT_PKG="dev.reihard.tsubasa.stream.debug"; else EXPECT_PKG="dev.reihard.tsubasa.stream"; fi
expect_eq "package name" "$PKG_NAME" "$EXPECT_PKG"
expect_eq "versionCode" "$PKG_CODE" "${EXPECTED_VERSION_CODE:-100002}"
expect_eq "versionName" "$PKG_NAME_VERSION" "${EXPECTED_VERSION_NAME:-313.43-100002}"
expect_contains "minSdk 26" "$BADGING" "minSdkVersion:'26'"
expect_contains "targetSdk 35" "$BADGING" "targetSdkVersion:'35'"
expect_eq "native-code is arm64-v8a only" "$(grep -m1 '^native-code:' "$TMP/badging.txt")" "native-code: 'arm64-v8a'"
expect_contains "CAMERA permission declared" "$BADGING" "uses-permission: name='android.permission.CAMERA'"
expect_contains "camera feature not required" "$BADGING" "uses-feature-not-required: name='android.hardware.camera.any'"
for forbidden in READ_EXTERNAL_STORAGE WRITE_EXTERNAL_STORAGE READ_MEDIA_IMAGES READ_MEDIA_VIDEO ACCESS_FINE_LOCATION ACCESS_COARSE_LOCATION READ_CONTACTS RECORD_AUDIO QUERY_ALL_PACKAGES REQUEST_INSTALL_PACKAGES; do
    expect_absent "no $forbidden permission" "$BADGING" "android.permission.$forbidden"
done

# ---- manifest xmltree ------------------------------------------------------------
$AAPT2 dump xmltree --file AndroidManifest.xml "$APK" >"$TMP/manifest.txt" 2>/dev/null || { echo "aapt2 xmltree failed" >&2; exit 1; }
MANIFEST="$(cat "$TMP/manifest.txt")"
if [[ "$VARIANT" == debug ]]; then
    expect_contains "debuggable=true" "$MANIFEST" "debuggable(0x0101000f)=true"
else
    expect_absent "release has no debuggable=true" "$MANIFEST" "debuggable(0x0101000f)=true"
fi
expect_contains "allowBackup=false" "$MANIFEST" "allowBackup(0x01010280)=false"
expect_contains "fullBackupContent=false" "$MANIFEST" "fullBackupContent(0x010104eb)=false"
expect_contains "dataExtractionRules set" "$MANIFEST" "dataExtractionRules(0x0101063e)=@"
expect_contains "extractNativeLibs=false" "$MANIFEST" "extractNativeLibs(0x010104ea)=false"
expect_absent "no tsubasa-stream:// deep link in manifest" "$MANIFEST" "tsubasa-stream://"
expect_absent "no custom enrollment intent-filter scheme" "$MANIFEST" "android:scheme"
# Component checks: look at the attribute lines immediately following each component name.
check_component() { # name exported_value description
    local name="$1" exported="$2" desc="$3" block
    block="$(awk -v n="$name" 'index($0, n) {found=1} found {print} found && /exported\(/ {c++; if (c==1) exit}' "$TMP/manifest.txt")"
    if grep -qF "exported(0x01010010)=$exported" <<<"$block"; then ok "$desc"; else bad "$desc: exported != $exported"; fi
}
check_component "dev.reihard.tsubasa.stream.MainActivity" true "MainActivity exported (launcher)"
check_component "dev.reihard.tsubasa.stream.YamabikoVpnService" false "YamabikoVpnService not exported"
expect_contains "VpnService protected by BIND_VPN_SERVICE" "$MANIFEST" "android.permission.BIND_VPN_SERVICE"
expect_contains "VpnService supports no always-on" "$MANIFEST" "android.net.VpnService.SUPPORTS_ALWAYS_ON"

# ---- alignment and signature -----------------------------------------------------
if "$ZIPALIGN" -c -P 16 4 "$APK" >/dev/null 2>&1; then ok "zipalign -c -P 16 4"; else bad "zipalign -c -P 16 4"; fi

$APKSIGNER verify --verbose --print-certs "$APK" >"$TMP/signer.txt" 2>&1
SIGNER_RC=$?
SIGNED=no
CERT=""
if [[ $SIGNER_RC -eq 0 ]]; then
    SIGNED=yes
    CERT="$(sed -n 's/^Signer #1 certificate SHA-256 digest: //p' "$TMP/signer.txt" | tr -d ':' | tr 'A-F' 'a-f')"
    ok "apksigner verify (signed, cert sha256=$CERT)"
    grep -E 'Verified using|Number of signers' "$TMP/signer.txt" | sed 's/^/       /'
    if grep -q 'Verified using v2 scheme (APK Signature Scheme v2): true' "$TMP/signer.txt"; then ok "APK Signature Scheme v2 present"; else bad "APK Signature Scheme v2 missing"; fi
else
    echo "  note apksigner: $($APKSIGNER verify "$APK" 2>&1 | head -2 | tr '\n' ' ')"
fi
if [[ "$VARIANT" == debug ]]; then
    expect_eq "debug APK signed" "$SIGNED" "yes"
    expect_eq "debug cert is Android Debug" "$CERT" "4ddfc0f9fde19022853d2940cf6c0cbd1209c78082b3850035b2f6cf752cacce"
else
    RELEASE_CERT_PIN="03bf5714d7198fc5df5b11262bffe651b3312fc87407f5b4c64aa376f6ffbd02"
    if [[ "$SIGNED" == yes ]]; then
        expect_eq "release cert matches pinned Tsubasa certificate" "$CERT" "$RELEASE_CERT_PIN"
    else
        echo "  STATE release APK is UNSIGNED (not installable/distributable as a release)"
    fi
fi

# ---- zip contents -----------------------------------------------------------------
unzip -Z1 "$APK" >"$TMP/entries.txt" || { echo "unzip listing failed" >&2; exit 1; }
NATIVE="$(grep '^lib/' "$TMP/entries.txt" | sort)"
echo "native libs:"; sed 's/^/       /' <<<"$NATIVE"
if [[ -n "$NATIVE" ]] && ! grep -qv '^lib/arm64-v8a/' <<<"$NATIVE"; then ok "only arm64-v8a native libs"; else bad "non-arm64-v8a native lib present"; fi
expect_contains "libgojni.so present" "$NATIVE" "lib/arm64-v8a/libgojni.so"

mkdir -p "$TMP/x"
unzip -q "$APK" -d "$TMP/x"
APK_SO_SHA="$(sha256sum "$TMP/x/lib/arm64-v8a/libgojni.so" 2>/dev/null | awk '{print $1}')"
AAR="$REPO/stream-android/app/libs/yamabiko.aar"
AAR_SO_SHA="$(unzip -p "$AAR" jni/arm64-v8a/libgojni.so 2>/dev/null | sha256sum | awk '{print $1}')"
AAR_SHA="$(sha256sum "$AAR" | awk '{print $1}')"
echo "aar_sha256=$AAR_SHA"
expect_eq "vendored AAR sha256 is the pinned one" "$AAR_SHA" "c68bf31eee5451910aec3882e550aa06e8e0a5e7ed4f9014058773a14186996e"
expect_eq "APK libgojni.so equals vendored AAR jni lib" "$APK_SO_SHA" "$AAR_SO_SHA"
expect_eq "APK libgojni.so sha256 is the pinned one" "$APK_SO_SHA" "d0a65852c9faf35948159ed5b40236657c73b388c55d9e12f8c390c8e272874d"

# ---- license assets ---------------------------------------------------------------
expect_contains "assets/LICENSE present" "$(cat "$TMP/entries.txt")" "assets/LICENSE"
expect_contains "assets/NOTICE present" "$(cat "$TMP/entries.txt")" "assets/NOTICE"
expect_contains "third_party/tsubasa LICENSE present" "$(cat "$TMP/entries.txt")" "assets/third_party/tsubasa/LICENSE"
expect_contains "third_party/tsubasa NOTICE present" "$(cat "$TMP/entries.txt")" "assets/third_party/tsubasa/NOTICE"
expect_eq "assets/LICENSE equals stream-android/LICENSE" "$(sha256sum "$TMP/x/assets/LICENSE" | awk '{print $1}')" "$(sha256sum "$REPO/stream-android/LICENSE" | awk '{print $1}')"
expect_eq "assets/NOTICE equals stream-android/NOTICE" "$(sha256sum "$TMP/x/assets/NOTICE" | awk '{print $1}')" "$(sha256sum "$REPO/stream-android/NOTICE" | awk '{print $1}')"
expect_eq "assets/third_party/tsubasa/LICENSE equals stream-android/LICENSE" "$(sha256sum "$TMP/x/assets/third_party/tsubasa/LICENSE" | awk '{print $1}')" "$(sha256sum "$REPO/stream-android/LICENSE" | awk '{print $1}')"
expect_eq "assets/third_party/tsubasa/NOTICE equals stream-android/NOTICE" "$(sha256sum "$TMP/x/assets/third_party/tsubasa/NOTICE" | awk '{print $1}')" "$(sha256sum "$REPO/stream-android/NOTICE" | awk '{print $1}')"

ASSET_DEPS="$(find "$TMP/x/assets/dependencies" -maxdepth 1 -type f -name '*-LICENSE' -o -maxdepth 1 -type f -name '*.txt' 2>/dev/null | sort)"
DEP_COUNT="$(grep -c . <<<"$ASSET_DEPS" || true)"
echo "assets/dependencies files: $DEP_COUNT"
if [[ "$DEP_COUNT" -ge 19 ]]; then ok "dependencies license assets count >= 19 ($DEP_COUNT)"; else bad "dependencies license assets count $DEP_COUNT < 19"; fi
for lic in MavenDependencies-LICENSE Apache-2.0.txt androidx.camera_camera-core-LICENSE androidx.camera_camera-camera2-LICENSE androidx.camera_camera-lifecycle-LICENSE androidx.camera_camera-view-LICENSE com.google.zxing_core-LICENSE libyuv-LICENSE; do
    expect_contains "assets/dependencies/$lic present" "$(cat "$TMP/entries.txt")" "assets/dependencies/$lic"
done
INPUT_LICENSES="$REPO/stream-android/app/libs/licenses"
MISMATCH=0
while IFS= read -r asset; do
    base="$(basename "$asset")"
    if [[ ! -f "$INPUT_LICENSES/$base" ]] || ! cmp -s "$asset" "$INPUT_LICENSES/$base"; then
        echo "       mismatch: $base"; MISMATCH=$((MISMATCH + 1))
    fi
done <<<"$ASSET_DEPS"
expect_eq "all assets/dependencies files equal app/libs/licenses inputs" "$MISMATCH" "0"

MAVEN_SUMMARY="$TMP/x/assets/dependencies/MavenDependencies-LICENSE"
if [[ -f "$MAVEN_SUMMARY" ]]; then
    MODULES="$(grep -cE '^[A-Za-z0-9_.-]+:[A-Za-z0-9_.-]+:[0-9]' "$MAVEN_SUMMARY" || true)"
    echo "maven_summary_modules=$MODULES"
    if [[ "$MODULES" -ge 100 ]]; then ok "Maven summary lists runtime modules ($MODULES)"; else bad "Maven summary lists only $MODULES modules"; fi
    for module in androidx.activity:activity-compose androidx.compose.material3:material3-android androidx.compose.ui:ui-android androidx.compose.foundation:foundation androidx.core:core-ktx org.jetbrains.kotlinx:kotlinx-coroutines-android org.jetbrains.kotlin:kotlin-stdlib androidx.camera:camera-core androidx.camera:camera-camera2 androidx.camera:camera-lifecycle androidx.camera:camera-view com.google.zxing:core; do
        expect_contains "Maven summary covers $module" "$(cat "$MAVEN_SUMMARY")" "$module:"
    done
else
    bad "MavenDependencies-LICENSE missing"
fi

# ---- dex: local scanner present, no Play Services / ML Kit / Firebase --------------
cat "$TMP"/x/classes*.dex | strings -n 4 >"$TMP/dex-strings.txt"
DEX_STRINGS="$(cat "$TMP/dex-strings.txt")"
ZXING_COUNT="$(grep -cF 'Lcom/google/zxing/' "$TMP/dex-strings.txt" || true)"
CAMERA_COUNT="$(grep -cF 'Landroidx/camera/' "$TMP/dex-strings.txt" || true)"
echo "dex zxing refs=$ZXING_COUNT camera refs=$CAMERA_COUNT"
if [[ "$ZXING_COUNT" -gt 0 ]]; then ok "ZXing core classes present in dex"; else bad "ZXing core classes not found in dex"; fi
if [[ "$CAMERA_COUNT" -gt 0 ]]; then ok "CameraX classes present in dex"; else bad "CameraX classes not found in dex"; fi
for forbidden in "Lcom/google/android/gms/" "Lcom/google/mlkit/" "Lcom/google/firebase/" "com/google/android/gms" "mlkit" "firebase"; do
    expect_absent "dex has no '$forbidden'" "$DEX_STRINGS" "$forbidden"
done

echo
echo "RESULT variant=$VARIANT signed=$SIGNED passed=$PASS failed=$FAIL"
if [[ "$FAIL" -gt 0 ]]; then
    printf 'FAILED: %s\n' "${FAILURES[@]}"
    exit 1
fi
echo "APK_CHECK_PASS"
