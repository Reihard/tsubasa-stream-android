#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2115  # globals are read by the sourced deploy script; TEST_ROOT is mktemp-created
# Offline tests for deploy-tsubasa-stream.sh.
#
# Run as root on Linux/WSL:
#   sudo bash server/tests/test-deploy-tsubasa-stream.sh
#
# Everything the script would change is redirected under a temporary directory.
# systemctl, nft, ss, ip, sysctl, apt-get, curl and wget are shell-function
# stubs that only touch files under the temporary root. qrencode (real encoder),
# zbarimg (real decoder, optional but expected here) and python3 are used to
# verify the client TOML and the enrollment QR round-trip. No host interface,
# route, nftables table, sysctl value, service or credential file is touched.

set -euo pipefail
umask 077

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/../deploy-tsubasa-stream.sh"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "run as root: sudo bash $0" >&2
    exit 77
fi
for tool in bash awk sed grep sha256sum mktemp stat od qrencode python3 tar; do
    command -v "$tool" >/dev/null 2>&1 || { echo "missing required test tool: $tool" >&2; exit 77; }
done
REAL_QRENCODE="$(type -P qrencode)"
HAVE_ZBAR=0
if command -v zbarimg >/dev/null 2>&1; then HAVE_ZBAR=1; fi

TEST_ROOT="$(mktemp -d /tmp/tsubasa-stream-test.XXXXXX)"
chmod 700 "$TEST_ROOT"
trap 'rm -rf -- "$TEST_ROOT"' EXIT
FAKE="$TEST_ROOT/fake"
mkdir -p "$FAKE"
CALLS="$FAKE/calls.log"

# ---- load the script under test ---------------------------------------------
# shellcheck source=../deploy-tsubasa-stream.sh
source "$SCRIPT"

# ---- redirect every managed path into the temporary root --------------------
OPT_ROOT="$TEST_ROOT/opt/tsubasa"
TSUBASA_DIR="$OPT_ROOT/tsubasa-stream"
TSUBASA_BIN="$TSUBASA_DIR/tsubasa-tun"
TSUBASA_LICENSE="$TSUBASA_DIR/LICENSE"
TSUBASA_NOTICE="$TSUBASA_DIR/NOTICE"
DNS_FORWARDER="$TSUBASA_DIR/tsubasa-stream-dns.py"
STATE_DIR="$TEST_ROOT/etc/tsubasa-stream"
STATE_FILE="$STATE_DIR/state"
PEERS_FILE="$STATE_DIR/peers.toml"
DEVICE_DIR="$STATE_DIR/devices"
NFT_FILE="$STATE_DIR/nftables.nft"
SYSCTL_FILE="$TEST_ROOT/etc/sysctl.d/99-tsubasa-stream.conf"
SYSTEMD_DIR="$TEST_ROOT/etc/systemd/system"
TSUBASA_UNIT="$SYSTEMD_DIR/tsubasa-stream.service"
FIREWALL_UNIT="$SYSTEMD_DIR/tsubasa-stream-firewall.service"
DNS_UNIT="$SYSTEMD_DIR/tsubasa-stream-dns.service"
DNS_ADDR_UNIT="$SYSTEMD_DIR/tsubasa-stream-dns-addr.service"
DEFAULT_OUT_DIR="$TEST_ROOT/root/tsubasa-stream-configs"
OUT_DIR="$DEFAULT_OUT_DIR"
TUN_DEVICE="$TEST_ROOT/dev/net/tun"
NFT_BIN="/usr/sbin/nft"

# Test-only fake binary standing in for the pinned tsubasa-tun 313.43. The
# real pins remain unchanged in the script; tests override the expected hash
# after sourcing so the installer's SHA-256 verification path is exercised.
FAKE_BIN="$TEST_ROOT/fake/tsubasa-tun"
cat >"$FAKE_BIN" <<'EOF'
#!/bin/sh
case "${1:-}" in
    -version) echo "tsubasa-tun 313.43 (wire protocol 2; go1.27.5 linux/amd64; test fake)" ;;
    *) exit 0 ;;
esac
EOF
chmod 755 "$FAKE_BIN"
FAKE_BIN_SHA="$(sha256sum "$FAKE_BIN" | awk '{print $1}')"

FAKE_BIN2="$TEST_ROOT/fake/tsubasa-tun-v2"
cat >"$FAKE_BIN2" <<'EOF'
#!/bin/sh
case "${1:-}" in
    -version) echo "tsubasa-tun 313.43 (wire protocol 2; go1.27.5 linux/amd64; test fake v2)" ;;
    *) exit 0 ;;
esac
EOF
chmod 755 "$FAKE_BIN2"
FAKE_BIN2_SHA="$(sha256sum "$FAKE_BIN2" | awk '{print $1}')"

FAKE_BIN3="$TEST_ROOT/fake/tsubasa-tun-v3"
cat >"$FAKE_BIN3" <<'EOF'
#!/bin/sh
case "${1:-}" in
    -version) echo "tsubasa-tun 313.43 (wire protocol 2; go1.27.5 linux/amd64; test fake v3)" ;;
    *) exit 0 ;;
esac
EOF
chmod 755 "$FAKE_BIN3"
FAKE_BIN3_SHA="$(sha256sum "$FAKE_BIN3" | awk '{print $1}')"

TSUBASA_TUN_SHA256_AMD64="$FAKE_BIN_SHA"
TSUBASA_TUN_SHA256_ARM64="$FAKE_BIN_SHA"
TSUBASA_ARCHIVE_SHA256_AMD64=""
TSUBASA_ARCHIVE_SHA256_ARM64=""

# ---- test stubs --------------------------------------------------------------
_svc_start() {
    local unit="$1" line port
    if [[ "$unit" == "tsubasa-stream-firewall.service" ]]; then
        nft -f "$NFT_FILE" || return 1
    elif [[ "$unit" == "tsubasa-stream.service" ]]; then
        line="$(grep -m1 '^ExecStart=' "$TSUBASA_UNIT" 2>/dev/null || true)"
        port="$(printf '%s\n' "$line" | grep -oE -- '-listen 0\.0\.0\.0:[0-9]+' | head -1 | cut -d: -f2 || true)"
        [[ -n "$port" ]] || return 1
        printf '%s\n' "$port" >"$FAKE/tsubasa_port"
        : >"$FAKE/tsubasa_tun"
    elif [[ "$unit" == "tsubasa-stream-dns.service" ]]; then
        # The forwarder is a real python process in production; here its listening
        # socket is represented by the port file the ss stub reports.
        printf '53\n' >"$FAKE/dns_port"
    fi
    printf 'active\n' >"$FAKE/units/$unit"
}

_svc_stop() {
    local unit="$1"
    if [[ "$unit" == "tsubasa-stream-firewall.service" ]]; then
        nft delete table inet tsubasa_stream >/dev/null 2>&1 || true
    elif [[ "$unit" == "tsubasa-stream.service" ]]; then
        rm -f "$FAKE/tsubasa_port" "$FAKE/tsubasa_tun"
    elif [[ "$unit" == "tsubasa-stream-dns.service" ]]; then
        rm -f "$FAKE/dns_port"
    fi
    printf 'inactive\n' >"$FAKE/units/$unit"
}

systemctl() {
    printf 'systemctl %s\n' "$*" >>"$CALLS"
    local action="${1:-}" unit raw="$*"
    shift || true
    unit="${*: -1}"
    case "$action" in
        daemon-reload) return 0 ;;
        is-active)
            [[ "$(cat "$FAKE/units/$unit" 2>/dev/null || echo inactive)" == active ]]
            return
            ;;
        is-enabled) [[ -f "$FAKE/enabled/$unit" ]]; return ;;
        enable)
            : >"$FAKE/enabled/$unit"
            return 0
            ;;
        disable)
            rm -f "$FAKE/enabled/$unit"
            if [[ " $raw " == *" --now "* ]]; then _svc_stop "$unit"; fi
            return 0
            ;;
        start)
            if [[ -f "$FAKE/fail_systemctl_start_$unit" ]]; then
                rm -f "$FAKE/fail_systemctl_start_$unit"
                return 1
            fi
            _svc_start "$unit"
            return
            ;;
        restart)
            _svc_stop "$unit"
            if [[ -f "$FAKE/fail_systemctl_restart_$unit" ]]; then
                rm -f "$FAKE/fail_systemctl_restart_$unit"
                return 1
            fi
            _svc_start "$unit"
            return
            ;;
        stop)
            _svc_stop "$unit"
            return 0
            ;;
        reload)
            if [[ -f "$FAKE/fail_systemctl_reload_$unit" ]]; then
                rm -f "$FAKE/fail_systemctl_reload_$unit"
                return 1
            fi
            if [[ "$unit" == "tsubasa-stream-firewall.service" ]]; then
                nft -f "$NFT_FILE" || return 1
            elif [[ "$unit" == "tsubasa-stream.service" ]]; then
                # Validate the peers file as TOML and remember its hash; the
                # real server re-reads it on SIGHUP.
                python3 - "$PEERS_FILE" <<'PY' || return 1
import sys, tomllib
with open(sys.argv[1], "rb") as fh:
    data = tomllib.load(fh)
assert data, "empty peers file"
PY
                sha256sum "$PEERS_FILE" | awk '{print $1}' >"$FAKE/peers_reloaded"
            fi
            return 0
            ;;
        *) return 0 ;;
    esac
}

nft() {
    printf 'nft %s\n' "$*" >>"$CALLS"
    local dir="$FAKE/nft" key bad
    mkdir -p "$dir"
    case "${1:-}" in
        list)
            if [[ "${2:-}" == "tables" ]]; then
                local f base
                for f in "$dir"/*; do
                    [[ -f "$f" ]] || continue
                    base="${f##*/}"
                    printf 'table %s %s\n' "${base%%_*}" "${base#*_}"
                done
                return 0
            fi
            if [[ "${2:-}" == "table" ]]; then
                key="${3}_${4}"
                [[ -f "$dir/$key" ]] || return 1
                cat "$dir/$key"
                return 0
            fi
            return 1
            ;;
        delete)
            key="${3}_${4}"
            [[ -f "$dir/$key" ]] || return 1
            rm -f "$dir/$key"
            return 0
            ;;
        -f)
            [[ -f "${2:-}" ]] || return 1
            if grep -q 'flush ruleset' "$2"; then return 1; fi
            bad="$(grep -E '^(delete )?table ' "$2" | grep -vE '^(delete )?table inet tsubasa_stream( \{)?$' || true)"
            [[ -z "$bad" ]] || return 1
            cp -- "$2" "$dir/inet_tsubasa_stream"
            return 0
            ;;
        *) return 1 ;;
    esac
}

ss() {
    case "$*" in
        *-lun*)
            cat "$FAKE/udp_foreign" 2>/dev/null || true
            if [[ -f "$FAKE/tsubasa_port" ]]; then
                printf 'UNCONN 0 0 0.0.0.0:%s 0.0.0.0:*\n' "$(cat "$FAKE/tsubasa_port")"
            fi
            if [[ -f "$FAKE/dns_port" ]]; then
                printf 'UNCONN 0 0 10.10.0.254:%s 0.0.0.0:*\n' "$(cat "$FAKE/dns_port")"
            fi
            ;;
        *-ltn*) cat "$FAKE/tcp_foreign" 2>/dev/null || true ;;
    esac
    return 0
}

ip() {
    local raw="$*" dev
    printf 'ip %s\n' "$raw" >>"$CALLS"
    case "$raw" in
        "-4 route show default")
            printf 'default via 192.0.2.1 dev eth0 proto static\n'
            ;;
        *"-4 -o addr show scope global dev eth0"*)
            printf '2: eth0    inet 203.0.113.10/24 scope global eth0\n'
            ;;
        *"link show dev $TUN_IF")
            [[ -f "$FAKE/tsubasa_tun" || -f "$FAKE/iface_$TUN_IF" ]]
            ;;
        *"link show dev "*)
            dev="${raw##* }"
            [[ -f "$FAKE/iface_$dev" ]]
            ;;
        *"-4 -o addr show dev $TUN_IF"*)
            [[ -f "$FAKE/tsubasa_tun" ]] || return 1
            printf '5: %s    inet 10.10.0.1/24 scope global %s\n' "$TUN_IF" "$TUN_IF"
            if [[ -f "$FAKE/dns_addr" ]]; then
                printf '5: %s    inet 10.10.0.254/32 scope global %s\n' "$TUN_IF" "$TUN_IF"
            fi
            ;;
        *"addr replace 10.10.0.254/32 dev $TUN_IF"*)
            : >"$FAKE/dns_addr"
            ;;
        *"addr del 10.10.0.254/32 dev $TUN_IF"*)
            rm -f "$FAKE/dns_addr"
            ;;
        *) return 1 ;;
    esac
}

sysctl() {
    case "${1:-}" in
        -n) cat "$FAKE/ip_forward" ;;
        -q)
            if [[ "${2:-}" == "-w" ]]; then
                printf '%s\n' "${3#*=}" >"$FAKE/ip_forward"
            fi
            ;;
        *) return 1 ;;
    esac
}

apt-get() {
    printf 'apt-get %s\n' "$*" >>"$CALLS"
    return 0
}
curl() {
    printf 'curl %s\n' "$*" >>"$CALLS"
    # file:// is the only download this offline suite accepts: it lets one
    # test exercise the real archive extraction path without the network.
    local out="" url="" prev="" arg
    for arg in "$@"; do
        if [[ "$prev" == "-o" ]]; then out="$arg"; fi
        if [[ "$arg" == file://* ]]; then url="${arg#file://}"; fi
        prev="$arg"
    done
    if [[ -n "$out" && -n "$url" && -f "$url" ]]; then
        cp -- "$url" "$out"
        return 0
    fi
    return 1
}
wget() {
    printf 'wget %s\n' "$*" >>"$CALLS"
    return 1
}
qrencode() {
    if [[ "${FAIL_QR:-0}" == "1" ]]; then
        return 1
    fi
    "$REAL_QRENCODE" "$@"
}
# Deterministic policy for "another sysctl file enables forwarding".
# The real implementation scans /etc; tests use this switch so the host's
# /etc/sysctl.d cannot influence results.
other_sysctl_enables_forward() {
    [[ "${FAKE_OTHER_FORWARD:-0}" == "1" ]]
}

# ---- test helpers ------------------------------------------------------------
PASS=0
FAIL=0
LAST_RC=0

ok() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
not_ok() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }

run_main() {
    local rc=0
    set +e
    ( main "$@" ) >"$TEST_ROOT/last.out" 2>"$TEST_ROOT/last.err"
    rc=$?
    set -e
    LAST_RC="$rc"
}

expect_ok() {
    if [[ "$LAST_RC" -eq 0 ]]; then
        ok "$1"
    else
        not_ok "$1 (rc=$LAST_RC)"
        grep -F '  [FAIL]' "$TEST_ROOT/last.out" 2>/dev/null | sed 's/^/       > /' >&2 || true
        tail -n 8 "$TEST_ROOT/last.out" | sed 's/^/       > /' >&2 || true
        sed -n '1,12p' "$TEST_ROOT/last.err" | sed 's/^/       | /' >&2 || true
    fi
}

expect_fail() {
    if [[ "$LAST_RC" -ne 0 ]]; then
        ok "$1"
    else
        not_ok "$1 (expected non-zero, got 0)"
    fi
}

expect_rc() {
    if [[ "$LAST_RC" -eq "$2" ]]; then
        ok "$1"
    else
        not_ok "$1 (rc=$LAST_RC, expected $2)"
    fi
}

assert_eq() {
    if [[ "${1:-}" == "${2:-}" ]]; then ok "$3"; else not_ok "$3 (got '${1:-}', want '${2:-}')"; fi
}

assert_file() {
    if [[ -f "$1" ]]; then ok "${2:-$1 exists}"; else not_ok "${2:-$1 exists} (missing $1)"; fi
}

assert_no_file() {
    if [[ ! -e "$1" && ! -L "$1" ]]; then ok "${2:-$1 absent}"; else not_ok "${2:-$1 absent} (still exists: $1)"; fi
}

assert_contains() {
    if grep -qF -- "$2" "$1" 2>/dev/null; then ok "$3"; else not_ok "$3 (missing in $1)"; fi
}

assert_not_contains() {
    if grep -qF -- "$2" "$1" 2>/dev/null; then not_ok "$3 (found in $1)"; else ok "$3"; fi
}

assert_not_secret() {
    local desc="$1" secret="$2" f
    shift 2
    if [[ -z "$secret" ]]; then not_ok "$desc (empty secret)"; return; fi
    for f in "$@"; do
        [[ -f "$f" ]] || continue
        if grep -qF -- "$secret" "$f" 2>/dev/null; then
            not_ok "$desc (secret found in $f)"
            return
        fi
    done
    ok "$desc"
}

count_calls() {
    grep -cF -- "$1" "$CALLS" 2>/dev/null || true
}

reset_env() {
    FAIL_QR=0
    FAKE_OTHER_FORWARD=0
    rm -rf -- "$OPT_ROOT" "$STATE_DIR" "$TEST_ROOT/etc" "$TEST_ROOT/root" "$TEST_ROOT/dev" \
        "$FAKE/units" "$FAKE/enabled" "$FAKE/nft" "$FAKE/udp_foreign" "$FAKE/tcp_foreign" \
        "$FAKE/tsubasa_port" "$FAKE/tsubasa_tun" "$FAKE/dns_port" "$FAKE/dns_addr" "$FAKE/ip_forward" "$FAKE/peers_reloaded" \
        "$FAKE/iface_tsubasa-stream" \
        "$TEST_ROOT/last.out" "$TEST_ROOT/last.err" "$CALLS"
    mkdir -p "$FAKE/units" "$FAKE/enabled" "$FAKE/nft" \
        "$TEST_ROOT/etc/systemd/system" "$TEST_ROOT/etc/sysctl.d" \
        "$TEST_ROOT/root" "$TEST_ROOT/dev/net"
    : >"$FAKE/udp_foreign"
    : >"$FAKE/tcp_foreign"
    : >"$CALLS"
    printf '0\n' >"$FAKE/ip_forward"
    : >"$TUN_DEVICE"

    # Pre-existing resources that must never be modified by our script.
    mkdir -p "$OPT_ROOT"
    printf 'existing shared tsubasa-tun 313.43 (fake stand-in)\n' >"$OPT_ROOT/tsubasa-tun"
    chmod 755 "$OPT_ROOT/tsubasa-tun"
    local u
    for u in tsubasa-wg.service tsubasa-test-stream.service sing-box.service; do
        printf 'active\n' >"$FAKE/units/$u"
        : >"$FAKE/enabled/$u"
    done
    printf 'foreign nft table inet tsubasa_wg\n' >"$FAKE/nft/inet_tsubasa_wg"

    DRY_RUN=0
    OPT_SERVER_HOST=""
    OPT_PORT=""
    OPT_OUT_DIR=""
    OPT_DEVICE=""
    OPT_DEVICE_GIVEN=0
    OPT_BIN=""
    OPT_URL=""
    OPT_DNS_FORWARDER=""
    DNS_FORWARDER_ENABLED=""
    LISTEN_PORT="$DEFAULT_PORT"
    SERVER_HOST=""
    OUT_DIR="$DEFAULT_OUT_DIR"
    BIN_OWNED=0
    CREATED_OPT_ROOT=0
    CREATED_BIN_DIR=0
    IP_FORWARD_ORIGINAL=""
    TSUBASA_BIN_CHANGED=0
    UNIT_CHANGED=0
    FW_UNIT_CHANGED=0
    NFT_CHANGED=0
    PEERS_CHANGED=0
    WRITE_CHANGED=0
    DNS_FWD_CHANGED=0
    DNS_ADDR_UNIT_CHANGED=0
    DNS_UNIT_CHANGED=0
    TMP_FILE=""
    TMP_DIR=""
    RESOLVED_CANDIDATE=""
    FETCHED_CANDIDATE=""
    FETCHED_LICENSE=""
    FETCHED_NOTICE=""
    CANDIDATE_LICENSE=""
    CANDIDATE_NOTICE=""
    TX_ACTIVE=0
    TX_DIR=""
    TX_SEQ=0
    TX_NFT_EXISTED=1
    TSUBASA_ARCH=""
    TSUBASA_BIN_SHA256=""
    TSUBASA_ARCHIVE_SHA256=""
    TSUBASA_DEFAULT_URL=""
    TSUBASA_TUN_SHA256_AMD64="$FAKE_BIN_SHA"
    TSUBASA_TUN_SHA256_ARM64="$FAKE_BIN_SHA"
    TSUBASA_ARCHIVE_SHA256_AMD64=""
    TSUBASA_ARCHIVE_SHA256_ARM64=""
}

install_ok() {
    # Most scenarios exercise the opt-in forwarder explicitly; the default-off
    # behavior has its own tests below.
    run_main install --tsubasa-bin "$FAKE_BIN" --dns-forwarder "$@"
    expect_ok "install succeeds with --dns-forwarder${*:+ ($*)}"
}

test_arguments() {
    printf '\n[arguments]\n'
    reset_env
    run_main --version
    expect_ok "--version"
    assert_contains "$TEST_ROOT/last.out" "tsubasa-tun 313.43" "--version names the pinned tsubasa-tun"
    run_main --help
    expect_ok "--help"
    assert_contains "$TEST_ROOT/last.out" "tsubasa-stream://enroll/v1/" "--help documents the enrollment URI"
    assert_contains "$TEST_ROOT/last.out" "--dns-forwarder" "--help documents the opt-in DNS forwarder flag"
    assert_contains "$TEST_ROOT/last.out" "--no-dns-forwarder" "--help documents --no-dns-forwarder"
    assert_contains "$TEST_ROOT/last.out" "Not installed by default" "--help says the DNS forwarder is off by default"
    run_main bogus
    expect_rc "unknown subcommand exits 2" 2
    run_main install --bogus
    expect_rc "unknown install option exits 2" 2
    run_main install --port
    expect_rc "missing option value exits 2" 2
    run_main install --port 70000 --tsubasa-bin "$FAKE_BIN" --dry-run
    expect_fail "port out of range rejected"
    run_main install --server-host 'bad host!' --tsubasa-bin "$FAKE_BIN" --dry-run
    expect_fail "invalid server host rejected"
    run_main install --device 'bad name' --tsubasa-bin "$FAKE_BIN" --dry-run
    expect_fail "invalid device name rejected"
    run_main --dry-run --version
    expect_ok "--dry-run may precede --version"
    assert_no_file "$STATE_DIR" "argument errors created no state"
}

test_dry_run_fresh() {
    printf '\n[dry-run fresh]\n'
    reset_env
    run_main --dry-run install --tsubasa-bin "$FAKE_BIN"
    expect_ok "dry-run install (local candidate)"
    assert_contains "$TEST_ROOT/last.err" "dry-run: no files, services, rules or sysctl values will be changed" "dry-run announces it changes nothing"
    assert_contains "$TEST_ROOT/last.err" "would verify local candidate" "dry-run describes the binary plan"
    assert_contains "$TEST_ROOT/last.err" "udp/18447 accept" "dry-run describes the nft plan"
    assert_contains "$TEST_ROOT/last.err" "would omit the tunnel DNS forwarder" "dry-run says the optional DNS forwarder will be omitted by default"
    assert_no_file "$TSUBASA_DIR" "dry-run did not create the binary directory"
    assert_no_file "$STATE_DIR" "dry-run did not create state"
    assert_no_file "$TSUBASA_UNIT" "dry-run did not write the service unit"
    assert_no_file "$FIREWALL_UNIT" "dry-run did not write the firewall unit"
    assert_no_file "$DNS_FORWARDER" "dry-run did not write the forwarder script"
    assert_no_file "$DNS_UNIT" "dry-run did not write the forwarder unit"
    assert_no_file "$DNS_ADDR_UNIT" "dry-run did not write the forwarder address unit"
    assert_no_file "$SYSCTL_FILE" "dry-run did not write the sysctl file"
    assert_no_file "$OUT_DIR" "dry-run did not create the out-dir"
    assert_eq "$(cat "$FAKE/ip_forward")" "0" "dry-run did not change ip_forward"
    assert_eq "$(count_calls 'systemctl start')" "0" "dry-run did not start a unit"
    assert_eq "$(count_calls 'nft -f')" "0" "dry-run did not load nft rules"
    assert_eq "$(count_calls 'curl ')" "0" "dry-run did not call curl"

    # A URL dry-run must not download anything.
    run_main --dry-run install --tsubasa-url "https://invalid.example/tsubasa-313.43-linux-amd64.tar.gz"
    expect_ok "dry-run install (URL)"
    assert_contains "$TEST_ROOT/last.err" "would download" "dry-run describes the download plan"
    assert_eq "$(count_calls 'curl ')" "0" "URL dry-run did not download"
    assert_eq "$(count_calls 'wget ')" "0" "URL dry-run did not download via wget"
    assert_no_file "$STATE_DIR" "URL dry-run left no state"

    # The opt-in flag makes the dry-run plan state that it will be installed.
    run_main --dry-run install --tsubasa-bin "$FAKE_BIN" --dns-forwarder
    expect_ok "dry-run install with --dns-forwarder"
    assert_contains "$TEST_ROOT/last.err" "would install and start the tunnel DNS forwarder" "dry-run says the forwarder will be installed when requested"
    assert_no_file "$DNS_FORWARDER" "forwarder dry-run created no forwarder script"
    assert_no_file "$DNS_UNIT" "forwarder dry-run created no forwarder unit"
    assert_no_file "$STATE_DIR" "forwarder dry-run left no state"
}

test_install_and_qr() {
    printf '\n[install / config / QR]\n'
    reset_env
    install_ok --device phone-01
    assert_file "$TSUBASA_UNIT" "service unit written"
    assert_file "$FIREWALL_UNIT" "firewall unit written"
    assert_file "$SYSCTL_FILE" "sysctl file written"
    assert_file "$NFT_FILE" "nft rules file written"
    assert_file "$STATE_FILE" "state file written"
    assert_file "$PEERS_FILE" "peers file written"
    assert_file "$OUT_DIR/phone-01.toml" "client TOML written"
    assert_file "$OUT_DIR/phone-01.png" "QR PNG written"

    assert_eq "$(stat -c '%a' "$OUT_DIR")" "700" "out-dir is 0700"
    assert_eq "$(stat -c '%a' "$OUT_DIR/phone-01.toml")" "600" "client TOML is 0600"
    assert_eq "$(stat -c '%a' "$OUT_DIR/phone-01.png")" "600" "QR PNG is 0600"
    assert_eq "$(stat -c '%a' "$STATE_DIR")" "700" "state dir is 0700"
    assert_eq "$(stat -c '%a' "$DEVICE_DIR")" "700" "devices dir is 0700"
    assert_eq "$(stat -c '%a' "$STATE_FILE")" "600" "state file is 0600"
    assert_eq "$(stat -c '%a' "$PEERS_FILE")" "600" "peers file is 0600"
    assert_eq "$(stat -c '%a' "$DEVICE_DIR/phone-01")" "600" "device credential file is 0600"
    assert_eq "$(stat -c '%a' "$TSUBASA_BIN")" "755" "installed binary is 0755"
    assert_eq "$(stat -c '%a' "$TSUBASA_DIR")" "755" "binary dir is 0755"
    assert_eq "$(sha256sum "$TSUBASA_BIN" | awk '{print $1}')" "$FAKE_BIN_SHA" "installed binary matches pinned fake hash"
    assert_file "$TSUBASA_LICENSE" "LICENSE installed beside tsubasa-tun"
    assert_file "$TSUBASA_NOTICE" "NOTICE installed beside tsubasa-tun"
    assert_eq "$(stat -c '%a' "$TSUBASA_LICENSE")" "644" "LICENSE is 0644"
    assert_eq "$(stat -c '%a' "$TSUBASA_NOTICE")" "644" "NOTICE is 0644"
    assert_contains "$TSUBASA_LICENSE" "PolyForm Noncommercial License 1.0.0" "LICENSE text names PolyForm Noncommercial 1.0.0"
    assert_contains "$TSUBASA_NOTICE" "Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)" "NOTICE carries the upstream Required Notice"
    assert_contains "$STATE_FILE" "TSUBASA_SHA256=$FAKE_BIN_SHA" "state records pinned hash"
    assert_contains "$STATE_FILE" "TSUBASA_VERSION=313.43" "state records pinned version"
    assert_contains "$STATE_FILE" "SERVER_HOST=203.0.113.10" "server host auto-detected"
    assert_contains "$STATE_FILE" "IP_FORWARD_ORIGINAL=0" "original ip_forward recorded"

    assert_contains "$TSUBASA_UNIT" "ExecStart=$TSUBASA_BIN -mode server -listen 0.0.0.0:18447 -tun-addr 10.10.0.1/24 -tun tsubasa-stream -fec -obfs -streams -multi -peers $PEERS_FILE -transport udp -firewall=false" "unit runs tsubasa-tun server with expected flags"
    assert_contains "$TSUBASA_UNIT" "-firewall=false" "unit disables upstream extra firewall table and free-port diversion"
    if grep '^ExecStart=' "$TSUBASA_UNIT" | grep -qF -- " -gateway"; then
        not_ok "ExecStart does not pass -gateway"
    else
        ok "ExecStart does not pass -gateway"
    fi
    assert_not_contains "$TSUBASA_UNIT" "TSUBASA_PASSWORD" "unit has no shared password"
    assert_not_contains "$TSUBASA_UNIT" " -password " "unit has no password flag"
    assert_contains "$TSUBASA_UNIT" "ExecReload=/bin/kill -HUP \$MAINPID" "unit reload sends SIGHUP"
    assert_contains "$TSUBASA_UNIT" "AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW" "unit has TUN capabilities"
    assert_contains "$TSUBASA_UNIT" "DeviceAllow=/dev/net/tun rw" "unit allows the TUN device"

    assert_contains "$NFT_FILE" "table inet tsubasa_stream" "nft table is ours"
    assert_contains "$NFT_FILE" "delete table inet tsubasa_stream" "nft reapply deletes only our table"
    assert_contains "$NFT_FILE" "udp dport 18447 accept" "nft accepts our UDP port"
    assert_contains "$NFT_FILE" "iifname \"tsubasa-stream\" oifname != \"tsubasa-stream\" accept" "nft forwards from our TUN"
    assert_contains "$NFT_FILE" "iifname \"tsubasa-stream\" ip saddr 10.10.0.0/24 oifname != \"tsubasa-stream\" masquerade" "nft masquerades only our subnet"
    assert_not_contains "$NFT_FILE" "flush ruleset" "nft never flushes the ruleset"
    assert_not_contains "$NFT_FILE" "tsubasa_wg" "nft file does not mention the existing WG table"
    assert_contains "$SYSCTL_FILE" "net.ipv4.ip_forward = 1" "sysctl file enables forwarding"
    assert_eq "$(cat "$FAKE/ip_forward")" "1" "live ip_forward is 1"
    assert_eq "$(cat "$FAKE/nft/inet_tsubasa_stream" 2>/dev/null | head -n1)" "#!/usr/sbin/nft -f" "our table was loaded"
    assert_file "$FAKE/tsubasa_tun" "stub TUN interface exists"

    local pw
    pw="$(device_field phone-01 PASSWORD)"
    if [[ "$pw" =~ ^[0-9a-f]{64}$ ]]; then ok "generated password is 256-bit hex"; else not_ok "generated password format"; fi
    assert_contains "$PEERS_FILE" "[phone-01]" "peers file has device section"
    assert_contains "$PEERS_FILE" "ips = [\"10.10.0.2\"]" "peers file has device address"
    assert_contains "$DEVICE_DIR/phone-01" "PASSWORD=$pw" "device file stores the password"
    assert_not_secret "password not in install output" "$pw" "$TEST_ROOT/last.out" "$TEST_ROOT/last.err"
    assert_not_secret "password not in state, unit, nft, sysctl" "$pw" "$STATE_FILE" "$TSUBASA_UNIT" "$FIREWALL_UNIT" "$NFT_FILE" "$SYSCTL_FILE"
    assert_contains "$OUT_DIR/phone-01.toml" "password = \"$pw\"" "client TOML contains the device password"

    # Parse the TOML as Yamabiko's native configuration shape.
    if python3 - "$OUT_DIR/phone-01.toml" "$pw" <<'PY'
import sys, tomllib
path, pw = sys.argv[1], sys.argv[2]
with open(path, "rb") as fh:
    c = tomllib.load(fh)
assert c["password"] == pw
assert c["exits"] == ["main=203.0.113.10:18447"]
assert c["active"] == "main"
assert c["transport"] == "udp"
assert c["tun-addr"] == "10.10.0.2/24"
assert c["dns"] == ["1.1.1.1", "8.8.8.8"]
assert c["fec"]["enabled"] is True
assert c["obfs"]["enabled"] is True
assert c["streams"]["tcp"] is True
assert c["streams"]["udp"] is False
assert set(c) == {
    "password", "exits", "active", "transport", "tun-addr", "dns",
    "fec", "obfs", "streams",
}, "unexpected top-level keys: " + repr(sorted(c))
for key in ("route", "names", "apps", "gateway"):
    assert key not in c, "client policy table must not be generated: " + key
PY
    then ok "client TOML parses with connection fields only (no routing policy tables)"; else not_ok "client TOML fields"; fi

    # The server only hands out connection/transport settings. Routing policy
    # (global / CN-direct / custom) is chosen and merged by the Android App.
    assert_not_contains "$OUT_DIR/phone-01.toml" "[route]" "client TOML has no [route] table"
    assert_not_contains "$OUT_DIR/phone-01.toml" "[names]" "client TOML has no [names] table"
    assert_not_contains "$OUT_DIR/phone-01.toml" "[apps]" "client TOML has no [apps] table"
    assert_not_contains "$OUT_DIR/phone-01.toml" "[gateway]" "client TOML has no [gateway] table"
    assert_not_contains "$OUT_DIR/phone-01.toml" "domestic" "client TOML carries no domestic routing policy"
    assert_not_contains "$OUT_DIR/phone-01.toml" "split" "client TOML carries no split routing policy"

    # Real QR encoder -> real QR decoder -> zlib/base64url -> exact TOML bytes.
    if ((HAVE_ZBAR)); then
        local uri
        uri="$(zbarimg --quiet --raw "$OUT_DIR/phone-01.png" 2>/dev/null | head -n 1 || true)"
        if [[ "$uri" == tsubasa-stream://enroll/v1/* ]]; then ok "QR PNG decodes with zbarimg to the enrollment URI"; else not_ok "QR PNG decode (got ${uri:0:40}...)"; fi
        if python3 - "$uri" "$OUT_DIR/phone-01.toml" <<'PY'
import base64, sys, zlib
uri, path = sys.argv[1], sys.argv[2]
prefix = "tsubasa-stream://enroll/v1/"
assert uri.startswith(prefix)
b64 = uri[len(prefix):]
assert "=" not in b64 and "+" not in b64 and "/" not in b64, "base64url must be unpadded"
raw = base64.urlsafe_b64decode(b64 + "=" * (-len(b64) % 4))
assert raw[:1] == b"\x78", "not an RFC1950 zlib stream"
payload = zlib.decompress(raw)
with open(path, "rb") as fh:
    assert payload == fh.read(), "decoded payload differs from TOML bytes"
assert payload.decode("utf-8")
PY
        then ok "QR payload round-trips to exact TOML bytes (zlib RFC1950, unpadded base64url)"; else not_ok "QR payload round-trip"; fi
    else
        printf '  SKIP zbarimg not installed; QR PNG decode round-trip not executed\n'
    fi

    # Existing shared resources and services must be untouched.
    assert_eq "$(cat "$OPT_ROOT/tsubasa-tun")" "existing shared tsubasa-tun 313.43 (fake stand-in)" "shared /opt/tsubasa/tsubasa-tun untouched"
    assert_eq "$(cat "$FAKE/nft/inet_tsubasa_wg")" "foreign nft table inet tsubasa_wg" "foreign nft table untouched"
    local u
    for u in tsubasa-wg.service tsubasa-test-stream.service sing-box.service; do
        assert_eq "$(cat "$FAKE/units/$u")" "active" "foreign $u remains active"
        assert_file "$FAKE/enabled/$u" "foreign $u remains enabled"
    done
    if grep -qE 'tsubasa-wg|tsubasa-test|sing-box' "$CALLS" 2>/dev/null; then
        not_ok "systemctl/nft calls mention foreign services"
    else
        ok "no command touched foreign services or tables"
    fi

    run_main status
    expect_ok "status succeeds after install"
    assert_contains "$TEST_ROOT/last.out" "phone-01" "status lists device name"
    assert_contains "$TEST_ROOT/last.out" "udp/18447" "status shows the port"
    assert_contains "$TEST_ROOT/last.out" "tsubasa-tun: 313.43 (amd64)" "status shows the installed architecture"
    assert_not_secret "status does not print passwords" "$pw" "$TEST_ROOT/last.out" "$TEST_ROOT/last.err"
    run_main doctor
    expect_ok "doctor passes after install"
    assert_not_secret "doctor does not print passwords" "$pw" "$TEST_ROOT/last.out" "$TEST_ROOT/last.err"
}

test_dns_forwarder_default_off() {
    printf '\n[DNS forwarder: default off]\n'
    reset_env
    run_main install --tsubasa-bin "$FAKE_BIN" --device phone-01
    expect_ok "install without --dns-forwarder succeeds"
    assert_no_file "$DNS_FORWARDER" "default install does not create the forwarder script"
    assert_no_file "$DNS_UNIT" "default install does not create tsubasa-stream-dns.service"
    assert_no_file "$DNS_ADDR_UNIT" "default install does not create tsubasa-stream-dns-addr.service"
    assert_eq "$(count_calls 'tsubasa-stream-dns')" "0" "default install never calls systemctl for the forwarder"
    assert_eq "$(count_calls 'ip addr replace 10.10.0.254/32')" "0" "default install does not add the .254 address"
    assert_contains "$TEST_ROOT/last.err" "DNS forwarder: not installed (optional, off by default)" "install reports that the forwarder was not installed"
    run_main doctor
    expect_ok "doctor passes with the forwarder not installed"
    assert_contains "$TEST_ROOT/last.out" "[ OK ] DNS forwarder not installed (not used by default)" "doctor prints the informational skip line"
    assert_not_contains "$TEST_ROOT/last.out" "[FAIL]" "doctor reports no failure for the absent optional forwarder"
    assert_not_contains "$TEST_ROOT/last.out" "DNS forwarder units are ours" "doctor skips the forwarder ownership check"
    assert_not_contains "$TEST_ROOT/last.out" "DNS forwarder serves no DoT on 853" "doctor skips the forwarder DoT check"

    # Explicit --no-dns-forwarder on a fresh install behaves like the default.
    reset_env
    run_main install --tsubasa-bin "$FAKE_BIN" --no-dns-forwarder --device phone-01
    expect_ok "install --no-dns-forwarder succeeds"
    assert_no_file "$DNS_FORWARDER" "explicit --no-dns-forwarder creates no forwarder script"
    assert_no_file "$DNS_UNIT" "explicit --no-dns-forwarder creates no forwarder unit"
    assert_no_file "$DNS_ADDR_UNIT" "explicit --no-dns-forwarder creates no forwarder address unit"
    run_main doctor
    expect_ok "doctor passes after install --no-dns-forwarder"
}

test_dns_forwarder_explicit() {
    printf '\n[DNS forwarder: explicit --dns-forwarder]\n'
    reset_env
    install_ok --device phone-01
    assert_file "$DNS_FORWARDER" "explicit --dns-forwarder installs the forwarder script"
    assert_file "$DNS_UNIT" "explicit --dns-forwarder installs tsubasa-stream-dns.service"
    assert_file "$DNS_ADDR_UNIT" "explicit --dns-forwarder installs tsubasa-stream-dns-addr.service"
    assert_contains "$DNS_FORWARDER" "# Managed by deploy-tsubasa-stream.sh" "forwarder script carries our marker"
    assert_contains "$DNS_FORWARDER" "Plain UDP-53 forwarder" "forwarder script is the plain UDP-53 relay"
    assert_contains "$DNS_UNIT" "ExecStart=/usr/bin/python3 $DNS_FORWARDER" "forwarder unit runs the installed script"
    assert_contains "$DNS_ADDR_UNIT" "ExecStart=-/sbin/ip addr replace 10.10.0.254/32 dev $TUN_IF" "address unit adds the .254 address"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream-dns.service")" "active" "forwarder service is active after install"
    assert_file "$FAKE/enabled/tsubasa-stream-dns.service" "forwarder service is enabled after install"
    assert_file "$FAKE/dns_addr" "install added the .254 address to the TUN"
    run_main doctor
    expect_ok "doctor passes with the forwarder installed"
    assert_contains "$TEST_ROOT/last.out" "DNS forwarder units are ours" "doctor runs the ownership check when installed"
    assert_contains "$TEST_ROOT/last.out" "DNS forwarder listens on 10.10.0.254:53" "doctor runs the listen check when installed"
    assert_contains "$TEST_ROOT/last.out" "DNS forwarder answers a plain UDP 53 query" "doctor runs the query check when installed"
    assert_contains "$TEST_ROOT/last.out" "DNS forwarder serves no DoT on 853" "doctor runs the DoT check when installed"
    assert_not_contains "$TEST_ROOT/last.out" "DNS forwarder not installed" "doctor does not skip the forwarder when installed"

    # Tampering with the installed forwarder unit must still be detected.
    sed -i 's/Managed by deploy-tsubasa-stream.sh/tampered/' "$DNS_UNIT"
    run_main doctor
    expect_fail "doctor fails when the installed forwarder unit loses our marker"
    assert_contains "$TEST_ROOT/last.out" "DNS forwarder units are ours" "doctor names the forwarder ownership check"
}

test_dns_forwarder_upgrade_keeps() {
    printf '\n[DNS forwarder: upgrade keeps an installed forwarder]\n'
    reset_env
    install_ok --device phone-01
    local fwd_hash unit_hash addr_hash
    fwd_hash="$(sha256sum "$DNS_FORWARDER" | awk '{print $1}')"
    unit_hash="$(sha256sum "$DNS_UNIT" | awk '{print $1}')"
    addr_hash="$(sha256sum "$DNS_ADDR_UNIT" | awk '{print $1}')"
    run_main upgrade --tsubasa-bin "$FAKE_BIN"
    expect_ok "upgrade without a DNS flag succeeds on a forwarder-enabled install"
    assert_file "$DNS_FORWARDER" "upgrade keeps the forwarder script"
    assert_file "$DNS_UNIT" "upgrade keeps the forwarder unit"
    assert_file "$DNS_ADDR_UNIT" "upgrade keeps the forwarder address unit"
    assert_eq "$(sha256sum "$DNS_FORWARDER" | awk '{print $1}')" "$fwd_hash" "forwarder script unchanged by a no-op upgrade"
    assert_eq "$(sha256sum "$DNS_UNIT" | awk '{print $1}')" "$unit_hash" "forwarder unit unchanged by a no-op upgrade"
    assert_eq "$(sha256sum "$DNS_ADDR_UNIT" | awk '{print $1}')" "$addr_hash" "forwarder address unit unchanged by a no-op upgrade"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream-dns.service")" "active" "forwarder service stays active after upgrade"
    assert_file "$FAKE/enabled/tsubasa-stream-dns.service" "forwarder service stays enabled after upgrade"
    run_main doctor
    expect_ok "doctor passes with the forwarder kept"
    assert_contains "$TEST_ROOT/last.out" "DNS forwarder units are ours" "doctor still runs the forwarder checks"
    run_main --dry-run upgrade --tsubasa-bin "$FAKE_BIN"
    expect_ok "dry-run upgrade without a DNS flag succeeds"
    assert_contains "$TEST_ROOT/last.err" "would keep the tunnel DNS forwarder" "dry-run says the installed forwarder will be kept"
}

test_dns_forwarder_upgrade_disable() {
    printf '\n[DNS forwarder: upgrade --no-dns-forwarder removes it]\n'
    reset_env
    install_ok --device phone-01
    run_main --dry-run upgrade --tsubasa-bin "$FAKE_BIN" --no-dns-forwarder
    expect_ok "dry-run upgrade --no-dns-forwarder succeeds"
    assert_contains "$TEST_ROOT/last.err" "would remove the tunnel DNS forwarder" "dry-run says the forwarder will be removed"
    assert_file "$DNS_FORWARDER" "dry-run removal leaves the forwarder script"
    assert_file "$DNS_UNIT" "dry-run removal leaves the forwarder unit"
    assert_file "$FAKE/dns_addr" "dry-run removal leaves the .254 address"

    run_main upgrade --tsubasa-bin "$FAKE_BIN" --no-dns-forwarder
    expect_ok "upgrade --no-dns-forwarder succeeds"
    assert_no_file "$DNS_FORWARDER" "removal deleted the forwarder script"
    assert_no_file "$DNS_UNIT" "removal deleted tsubasa-stream-dns.service"
    assert_no_file "$DNS_ADDR_UNIT" "removal deleted tsubasa-stream-dns-addr.service"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream-dns.service" 2>/dev/null || echo inactive)" "inactive" "removal stopped the forwarder service"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream-dns-addr.service" 2>/dev/null || echo inactive)" "inactive" "removal stopped the forwarder address unit"
    assert_no_file "$FAKE/enabled/tsubasa-stream-dns.service" "removal disabled the forwarder service"
    assert_no_file "$FAKE/enabled/tsubasa-stream-dns-addr.service" "removal disabled the forwarder address unit"
    assert_contains "$CALLS" "ip addr del 10.10.0.254/32 dev $TUN_IF" "removal deletes the .254 address from the TUN"
    assert_no_file "$FAKE/dns_addr" "the .254 address is gone"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream.service")" "active" "main service stays active after forwarder removal"
    run_main doctor
    expect_ok "doctor passes after the forwarder is removed"
    assert_contains "$TEST_ROOT/last.out" "[ OK ] DNS forwarder not installed (not used by default)" "doctor prints the skip line after removal"
    assert_not_contains "$TEST_ROOT/last.out" "[FAIL]" "no failure after forwarder removal"

    # A later upgrade without a flag must not reinstall it (nothing is installed now).
    run_main upgrade --tsubasa-bin "$FAKE_BIN"
    expect_ok "subsequent upgrade without a flag succeeds"
    assert_no_file "$DNS_FORWARDER" "subsequent upgrade does not reinstall the forwarder"
    assert_no_file "$DNS_UNIT" "subsequent upgrade leaves the forwarder unit absent"
    # --dns-forwarder forces it back on.
    run_main upgrade --tsubasa-bin "$FAKE_BIN" --dns-forwarder
    expect_ok "upgrade --dns-forwarder reinstalls the forwarder"
    assert_file "$DNS_FORWARDER" "forced upgrade recreated the forwarder script"
    assert_file "$DNS_UNIT" "forced upgrade recreated the forwarder unit"
    run_main doctor
    expect_ok "doctor passes with the forwarder reinstalled"
}

test_dns_forwarder_remove_rollback() {
    printf '\n[DNS forwarder: rollback of removal]\n'
    reset_env
    install_ok --device phone-01
    TSUBASA_TUN_SHA256_AMD64="$FAKE_BIN2_SHA"
    : >"$FAKE/fail_systemctl_restart_tsubasa-stream.service"
    run_main upgrade --tsubasa-bin "$FAKE_BIN2" --no-dns-forwarder
    expect_fail "upgrade that removes the forwarder fails when the main restart fails"
    TSUBASA_TUN_SHA256_AMD64="$FAKE_BIN_SHA"
    assert_file "$DNS_FORWARDER" "rollback restored the forwarder script"
    assert_file "$DNS_UNIT" "rollback restored the forwarder unit"
    assert_file "$DNS_ADDR_UNIT" "rollback restored the forwarder address unit"
    assert_contains "$DNS_FORWARDER" "# Managed by deploy-tsubasa-stream.sh" "restored forwarder script is still marked"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream-dns.service" 2>/dev/null || echo inactive)" "active" "rollback restarted the previously active forwarder service"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream-dns-addr.service" 2>/dev/null || echo inactive)" "active" "rollback restarted the previously active forwarder address unit"
    assert_file "$FAKE/enabled/tsubasa-stream-dns.service" "rollback re-enabled the forwarder service"
    assert_file "$FAKE/enabled/tsubasa-stream-dns-addr.service" "rollback re-enabled the forwarder address unit"
    assert_file "$FAKE/dns_addr" "rollback restored the .254 address"
    run_main doctor
    expect_ok "doctor passes after the forwarder-removal rollback"
}

test_dns_forwarder_ownership() {
    printf '\n[DNS forwarder: ownership protection]\n'
    # A non-owned forwarder file blocks --dns-forwarder and is never overwritten.
    reset_env
    run_main install --tsubasa-bin "$FAKE_BIN" --device phone-01
    expect_ok "baseline install without the forwarder succeeds"
    printf '#!/bin/sh\n# foreign forwarder, not ours\n' >"$DNS_FORWARDER"
    local foreign_hash
    foreign_hash="$(sha256sum "$DNS_FORWARDER" | awk '{print $1}')"
    run_main install --tsubasa-bin "$FAKE_BIN" --dns-forwarder
    expect_fail "install --dns-forwarder refuses a non-owned forwarder file"
    assert_eq "$(sha256sum "$DNS_FORWARDER" | awk '{print $1}')" "$foreign_hash" "non-owned forwarder file unchanged by the refusal"
    assert_no_file "$DNS_UNIT" "refusal created no forwarder unit"
    assert_no_file "$DNS_ADDR_UNIT" "refusal created no forwarder address unit"

    # --no-dns-forwarder removes only our marked artifacts and leaves the foreign file.
    run_main upgrade --tsubasa-bin "$FAKE_BIN" --no-dns-forwarder
    expect_ok "upgrade --no-dns-forwarder succeeds with a non-owned forwarder file"
    assert_eq "$(sha256sum "$DNS_FORWARDER" | awk '{print $1}')" "$foreign_hash" "non-owned forwarder file is byte-identical after removal"
    assert_contains "$TEST_ROOT/last.err" "left $DNS_FORWARDER untouched (no marker from this script)" "script warns that the non-owned forwarder file was left"
    assert_no_file "$DNS_UNIT" "owned forwarder unit is absent"

    # A foreign unit file is likewise never deleted or overwritten.
    reset_env
    install_ok --device phone-01
    printf '[Unit]\nDescription=foreign dns unit\n' >"$DNS_UNIT"
    local foreign_unit_hash
    foreign_unit_hash="$(sha256sum "$DNS_UNIT" | awk '{print $1}')"
    run_main upgrade --tsubasa-bin "$FAKE_BIN" --no-dns-forwarder
    expect_ok "upgrade --no-dns-forwarder succeeds with a non-owned unit file"
    assert_eq "$(sha256sum "$DNS_UNIT" | awk '{print $1}')" "$foreign_unit_hash" "non-owned forwarder unit is not deleted"
    assert_no_file "$DNS_ADDR_UNIT" "owned forwarder address unit still removed"
    assert_no_file "$DNS_FORWARDER" "owned forwarder script still removed"

    # Uninstall also removes only our marked files.
    reset_env
    install_ok --device phone-01
    printf 'foreign forwarder file\n' >"$DNS_FORWARDER"
    run_main uninstall
    expect_ok "uninstall succeeds with a non-owned forwarder file"
    assert_eq "$(cat "$DNS_FORWARDER")" "foreign forwarder file" "uninstall leaves the non-owned forwarder file"
    assert_no_file "$DNS_UNIT" "uninstall still removes the owned forwarder unit"
    assert_no_file "$DNS_ADDR_UNIT" "uninstall still removes the owned forwarder address unit"
}

test_archive_licenses() {
    printf '\n[archive LICENSE/NOTICE extraction]\n'
    reset_env
    local staging="$TEST_ROOT/archive-stage/tsubasa-313.43-linux-amd64"
    local archive="$TEST_ROOT/fake/release-with-license.tar.gz"
    rm -rf -- "$TEST_ROOT/archive-stage" "$archive"
    mkdir -p "$staging"
    cp -- "$FAKE_BIN" "$staging/tsubasa-tun"
    chmod 755 "$staging/tsubasa-tun"
    printf '# PolyForm Noncommercial License 1.0.0\nUPSTREAM ARCHIVE LICENSE MARKER\n' >"$staging/LICENSE"
    printf 'Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)\nUPSTREAM ARCHIVE NOTICE MARKER\n' >"$staging/NOTICE"
    tar -czf "$archive" -C "$TEST_ROOT/archive-stage" tsubasa-313.43-linux-amd64
    run_main install --tsubasa-url "file://$archive" --device phone-01 --dns-forwarder
    expect_ok "install from a release archive succeeds (offline file:// via curl stub)"
    assert_contains "$TSUBASA_LICENSE" "UPSTREAM ARCHIVE LICENSE MARKER" "LICENSE is taken from the archive"
    assert_contains "$TSUBASA_NOTICE" "UPSTREAM ARCHIVE NOTICE MARKER" "NOTICE is taken from the archive"
    assert_eq "$(stat -c '%a' "$TSUBASA_LICENSE")" "644" "archive LICENSE is 0644"
    assert_eq "$(stat -c '%a' "$TSUBASA_NOTICE")" "644" "archive NOTICE is 0644"
    assert_eq "$(sha256sum "$TSUBASA_BIN" | awk '{print $1}')" "$FAKE_BIN_SHA" "archive member binary installed"
    run_main doctor
    expect_ok "doctor passes with archive licenses"
}

test_idempotent() {
    printf '\n[idempotent install]\n'
    reset_env
    install_ok --device phone-01
    local st1 pr1 to1 pw1 restarts
    st1="$(sha256sum "$STATE_FILE" | awk '{print $1}')"
    pr1="$(sha256sum "$PEERS_FILE" | awk '{print $1}')"
    to1="$(sha256sum "$OUT_DIR/phone-01.toml" | awk '{print $1}')"
    pw1="$(device_field phone-01 PASSWORD)"
    restarts="$(count_calls 'systemctl restart')"
    install_ok --device phone-01
    assert_eq "$(sha256sum "$STATE_FILE" | awk '{print $1}')" "$st1" "second install leaves state byte-identical"
    assert_eq "$(sha256sum "$PEERS_FILE" | awk '{print $1}')" "$pr1" "second install leaves peers byte-identical"
    assert_eq "$(sha256sum "$OUT_DIR/phone-01.toml" | awk '{print $1}')" "$to1" "second install leaves client TOML byte-identical"
    assert_eq "$(device_field phone-01 PASSWORD)" "$pw1" "password is not rotated by re-install"
    assert_eq "$(device_count)" "1" "re-install does not add a device"
    assert_eq "$(count_calls 'systemctl restart')" "$restarts" "second install does not restart a healthy unchanged service"
    assert_eq "$(cat "$FAKE/ip_forward")" "1" "ip_forward remains 1"
    run_main doctor
    expect_ok "doctor still passes after re-install"
}

test_new_device() {
    printf '\n[new-device]\n'
    reset_env
    install_ok --device phone-01
    local pw1 to1
    pw1="$(device_field phone-01 PASSWORD)"
    to1="$(sha256sum "$OUT_DIR/phone-01.toml" | awk '{print $1}')"
    run_main new-device tablet
    expect_ok "new-device tablet succeeds"
    assert_file "$DEVICE_DIR/tablet" "tablet credential file exists"
    assert_contains "$DEVICE_DIR/tablet" "ADDRESS=10.10.0.3" "tablet gets next free address"
    assert_contains "$PEERS_FILE" "[tablet]" "peers file has tablet section"
    assert_file "$OUT_DIR/tablet.toml" "tablet TOML written"
    assert_file "$OUT_DIR/tablet.png" "tablet PNG written"
    assert_eq "$(stat -c '%a' "$OUT_DIR/tablet.toml")" "600" "tablet TOML is 0600"
    assert_eq "$(stat -c '%a' "$OUT_DIR/tablet.png")" "600" "tablet PNG is 0600"
    local pw2
    pw2="$(device_field tablet PASSWORD)"
    if [[ "$pw2" =~ ^[0-9a-f]{64}$ && "$pw2" != "$pw1" ]]; then ok "tablet has its own distinct 256-bit password"; else not_ok "tablet password distinct"; fi
    assert_contains "$OUT_DIR/tablet.toml" 'tun-addr = "10.10.0.3/24"' "tablet TOML has its own tunnel address"
    assert_not_contains "$OUT_DIR/tablet.toml" "[route]" "tablet TOML has no [route] table"
    assert_not_contains "$OUT_DIR/tablet.toml" "[names]" "tablet TOML has no [names] table"
    assert_not_contains "$OUT_DIR/tablet.toml" "[apps]" "tablet TOML has no [apps] table"
    assert_eq "$(sha256sum "$OUT_DIR/phone-01.toml" | awk '{print $1}')" "$to1" "existing device config unchanged"
    assert_eq "$(device_field phone-01 PASSWORD)" "$pw1" "existing device password unchanged"
    assert_eq "$(count_calls 'systemctl reload tsubasa-stream.service')" "1" "server reloaded once for the new device"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream.service")" "active" "service active after reload"
    assert_eq "$(cat "$FAKE/peers_reloaded" 2>/dev/null)" "$(sha256sum "$PEERS_FILE" | awk '{print $1}')" "reload saw the new peers file"
    assert_not_secret "new-device output does not print passwords" "$pw2" "$TEST_ROOT/last.out" "$TEST_ROOT/last.err"

    run_main new-device tablet
    expect_fail "duplicate device name is refused"
    assert_eq "$(device_count)" "2" "duplicate attempt added no device"

    run_main --dry-run new-device watch
    expect_ok "new-device --dry-run succeeds"
    assert_contains "$TEST_ROOT/last.err" "dry-run: would add device 'watch' at 10.10.0.4" "dry-run plans the next address"
    assert_no_file "$DEVICE_DIR/watch" "new-device dry-run created no credential file"
    assert_no_file "$OUT_DIR/watch.toml" "new-device dry-run created no TOML"
    assert_no_file "$OUT_DIR/watch.png" "new-device dry-run created no PNG"
    assert_eq "$(count_calls 'systemctl reload tsubasa-stream.service')" "1" "new-device dry-run did not reload"

    run_main show-qr
    expect_rc "show-qr without a name with two devices exits 2" 2
    run_main show-qr tablet
    expect_ok "show-qr tablet succeeds"
    assert_contains "$TEST_ROOT/last.err" "QR for device tablet" "show-qr identifies the device on stderr"
    assert_not_secret "show-qr terminal output does not print the password literally" "$pw2" "$TEST_ROOT/last.out" "$TEST_ROOT/last.err"
    run_main new-device
    expect_ok "new-device without a name succeeds"
    assert_file "$DEVICE_DIR/phone-02" "automatic device name phone-02"
    assert_contains "$DEVICE_DIR/phone-02" "ADDRESS=10.10.0.4" "automatic device gets next address"
    run_main doctor
    expect_ok "doctor passes with multiple devices"
}

test_upgrade() {
    printf '\n[upgrade]\n'
    reset_env
    install_ok --device phone-01
    local pw to1 st1
    pw="$(device_field phone-01 PASSWORD)"
    to1="$(sha256sum "$OUT_DIR/phone-01.toml" | awk '{print $1}')"
    st1="$(sha256sum "$STATE_FILE" | awk '{print $1}')"

    run_main upgrade --tsubasa-bin "$FAKE_BIN"
    expect_ok "upgrade to the already-installed pinned build succeeds"
    assert_eq "$(sha256sum "$STATE_FILE" | awk '{print $1}')" "$st1" "no-op upgrade leaves state byte-identical"
    assert_eq "$(count_calls 'systemctl restart')" "0" "no-op upgrade does not restart the service"
    assert_eq "$(device_field phone-01 PASSWORD)" "$pw" "no-op upgrade preserves password"

    # A different pinned build (same 313.43 version string) replaces the binary.
    TSUBASA_TUN_SHA256_AMD64="$FAKE_BIN2_SHA"
    run_main upgrade --tsubasa-bin "$FAKE_BIN2"
    expect_ok "upgrade replaces the binary with the newly pinned build"
    assert_eq "$(sha256sum "$TSUBASA_BIN" | awk '{print $1}')" "$FAKE_BIN2_SHA" "installed binary is the new pinned build"
    assert_contains "$STATE_FILE" "TSUBASA_SHA256=$FAKE_BIN2_SHA" "state records the new pinned hash"
    assert_eq "$(device_field phone-01 PASSWORD)" "$pw" "upgrade preserves the device password"
    assert_eq "$(sha256sum "$OUT_DIR/phone-01.toml" | awk '{print $1}')" "$to1" "upgrade preserves client TOML"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream.service")" "active" "service active after upgrade"
    if (( $(count_calls 'systemctl restart') >= 1 )); then ok "upgrade restarted the service"; else not_ok "upgrade did not restart the service"; fi

    # Rollback: a restart failure during upgrade restores the old binary/state
    # and restarts the previously active service with the old build.
    TSUBASA_TUN_SHA256_AMD64="$FAKE_BIN3_SHA"
    : >"$FAKE/fail_systemctl_restart_tsubasa-stream.service"
    run_main upgrade --tsubasa-bin "$FAKE_BIN3"
    expect_fail "upgrade fails when the service restart fails"
    assert_eq "$(sha256sum "$TSUBASA_BIN" | awk '{print $1}')" "$FAKE_BIN2_SHA" "failed upgrade restored the old binary"
    assert_contains "$STATE_FILE" "TSUBASA_SHA256=$FAKE_BIN2_SHA" "failed upgrade restored the old state"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream.service")" "active" "failed upgrade left the old service active again"
    assert_eq "$(device_field phone-01 PASSWORD)" "$pw" "failed upgrade preserved device password"
    assert_eq "$(device_count)" "1" "failed upgrade preserved device count"
    assert_contains "$TEST_ROOT/last.err" "rollback finished" "rollback reported completion"
    assert_no_file "$FAKE/fail_systemctl_restart_tsubasa-stream.service" "failure hook consumed"
    run_main doctor
    expect_ok "doctor passes after rollback"
    TSUBASA_TUN_SHA256_AMD64="$FAKE_BIN_SHA"
}

test_cross_version_upgrade() {
    printf '\n[cross-version upgrade (312.25 state -> 313.43 pin)]\n'
    reset_env
    install_ok --device phone-01
    local pw to1
    pw="$(device_field phone-01 PASSWORD)"
    to1="$(sha256sum "$OUT_DIR/phone-01.toml" | awk '{print $1}')"

    # Simulate an existing 312.25 deployment: state and installed binary still on
    # the old build, unit without -firewall=false.
    sed -i 's/^TSUBASA_VERSION=313\.33$/TSUBASA_VERSION=312.25/' "$STATE_FILE"
    printf 'old 312.25 binary bytes\n' >"$TSUBASA_BIN"
    chmod 755 "$TSUBASA_BIN"
    sed -i 's/ -firewall=false$//' "$TSUBASA_UNIT"

    run_main doctor
    expect_fail "doctor reports version mismatch on old 312.25 deployment"
    assert_contains "$TEST_ROOT/last.out" "state records script version" "doctor names the failing state version check"

    run_main upgrade --dry-run
    expect_ok "cross-version upgrade --dry-run succeeds on 312.25 state"

    run_main upgrade --tsubasa-bin "$FAKE_BIN"
    expect_ok "cross-version upgrade from 312.25 state succeeds"
    assert_eq "$(sha256sum "$TSUBASA_BIN" | awk '{print $1}')" "$FAKE_BIN_SHA" "upgrade replaced the 312.25 binary with 313.43"
    assert_contains "$STATE_FILE" "TSUBASA_VERSION=313.43" "upgrade updated state TSUBASA_VERSION to 313.43"
    assert_contains "$STATE_FILE" "TSUBASA_SHA256=$FAKE_BIN_SHA" "state records pinned SHA-256"
    assert_contains "$TSUBASA_UNIT" "-firewall=false" "upgrade wrote the hardened ExecStart with -firewall=false"
    assert_eq "$(device_field phone-01 PASSWORD)" "$pw" "cross-version upgrade preserves device password"
    assert_eq "$(sha256sum "$OUT_DIR/phone-01.toml" | awk '{print $1}')" "$to1" "cross-version upgrade preserves client TOML bytes"
    run_main doctor
    expect_ok "doctor passes after cross-version upgrade"
}

test_rollback_fresh() {
    printf '\n[rollback: fresh install]\n'
    reset_env
    : >"$FAKE/fail_systemctl_start_tsubasa-stream.service"
    run_main install --tsubasa-bin "$FAKE_BIN" --dns-forwarder
    expect_fail "fresh install fails when the service cannot start"
    assert_no_file "$STATE_DIR" "rollback removed state dir"
    assert_no_file "$TSUBASA_LICENSE" "rollback removed LICENSE"
    assert_no_file "$TSUBASA_NOTICE" "rollback removed NOTICE"
    assert_no_file "$TSUBASA_DIR" "rollback removed binary dir"
    assert_no_file "$OPT_ROOT/tsubasa-stream" "rollback removed managed binary path"
    assert_no_file "$TSUBASA_UNIT" "rollback removed service unit"
    assert_no_file "$FIREWALL_UNIT" "rollback removed firewall unit"
    assert_no_file "$DNS_UNIT" "rollback removed forwarder unit"
    assert_no_file "$DNS_ADDR_UNIT" "rollback removed forwarder address unit"
    assert_no_file "$DNS_FORWARDER" "rollback removed forwarder script"
    assert_no_file "$SYSCTL_FILE" "rollback removed sysctl file"
    assert_no_file "$OUT_DIR" "rollback removed out-dir"
    assert_eq "$(cat "$FAKE/ip_forward")" "0" "rollback restored ip_forward=0"
    assert_no_file "$FAKE/nft/inet_tsubasa_stream" "rollback removed the nft table it created"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream-firewall.service" 2>/dev/null || echo inactive)" "inactive" "rollback stopped firewall unit"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream.service" 2>/dev/null || echo inactive)" "inactive" "service not active"
    assert_no_file "$FAKE/enabled/tsubasa-stream-firewall.service" "rollback disabled firewall unit"
    assert_no_file "$FAKE/enabled/tsubasa-stream.service" "rollback disabled service unit"
    assert_file "$FAKE/nft/inet_tsubasa_wg" "foreign nft table still present"
    assert_eq "$(cat "$OPT_ROOT/tsubasa-tun")" "existing shared tsubasa-tun 313.43 (fake stand-in)" "shared binary untouched"
    assert_no_file "$OPT_ROOT/tsubasa-stream" "foreign /opt/tsubasa preserved without our subdir"
    assert_eq "$(cat "$FAKE/units/sing-box.service")" "active" "foreign sing-box untouched"

    # Rollback after the service started, when QR generation fails.
    reset_env
    FAIL_QR=1
    run_main install --tsubasa-bin "$FAKE_BIN" --dns-forwarder
    FAIL_QR=0
    expect_fail "fresh install fails when QR generation fails"
    assert_no_file "$STATE_DIR" "QR-failure rollback removed state dir"
    assert_no_file "$TSUBASA_DIR" "QR-failure rollback removed binary dir"
    assert_no_file "$TSUBASA_UNIT" "QR-failure rollback removed service unit"
    assert_no_file "$OUT_DIR" "QR-failure rollback removed out-dir"
    assert_no_file "$FAKE/nft/inet_tsubasa_stream" "QR-failure rollback removed our nft table"
    assert_eq "$(cat "$FAKE/ip_forward")" "0" "QR-failure rollback restored ip_forward"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream.service" 2>/dev/null || echo inactive)" "inactive" "QR-failure rollback stopped the service"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream-firewall.service" 2>/dev/null || echo inactive)" "inactive" "QR-failure rollback stopped firewall unit"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream-dns.service" 2>/dev/null || echo inactive)" "inactive" "QR-failure rollback stopped the forwarder service"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream-dns-addr.service" 2>/dev/null || echo inactive)" "inactive" "QR-failure rollback stopped the forwarder address unit"
    assert_no_file "$FAKE/enabled/tsubasa-stream-dns.service" "QR-failure rollback disabled the forwarder service"
    assert_no_file "$DNS_FORWARDER" "QR-failure rollback removed the forwarder script"
    assert_no_file "$DNS_UNIT" "QR-failure rollback removed the forwarder unit"
    assert_no_file "$DNS_ADDR_UNIT" "QR-failure rollback removed the forwarder address unit"
    assert_file "$FAKE/nft/inet_tsubasa_wg" "foreign nft table still present after QR rollback"
    assert_contains "$TEST_ROOT/last.err" "rollback finished" "QR-failure rollback reported completion"
}

test_rollback_new_device() {
    printf '\n[rollback: new-device reload]\n'
    reset_env
    install_ok --device phone-01
    local peers1 pw1
    peers1="$(sha256sum "$PEERS_FILE" | awk '{print $1}')"
    pw1="$(device_field phone-01 PASSWORD)"
    : >"$FAKE/fail_systemctl_reload_tsubasa-stream.service"
    run_main new-device tablet
    expect_fail "new-device fails when the server reload fails"
    assert_no_file "$DEVICE_DIR/tablet" "failed new-device removed the new device credential file"
    assert_eq "$(sha256sum "$PEERS_FILE" | awk '{print $1}')" "$peers1" "failed new-device restored peers.toml"
    assert_no_file "$OUT_DIR/tablet.toml" "failed new-device left no tablet TOML"
    assert_no_file "$OUT_DIR/tablet.png" "failed new-device left no tablet PNG"
    assert_eq "$(device_field phone-01 PASSWORD)" "$pw1" "failed new-device preserved existing password"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream.service")" "active" "service still active after failed new-device"
    assert_eq "$(cat "$FAKE/peers_reloaded" 2>/dev/null)" "$peers1" "rollback reloaded the old peers file"
    assert_file "$OUT_DIR/phone-01.toml" "existing client TOML still present"
    run_main doctor
    expect_ok "doctor passes after new-device rollback"
}

test_conflicts() {
    printf '\n[conflict / ownership protection]\n'
    # Foreign unit file with the same name.
    reset_env
    mkdir -p "$SYSTEMD_DIR"
    printf '[Unit]\nDescription=foreign\n' >"$TSUBASA_UNIT"
    run_main install --tsubasa-bin "$FAKE_BIN"
    expect_fail "install refuses a foreign tsubasa-stream.service"
    assert_contains "$TSUBASA_UNIT" "Description=foreign" "foreign unit file unchanged"
    assert_no_file "$STATE_DIR" "foreign unit refusal left no state"
    assert_eq "$(cat "$FAKE/ip_forward")" "0" "foreign unit refusal left ip_forward unchanged"

    # Foreign nft table with our table name.
    reset_env
    printf 'foreign tsubasa_stream table\n' >"$FAKE/nft/inet_tsubasa_stream"
    run_main install --tsubasa-bin "$FAKE_BIN"
    expect_fail "install refuses a foreign nft table inet tsubasa_stream"
    assert_eq "$(cat "$FAKE/nft/inet_tsubasa_stream")" "foreign tsubasa_stream table" "foreign nft table unchanged"
    assert_no_file "$STATE_DIR" "foreign nft refusal left no state"

    # Foreign UDP listener on our port.
    reset_env
    printf 'UNCONN 0 0 0.0.0.0:18447 0.0.0.0:*\n' >"$FAKE/udp_foreign"
    run_main install --tsubasa-bin "$FAKE_BIN"
    expect_fail "install refuses an occupied UDP port"
    assert_contains "$TEST_ROOT/last.err" "UDP 18447 is already in use" "port conflict is explained"
    assert_no_file "$STATE_DIR" "port conflict left no state"
    assert_eq "$(cat "$FAKE/ip_forward")" "0" "port conflict left ip_forward unchanged"
    assert_no_file "$FAKE/tsubasa_tun" "port conflict did not create a TUN interface"

    # Foreign binary at our managed path without state.
    reset_env
    mkdir -p "$TSUBASA_DIR"
    printf 'foreign binary\n' >"$TSUBASA_BIN"
    chmod 755 "$TSUBASA_BIN"
    run_main install --tsubasa-bin "$FAKE_BIN"
    expect_fail "install refuses a foreign binary at the managed path"
    assert_eq "$(cat "$TSUBASA_BIN")" "foreign binary" "foreign managed-path binary unchanged"
    assert_no_file "$STATE_DIR" "foreign binary refusal left no state"

    # Symlinked managed unit is refused, not followed.
    reset_env
    mkdir -p "$SYSTEMD_DIR"
    printf 'target\n' >"$TEST_ROOT/etc/target"
    ln -s "$TEST_ROOT/etc/target" "$TSUBASA_UNIT"
    run_main install --tsubasa-bin "$FAKE_BIN"
    expect_fail "install refuses a symlinked service unit"
    assert_eq "$(cat "$TEST_ROOT/etc/target")" "target" "symlink target unchanged"
    assert_no_file "$STATE_DIR" "symlink refusal left no state"

    # A foreign TUN interface with our name.
    reset_env
    : >"$FAKE/iface_tsubasa-stream"
    run_main install --tsubasa-bin "$FAKE_BIN"
    expect_fail "install refuses a foreign interface named tsubasa-stream"
    assert_no_file "$STATE_DIR" "interface conflict left no state"
    assert_eq "$(cat "$FAKE/ip_forward")" "0" "interface conflict left ip_forward unchanged"

    # A candidate that does not match the pinned hash is refused before install.
    reset_env
    run_main install --tsubasa-bin "$FAKE_BIN2"
    expect_fail "candidate with a non-pinned SHA-256 is refused"
    assert_no_file "$STATE_DIR" "hash mismatch left no state"
    assert_eq "$(cat "$OPT_ROOT/tsubasa-tun")" "existing shared tsubasa-tun 313.43 (fake stand-in)" "hash mismatch left shared binary untouched"
}

test_overrides() {
    printf '\n[port / host / out-dir overrides]\n'
    reset_env
    local alt_out="$TEST_ROOT/root/alt-configs"
    run_main install --tsubasa-bin "$FAKE_BIN" --port 18448 --server-host vpn.example.net --out-dir "$alt_out" --device laptop --dns-forwarder
    expect_ok "install with overrides succeeds"
    assert_contains "$TSUBASA_UNIT" "-listen 0.0.0.0:18448 " "unit uses overridden port"
    assert_contains "$NFT_FILE" "udp dport 18448 accept" "nft uses overridden port"
    assert_contains "$alt_out/laptop.toml" 'exits = ["main=vpn.example.net:18448"]' "client TOML uses overridden host and port"
    assert_not_contains "$alt_out/laptop.toml" "[route]" "overridden client TOML has no [route] table"
    assert_not_contains "$alt_out/laptop.toml" "[names]" "overridden client TOML has no [names] table"
    assert_contains "$STATE_FILE" "LISTEN_PORT=18448" "state stores overridden port"
    assert_contains "$STATE_FILE" "SERVER_HOST=vpn.example.net" "state stores overridden host"
    assert_contains "$STATE_FILE" "OUT_DIR=$alt_out" "state stores overridden out-dir"
    assert_no_file "$DEFAULT_OUT_DIR" "default out-dir was not created when overridden"
    run_main doctor
    expect_ok "doctor passes with overrides"
    run_main status
    expect_ok "status works with overrides"
    assert_contains "$TEST_ROOT/last.out" "vpn.example.net" "status shows overridden host"
}

test_uninstall() {
    printf '\n[uninstall]\n'
    reset_env
    install_ok --device phone-01
    run_main new-device tablet
    expect_ok "second device for uninstall test"
    local pw toml_hash png_hash
    pw="$(device_field phone-01 PASSWORD)"
    toml_hash="$(sha256sum "$OUT_DIR/phone-01.toml" | awk '{print $1}')"
    png_hash="$(sha256sum "$OUT_DIR/phone-01.png" | awk '{print $1}')"

    # Uninstall dry-run changes nothing.
    run_main --dry-run uninstall
    expect_ok "uninstall --dry-run succeeds"
    assert_contains "$TEST_ROOT/last.err" "dry-run: no changes will be made" "uninstall dry-run announces no changes"
    assert_file "$STATE_FILE" "uninstall dry-run kept state"
    assert_file "$TSUBASA_UNIT" "uninstall dry-run kept service unit"
    assert_file "$DNS_FORWARDER" "uninstall dry-run kept the forwarder script"
    assert_file "$DNS_UNIT" "uninstall dry-run kept the forwarder unit"
    assert_file "$DNS_ADDR_UNIT" "uninstall dry-run kept the forwarder address unit"
    assert_file "$FAKE/dns_addr" "uninstall dry-run kept the .254 address"
    assert_eq "$(cat "$FAKE/ip_forward")" "1" "uninstall dry-run kept ip_forward"

    run_main uninstall
    expect_ok "uninstall succeeds"
    assert_no_file "$TSUBASA_UNIT" "service unit removed"
    assert_no_file "$FIREWALL_UNIT" "firewall unit removed"
    assert_no_file "$SYSCTL_FILE" "sysctl file removed"
    assert_no_file "$STATE_DIR" "state dir removed"
    assert_no_file "$TSUBASA_DIR" "binary dir removed"
    assert_no_file "$TSUBASA_LICENSE" "LICENSE removed with the managed binary dir"
    assert_no_file "$TSUBASA_NOTICE" "NOTICE removed with the managed binary dir"
    assert_no_file "$DNS_FORWARDER" "forwarder script removed by uninstall"
    assert_no_file "$DNS_UNIT" "forwarder unit removed by uninstall"
    assert_no_file "$DNS_ADDR_UNIT" "forwarder address unit removed by uninstall"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream-dns.service" 2>/dev/null || echo inactive)" "inactive" "forwarder service stopped by uninstall"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream-dns-addr.service" 2>/dev/null || echo inactive)" "inactive" "forwarder address unit stopped by uninstall"
    assert_no_file "$FAKE/enabled/tsubasa-stream-dns.service" "forwarder service disabled by uninstall"
    assert_no_file "$FAKE/enabled/tsubasa-stream-dns-addr.service" "forwarder address unit disabled by uninstall"
    assert_contains "$CALLS" "ip addr del 10.10.0.254/32 dev $TUN_IF" "uninstall deletes the .254 address from the TUN"
    assert_no_file "$FAKE/dns_addr" "uninstall removed the .254 address"
    assert_no_file "$FAKE/nft/inet_tsubasa_stream" "our nft table removed"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream.service" 2>/dev/null || echo inactive)" "inactive" "service stopped"
    assert_eq "$(cat "$FAKE/units/tsubasa-stream-firewall.service" 2>/dev/null || echo inactive)" "inactive" "firewall unit stopped"
    assert_no_file "$FAKE/enabled/tsubasa-stream.service" "service disabled"
    assert_no_file "$FAKE/enabled/tsubasa-stream-firewall.service" "firewall unit disabled"
    assert_eq "$(cat "$FAKE/ip_forward")" "0" "ip_forward restored to original 0"
    assert_file "$OUT_DIR/phone-01.toml" "client TOML is intentionally left for manual destruction"
    assert_file "$OUT_DIR/phone-01.png" "client PNG is intentionally left for manual destruction"
    assert_eq "$(sha256sum "$OUT_DIR/phone-01.toml" | awk '{print $1}')" "$toml_hash" "left client TOML unchanged"
    assert_eq "$(sha256sum "$OUT_DIR/phone-01.png" | awk '{print $1}')" "$png_hash" "left client PNG unchanged"
    assert_eq "$(cat "$OPT_ROOT/tsubasa-tun")" "existing shared tsubasa-tun 313.43 (fake stand-in)" "shared /opt/tsubasa/tsubasa-tun untouched by uninstall"
    assert_eq "$(cat "$FAKE/nft/inet_tsubasa_wg")" "foreign nft table inet tsubasa_wg" "foreign nft table untouched by uninstall"
    local u
    for u in tsubasa-wg.service tsubasa-test-stream.service sing-box.service; do
        assert_eq "$(cat "$FAKE/units/$u")" "active" "foreign $u still active after uninstall"
        assert_file "$FAKE/enabled/$u" "foreign $u still enabled after uninstall"
    done
    assert_contains "$TEST_ROOT/last.err" "exported client configs in $OUT_DIR were NOT removed" "uninstall warns that client configs remain"
    assert_not_secret "uninstall output does not print passwords" "$pw" "$TEST_ROOT/last.out" "$TEST_ROOT/last.err"

    run_main status
    expect_rc "status after uninstall exits 1" 1
    assert_contains "$TEST_ROOT/last.err" "not installed" "status reports not installed"
    run_main uninstall
    expect_ok "second uninstall is idempotent"
    assert_contains "$TEST_ROOT/last.err" "nothing to remove" "second uninstall finds nothing to remove"
    assert_eq "$(cat "$OPT_ROOT/tsubasa-tun")" "existing shared tsubasa-tun 313.43 (fake stand-in)" "second uninstall still leaves shared binary"
    assert_file "$OUT_DIR/phone-01.toml" "second uninstall leaves client configs"
    assert_eq "$(cat "$FAKE/ip_forward")" "0" "second uninstall leaves ip_forward 0"
}

test_uninstall_forward_original_one() {
    printf '\n[uninstall: pre-existing forwarding]\n'
    reset_env
    printf '1\n' >"$FAKE/ip_forward"
    install_ok --device phone-01
    assert_contains "$STATE_FILE" "IP_FORWARD_ORIGINAL=1" "original ip_forward=1 recorded"
    assert_eq "$(cat "$FAKE/ip_forward")" "1" "ip_forward remains 1"
    run_main uninstall
    expect_ok "uninstall with original ip_forward=1 succeeds"
    assert_eq "$(cat "$FAKE/ip_forward")" "1" "uninstall leaves ip_forward=1 when it was already 1"
    assert_contains "$TEST_ROOT/last.err" "already 1 before install; left unchanged" "uninstall explains why forwarding was not turned off"

    # Another sysctl configuration enabling forwarding also prevents restore.
    reset_env
    install_ok --device phone-01
    FAKE_OTHER_FORWARD=1
    run_main uninstall
    FAKE_OTHER_FORWARD=0
    expect_ok "uninstall with another forwarding config succeeds"
    assert_eq "$(cat "$FAKE/ip_forward")" "1" "ip_forward stays 1 when another sysctl config enables it"
    assert_contains "$TEST_ROOT/last.err" "another sysctl configuration enables it" "uninstall explains other forwarding config"
}

test_doctor_detects_tamper() {
    printf '\n[doctor tamper detection]\n'
    reset_env
    install_ok --device phone-01
    sed -i 's/ -streams / /' "$TSUBASA_UNIT"
    run_main doctor
    expect_fail "doctor fails when the unit file is altered"
    # restore by reinstall (idempotent ensure rewrites managed files)
    install_ok --device phone-01
    run_main doctor
    expect_ok "doctor passes again after reinstall repairs the unit"
    # Corrupt the client TOML mode; doctor should notice.
    chmod 644 "$OUT_DIR/phone-01.toml"
    run_main doctor
    expect_fail "doctor detects a client TOML that is not 0600"
}

main_tests() {
    test_arguments
    test_dry_run_fresh
    test_install_and_qr
    test_dns_forwarder_default_off
    test_dns_forwarder_explicit
    test_dns_forwarder_upgrade_keeps
    test_dns_forwarder_upgrade_disable
    test_dns_forwarder_remove_rollback
    test_dns_forwarder_ownership
    test_archive_licenses
    test_idempotent
    test_new_device
    test_upgrade
    test_cross_version_upgrade
    test_rollback_fresh
    test_rollback_new_device
    test_conflicts
    test_overrides
    test_uninstall
    test_uninstall_forward_original_one
    test_doctor_detects_tamper
}

if [[ -n "${ONLY_TEST:-}" ]]; then
    "$ONLY_TEST"
else
    main_tests
fi
printf '\n[tsubasa-stream tests] %d passed, %d failed\n' "$PASS" "$FAIL"
if ((FAIL > 0)); then
    exit 1
fi
exit 0
