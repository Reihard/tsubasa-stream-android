#!/usr/bin/env bash
# deploy-tsubasa-stream.sh - repeatable Tsubasa stream-mode (Yamabiko) VPN server.
#
# Target: Debian 12/13, bash, systemd, nftables, a kernel with /dev/net/tun.
# The server is a single `tsubasa-tun -mode server ... -streams` process with
# its own TUN device, service, nftables table, sysctl file and state directory.
# It never edits the existing tsubasa-wg / tsubasa-test-* / sing-box services,
# /opt/tsubasa/tsubasa-tun, or any nftables table other than its own.
#
# Version lock (docs/design/stream-mvp-plan.md):
#   tsubasa-tun 313.43 (wire protocol 2; generation of 310, works with any 310
#   at the other end).  Only the pinned builds below are
#   accepted; --tsubasa-bin / --tsubasa-url are alternate *sources* for the
#   same pinned bytes, not a way to install another version.
#
#   Official release: https://github.com/AFK-in-RL/tsubasa/releases/tag/v313.43
#   Checksums:        .../download/v313.43/SHA256SUMS-313.43
#   Archives as published in the official v313.43 release (2026-12-28):
#   linux-amd64 archive sha256 7602b5024d66b56d0b546d570c5fe7ea928478d445b0319ab530f4db08e890ae
#     member tsubasa-tun      18b40c89d8d9f7c409e771290a0ba9bc9ad5b3cd671a638f21e1580ac78be4e4
#   linux-arm64 archive sha256 b46975a6e4e631561d805ec0cbf4b2b7e7526247db7478835fb0f6bb0d698d6e
#     member tsubasa-tun      e6bc249cbfcff4296b0d8ff1aec51e70c5a8aed648fd75a47c098eeaad0f61e1
#   Both archive hashes match the official SHA256SUMS-313.43 (its own sha256
#   cf76ce492cb23249552ca9e7a695f4420dc31db47a5d14a5554f7383b925a521); both
#   member hashes were computed from the downloaded archives on 2026-12-28. The
#   amd64 member reports "tsubasa-tun 313.43 (wire protocol 2; go1.27.5 linux/amd64; fec gfni)".
#
# Design notes:
#   * The service is started WITHOUT tsubasa-tun's own -gateway flag. Upstream
#     -gateway only sets ip_forward and installs iptables/nft NAT, then reverts
#     both on exit. This script owns IPv4 forwarding and NAT instead, in its own
#     sysctl file and its own `table inet tsubasa_stream`, so stopping the
#     service cannot race or undo the host rules, and uninstall removes exactly
#     those rules. Packet forwarding itself is the kernel's job and does not
#     depend on -gateway.
#     Likewise upstream's -firewall (default true in 313.x) is disabled explicitly. With it
#     on, upstream creates an extra nft table tsubasa_<PORT>, inserts accept rules
#     into host refusal chains (iptables/nft/firewalld), and redirects "free" host
#     UDP ports to this server. On a multi-service host we keep firewall,
#     NAT and sysctl ownership solely in this script's table inet tsubasa_stream
#     (which already accepts udp/$LISTEN_PORT and handles forward/NAT for $TUN_IF)
#     and never divert other UDP ports.
#   * Every device gets its own 256-bit password and its own tunnel address
#     through tsubasa-tun's -peers file (one shared TSUBASA_PASSWORD is never
#     configured). `new-device` appends a section atomically and sends SIGHUP;
#     existing devices keep working. At most 64 devices (upstream limit).
#   * Passwords live only in root-only 0600 files: peers.toml, devices/<name>,
#     and the generated client TOML. They are never passed on a command line
#     or printed by install/status/doctor. QR text and TOML are secrets.
#   * The generated client TOML carries connection/transport settings only
#     (password, exits/active, transport, tun-addr, dns, [fec], [obfs],
#     [streams]). It never contains [route], [names], [apps] or [gateway]:
#     the routing policy (global / CN-direct / custom) belongs to the Android
#     App, which merges its own choice with the imported connection config.
#     See docs/design/stream-routing-app-policy.md.
#   * Client enrollment QR text is exactly:
#         tsubasa-stream://enroll/v1/<base64url(zlib(TOML))>
#     with a standard RFC1950 zlib stream (Python zlib.compress), base64url
#     without '=' padding, and the TOML UTF-8 bytes as payload.
#   * Install/upgrade/new-device are transactional: files are backed up and
#     restored, units this run started are stopped, newly created nft tables
#     removed, and ip_forward restored if this run changed it. Packages installed
#     by apt are deliberately not rolled back.
#   * Upstream LICENSE and NOTICE are installed beside the binary (0644) from
#     the release archive, or from built-in PolyForm Noncommercial 1.0.0 text
#     and the upstream Required Notice when installing from --tsubasa-bin.
#
# Subcommands: install, status, doctor, upgrade, uninstall, show-qr, new-device.
# Every command accepts --dry-run. Mutating commands require root.
# See docs/guide/stream-server-install.md. Do not run with `bash -x`.

set -euo pipefail
umask 077

SCRIPT_NAME="${0##*/}"
SCRIPT_VERSION="1.0.0"
MARKER="# Managed by deploy-tsubasa-stream.sh"
STATE_MARKER="MANAGED_BY=deploy-tsubasa-stream.sh"
STATE_VERSION="1"

TSUBASA_TUN_VERSION="313.43"
TSUBASA_TUN_SHA256_AMD64="18b40c89d8d9f7c409e771290a0ba9bc9ad5b3cd671a638f21e1580ac78be4e4"
TSUBASA_TUN_SHA256_ARM64="e6bc249cbfcff4296b0d8ff1aec51e70c5a8aed648fd75a47c098eeaad0f61e1"
TSUBASA_ARCHIVE_SHA256_AMD64="7602b5024d66b56d0b546d570c5fe7ea928478d445b0319ab530f4db08e890ae"
TSUBASA_ARCHIVE_SHA256_ARM64="b46975a6e4e631561d805ec0cbf4b2b7e7526247db7478835fb0f6bb0d698d6e"
TSUBASA_DEFAULT_URL_AMD64="https://github.com/AFK-in-RL/tsubasa/releases/download/v313.43/tsubasa-313.43-linux-amd64.tar.gz"
TSUBASA_DEFAULT_URL_ARM64="https://github.com/AFK-in-RL/tsubasa/releases/download/v313.43/tsubasa-313.43-linux-arm64.tar.gz"

# ---- paths and constants (tests override these after sourcing) --------------
OPT_ROOT="/opt/tsubasa"
TSUBASA_DIR="$OPT_ROOT/tsubasa-stream"
TSUBASA_BIN="$TSUBASA_DIR/tsubasa-tun"
TSUBASA_LICENSE="$TSUBASA_DIR/LICENSE"
TSUBASA_NOTICE="$TSUBASA_DIR/NOTICE"
STATE_DIR="/etc/tsubasa-stream"
STATE_FILE="$STATE_DIR/state"
PEERS_FILE="$STATE_DIR/peers.toml"
DEVICE_DIR="$STATE_DIR/devices"
NFT_FILE="$STATE_DIR/nftables.nft"
SYSCTL_FILE="/etc/sysctl.d/99-tsubasa-stream.conf"
SYSTEMD_DIR="/etc/systemd/system"
TSUBASA_UNIT="$SYSTEMD_DIR/tsubasa-stream.service"
FIREWALL_UNIT="$SYSTEMD_DIR/tsubasa-stream-firewall.service"
DNS_UNIT="$SYSTEMD_DIR/tsubasa-stream-dns.service"
DNS_ADDR_UNIT="$SYSTEMD_DIR/tsubasa-stream-dns-addr.service"
DNS_FORWARDER="$TSUBASA_DIR/tsubasa-stream-dns.py"
DNS_UPSTREAM="1.1.1.1 8.8.8.8"
DEFAULT_OUT_DIR="/root/tsubasa-stream-configs"

TUN_IF="tsubasa-stream"
DEFAULT_PORT=18447
SERVER_TUN_ADDR="10.10.0.1/24"
CLIENT_SUBNET="10.10.0.0/24"
PEER_FIRST=2
MAX_DEVICES=64
DEFAULT_DEVICE_PREFIX="phone"

NFT_FAMILY="inet"
NFT_TABLE="tsubasa_stream"
NFT_BIN="/usr/sbin/nft"
TUN_DEVICE="/dev/net/tun"

# Wait for the service to create its TUN device / socket after `systemctl start`.
# Tests override these plain globals.
SELF_CHECK_TIMEOUT=10
SELF_CHECK_POLL_INTERVAL=0.2

# Runtime globals. Tests may override the *_SHA256_* pins for a fake binary.
DRY_RUN=0
TSUBASA_ARCH=""
TSUBASA_BIN_SHA256=""
TSUBASA_ARCHIVE_SHA256=""
TSUBASA_DEFAULT_URL=""
LISTEN_PORT="$DEFAULT_PORT"
SERVER_HOST=""
OUT_DIR="$DEFAULT_OUT_DIR"

# CLI option values (empty means "not given").
OPT_SERVER_HOST=""
OPT_PORT=""
OPT_OUT_DIR=""
OPT_DEVICE=""
OPT_DEVICE_GIVEN=0
OPT_BIN=""
OPT_URL=""
OPT_DNS_FORWARDER=""   # "" = default, "yes" = force on, "no" = force off

# Effective per-run DNS forwarder mode ("yes"/"no"), resolved from
# OPT_DNS_FORWARDER, the subcommand and what is already installed.
DNS_FORWARDER_ENABLED=""

# Persisted flags / original values.
BIN_OWNED=0
CREATED_OPT_ROOT=0
CREATED_BIN_DIR=0
IP_FORWARD_ORIGINAL=""

# Per-run state.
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

# Transaction state.
TX_ACTIVE=0
TX_DIR=""
TX_SEQ=0
TX_NFT_EXISTED=1

# ---- cleanup / transaction ---------------------------------------------------
cleanup_tmp() {
    if [[ -n "${TMP_FILE:-}" ]]; then
        rm -f -- "$TMP_FILE" 2>/dev/null || true
    fi
    if [[ -n "${TMP_DIR:-}" && -d "${TMP_DIR:-}" ]]; then
        rm -rf -- "$TMP_DIR" 2>/dev/null || true
    fi
    TMP_FILE=""
    TMP_DIR=""
}

on_exit() {
    local rc=$?
    trap - EXIT
    # Remove temporary files first: a half-written QR temp inside out-dir would
    # otherwise make the rollback's rmdir fail and leave a stray directory.
    cleanup_tmp
    if ((TX_ACTIVE)); then
        tx_rollback || warn "rollback encountered errors; inspect the system before retrying"
    fi
    exit "$rc"
}

# ---- logging -----------------------------------------------------------------
log()  { printf '[tsubasa-stream] %s\n' "$*" >&2; }
warn() { printf '[tsubasa-stream] WARN: %s\n' "$*" >&2; }
die()  { printf '[tsubasa-stream] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage:
  deploy-tsubasa-stream.sh install [options]
  deploy-tsubasa-stream.sh status
  deploy-tsubasa-stream.sh doctor
  deploy-tsubasa-stream.sh upgrade [options]
  deploy-tsubasa-stream.sh uninstall
  deploy-tsubasa-stream.sh show-qr [name]
  deploy-tsubasa-stream.sh new-device [name]
  deploy-tsubasa-stream.sh --version

Every command accepts --dry-run. It prints the plan and changes nothing.
install, upgrade, uninstall and new-device require root (sudo).

install options:
  --server-host HOST   Public IPv4 or hostname clients use. Default: the global
                       IPv4 address of the default-route interface.
  --port PORT          UDP listen port (default 18447; persisted).
  --out-dir DIR        Where <name>.toml and <name>.png are written
                       (default /root/tsubasa-stream-configs; persisted).
  --device NAME        Name of the first device (default phone-01). Re-running
                       install keeps existing devices; naming a new device adds it.
  --tsubasa-bin PATH   Install tsubasa-tun from an existing local file. Its
                        SHA-256 must equal the pinned 313.43 hash for this CPU.
  --tsubasa-url URL    Download from a mirror. A .tar.gz is expected to contain
                       tsubasa-tun; the member must match the pinned hash.
  --dns-forwarder      Also install the optional plain UDP-53 tunnel DNS
                       forwarder on <tunnel>.254 (10.10.0.254 by default) with
                       tsubasa-stream-dns-addr.service and
                       tsubasa-stream-dns.service. Not installed by default.
  --no-dns-forwarder   Do not install the forwarder (the install default). On an
                       existing deployment this removes a forwarder previously
                       installed by this script.
  --dry-run            Validate and print the plan; write/download nothing.

upgrade options:
  --tsubasa-bin PATH / --tsubasa-url URL / --dns-forwarder /
  --no-dns-forwarder / --dry-run
  Re-applies the pinned 313.43 binary and managed files; keeps server host,
  port, devices, passwords and out-dir. No other version is accepted.
  Without a DNS option, upgrade keeps an already-installed forwarder and does
  not install one on a deployment that never had it. --dns-forwarder forces it
  on; --no-dns-forwarder removes it (only files carrying this script's marker).

new-device [name]:
  Adds one device with its own random password and next free tunnel address
  (10.10.0.2 .. 10.10.0.65), writes <name>.toml and <name>.png, and reloads
  the server with SIGHUP. Without a name: next free phone-NN.

show-qr [name]:
  Draws the enrollment QR for a device on stdout. With one device the name may
  be omitted. This prints secrets to the terminal; do not capture or log it.

uninstall:
  Stops and removes only this script's service, firewall unit, nft table
  inet tsubasa_stream, sysctl file, binary directory and state. Exported
  client configs in out-dir are NOT deleted; destroy them manually.

Client QR payload (frozen):
  tsubasa-stream://enroll/v1/<base64url(zlib(TOML))>
  zlib is the standard RFC1950 stream; base64url has no '=' padding.
EOF
}

usage_error() {
    printf '[tsubasa-stream] ERROR: %s\n\n' "$*" >&2
    usage >&2
    exit 2
}

require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        die "must run as root (use sudo)"
    fi
}

sha256_of() {
    local out
    out="$(sha256sum -- "$1" 2>/dev/null)" || return 1
    out="${out%% *}"
    printf '%s\n' "${out,,}"
}

file_has_marker() {
    [[ -f "$1" ]] && grep -qF -- "$MARKER" "$1"
}

state_is_ours() {
    [[ -f "$STATE_FILE" ]] && grep -qF -- "$STATE_MARKER" "$STATE_FILE"
}

state_get() {
    [[ -f "$STATE_FILE" ]] || return 1
    awk -v k="$1" '
        index($0, k"=") == 1 { print substr($0, length(k) + 2); found = 1; exit }
        END { if (!found) exit 1 }
    ' "$STATE_FILE"
}

device_field() {
    local f="$DEVICE_DIR/$1"
    [[ -f "$f" ]] || return 1
    awk -v k="$2" '
        index($0, k"=") == 1 { print substr($0, length(k) + 2); found = 1; exit }
        END { if (!found) exit 1 }
    ' "$f"
}

# ---- validation --------------------------------------------------------------
validate_port() {
    local p="${1:-}"
    [[ "$p" =~ ^[0-9]{1,5}$ ]] || return 1
    (( 10#$p >= 1 && 10#$p <= 65535 )) || return 1
    # Reject leading zeroes (nft/systemd would read them differently).
    [[ "$p" == "0" || "$p" != 0* ]] || return 1
    return 0
}

validate_device_name() {
    [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]]
}

valid_ipv4() {
    local ip="$1" o
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS=.
    # shellcheck disable=SC2206
    local parts=($ip)
    for o in "${parts[@]}"; do
        [[ "$o" == "0" || "$o" != 0* ]] || return 1
        (( 10#$o <= 255 )) || return 1
    done
    return 0
}

validate_server_host() {
    local h="${1:-}"
    [[ -n "$h" && ${#h} -le 253 ]] || return 1
    if [[ "$h" =~ ^[0-9.]+$ ]]; then
        valid_ipv4 "$h"
        return $?
    fi
    [[ "$h" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || return 1
    [[ "$h" != *..* ]] || return 1
    local IFS=.
    # shellcheck disable=SC2206
    local labels=($h)
    local l
    for l in "${labels[@]}"; do
        [[ -n "$l" && ${#l} -le 63 ]] || return 1
        [[ "$l" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || return 1
    done
    return 0
}

is_sha256() {
    [[ "${1:-}" =~ ^[0-9a-f]{64}$ ]]
}

# ---- architecture / pinned defaults -----------------------------------------
detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64) TSUBASA_ARCH="amd64" ;;
        aarch64|arm64) TSUBASA_ARCH="arm64" ;;
        *) die "unsupported architecture $(uname -m); pinned builds exist only for linux-amd64 and linux-arm64" ;;
    esac
}

apply_arch_defaults() {
    case "$TSUBASA_ARCH" in
        amd64)
            TSUBASA_BIN_SHA256="$TSUBASA_TUN_SHA256_AMD64"
            TSUBASA_ARCHIVE_SHA256="$TSUBASA_ARCHIVE_SHA256_AMD64"
            TSUBASA_DEFAULT_URL="$TSUBASA_DEFAULT_URL_AMD64"
            ;;
        arm64)
            TSUBASA_BIN_SHA256="$TSUBASA_TUN_SHA256_ARM64"
            TSUBASA_ARCHIVE_SHA256="$TSUBASA_ARCHIVE_SHA256_ARM64"
            TSUBASA_DEFAULT_URL="$TSUBASA_DEFAULT_URL_ARM64"
            ;;
        *) die "unknown TSUBASA_ARCH: $TSUBASA_ARCH" ;;
    esac
    is_sha256 "$TSUBASA_BIN_SHA256" || die "pinned tsubasa-tun SHA-256 for $TSUBASA_ARCH is invalid"
}

# ---- state / devices ---------------------------------------------------------
load_state() {
    state_is_ours || return 1
    local v
    v="$(state_get VERSION || true)"
    [[ "$v" == "$STATE_VERSION" ]] || die "unsupported state version '$v' in $STATE_FILE"
    # TSUBASA_VERSION in state is intentionally NOT hard-rejected here:
    # an existing deployment may have been installed by an older script pin
    # (e.g. 312.25 upgraded by a 313.05 script via `upgrade` or re-`install`).
    # run_install re-resolves and hash-verifies the pinned binary and rewrites
    # state/unit; `doctor` flags a mismatch via state_version_ok until then.
    v="$(state_get LISTEN_PORT || true)"
    if [[ -n "$v" ]]; then
        validate_port "$v" || die "stored LISTEN_PORT is invalid: $v"
        LISTEN_PORT="$v"
    fi
    v="$(state_get SERVER_HOST || true)"
    if [[ -n "$v" ]]; then
        validate_server_host "$v" || die "stored SERVER_HOST is invalid: $v"
        SERVER_HOST="$v"
    fi
    v="$(state_get OUT_DIR || true)"
    if [[ -n "$v" ]]; then
        OUT_DIR="$v"
    fi
    v="$(state_get TUN_IF || true)"
    if [[ -n "$v" && "$v" != "$TUN_IF" ]]; then
        die "stored TUN_IF '$v' differs from '$TUN_IF'; refusing to guess"
    fi
    v="$(state_get BIN_OWNED || true)"
    [[ "$v" == "0" || "$v" == "1" ]] && BIN_OWNED="$v"
    v="$(state_get CREATED_OPT_ROOT || true)"
    [[ "$v" == "0" || "$v" == "1" ]] && CREATED_OPT_ROOT="$v"
    v="$(state_get CREATED_BIN_DIR || true)"
    [[ "$v" == "0" || "$v" == "1" ]] && CREATED_BIN_DIR="$v"
    v="$(state_get IP_FORWARD_ORIGINAL || true)"
    [[ "$v" == "0" || "$v" == "1" ]] && IP_FORWARD_ORIGINAL="$v"
    return 0
}

device_names_sorted() {
    local f
    [[ -d "$DEVICE_DIR" ]] || return 0
    for f in "$DEVICE_DIR"/*; do
        [[ -f "$f" ]] || continue
        printf '%s\n' "${f##*/}"
    done | LC_ALL=C sort
}

device_count() {
    local n=0 name
    while IFS= read -r name; do
        [[ -n "$name" ]] && n=$((n + 1))
    done < <(device_names_sorted)
    printf '%s\n' "$n"
}

generate_password() {
    local p
    p="$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')" || die "could not read /dev/urandom"
    [[ ${#p} -eq 64 && "$p" =~ ^[0-9a-f]{64}$ ]] || die "unexpected password format from /dev/urandom"
    printf '%s' "$p"
}

allocate_address() {
    local -A used=()
    local name addr n last=$((PEER_FIRST + MAX_DEVICES - 1))
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        addr="$(device_field "$name" ADDRESS || true)"
        [[ -n "$addr" ]] && used["$addr"]=1
    done < <(device_names_sorted)
    for ((n = PEER_FIRST; n <= last; n++)); do
        addr="10.10.0.$n"
        if [[ -z "${used[$addr]:-}" ]]; then
            printf '%s\n' "$addr"
            return 0
        fi
    done
    return 1
}

auto_device_name() {
    local n name
    for ((n = 1; n <= MAX_DEVICES; n++)); do
        name="$(printf '%s-%02d' "$DEFAULT_DEVICE_PREFIX" "$n")"
        [[ -f "$DEVICE_DIR/$name" ]] || { printf '%s\n' "$name"; return 0; }
    done
    return 1
}

render_device_file() {
    local name="$1" addr="$2" pw="$3"
    printf '%s\n' \
        "$MARKER" \
        "NAME=$name" \
        "ADDRESS=$addr" \
        "PASSWORD=$pw"
}

create_device() {
    local name="$1" addr pw f
    validate_device_name "$name" || die "invalid device name: $name (use 1-32 of A-Z a-z 0-9 _ -, starting with a letter or digit)"
    [[ ! -e "$DEVICE_DIR/$name" ]] || die "device '$name' already exists"
    (( $(device_count) < MAX_DEVICES )) || die "maximum of $MAX_DEVICES devices reached"
    addr="$(allocate_address)" || die "no free tunnel address in 10.10.0.$PEER_FIRST-$((PEER_FIRST + MAX_DEVICES - 1))"
    pw="$(generate_password)"
    f="$DEVICE_DIR/$name"
    tx_file_before "$f"
    atomic_write "$f" 0600 <<<"$(render_device_file "$name" "$addr" "$pw")"
    log "created device '$name' at $addr (password stored in $f, mode 0600)"
}

render_peers_toml() {
    local name pw addr
    printf '%s\n' "$MARKER" "# Per-device Tsubasa credentials. Root-only; do not commit or log."
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        pw="$(device_field "$name" PASSWORD)" || die "device '$name' has no password in $DEVICE_DIR/$name"
        addr="$(device_field "$name" ADDRESS)" || die "device '$name' has no address in $DEVICE_DIR/$name"
        printf '\n[%s]\npassword = "%s"\nips = ["%s"]\n' "$name" "$pw" "$addr"
    done < <(device_names_sorted)
}

render_state() {
    printf '%s\n' \
        "$STATE_MARKER" \
        "VERSION=$STATE_VERSION" \
        "SCRIPT_VERSION=$SCRIPT_VERSION" \
        "TSUBASA_VERSION=$TSUBASA_TUN_VERSION" \
        "TSUBASA_ARCH=$TSUBASA_ARCH" \
        "TSUBASA_SHA256=$TSUBASA_BIN_SHA256" \
        "BIN_PATH=$TSUBASA_BIN" \
        "BIN_OWNED=$BIN_OWNED" \
        "CREATED_OPT_ROOT=$CREATED_OPT_ROOT" \
        "CREATED_BIN_DIR=$CREATED_BIN_DIR" \
        "LISTEN_PORT=$LISTEN_PORT" \
        "SERVER_HOST=$SERVER_HOST" \
        "TUN_IF=$TUN_IF" \
        "SERVER_TUN_ADDR=$SERVER_TUN_ADDR" \
        "CLIENT_SUBNET=$CLIENT_SUBNET" \
        "OUT_DIR=$OUT_DIR" \
        "IP_FORWARD_ORIGINAL=$IP_FORWARD_ORIGINAL" \
        "NFT_TABLE=$NFT_TABLE"
}

# ---- transaction journal -----------------------------------------------------
tx_record() {
    ((TX_ACTIVE)) || return 0
    local IFS=$'\t'
    printf '%s\n' "$*" >>"$TX_DIR/manifest"
}

tx_has() {
    local kind="$1" arg="$2"
    [[ -f "$TX_DIR/manifest" ]] || return 1
    awk -F '\t' -v k="$kind" -v a="$arg" '$1 == k && $2 == a { found = 1 } END { exit !found }' "$TX_DIR/manifest"
}

tx_file_before() {
    local target="$1" backup mode uid gid
    ((TX_ACTIVE)) || return 0
    if awk -F '\t' -v p="$target" '$1 == "file" && $2 == p { f = 1 } END { exit !f }' "$TX_DIR/manifest"; then
        return 0
    fi
    TX_SEQ=$((TX_SEQ + 1))
    if [[ -e "$target" || -L "$target" ]]; then
        backup="file.$TX_SEQ"
        cp -p -- "$target" "$TX_DIR/$backup" || die "failed to back up $target for rollback"
        chmod 600 -- "$TX_DIR/$backup" || die "failed to secure rollback backup for $target"
        read -r mode uid gid <<<"$(stat -c '%a %u %g' -- "$target")" || die "stat failed for $target"
        printf 'file\t%s\tpresent\t%s\t%s\t%s\t%s\n' "$target" "$backup" "$mode" "$uid" "$gid" >>"$TX_DIR/manifest"
    else
        printf 'file\t%s\tabsent\t-\t-\t-\t-\n' "$target" >>"$TX_DIR/manifest"
    fi
}

tx_mode_before() {
    local target="$1" mode uid gid
    ((TX_ACTIVE)) || return 0
    if awk -F '\t' -v p="$target" '$1 == "mode" && $2 == p { f = 1 } END { exit !f }' "$TX_DIR/manifest"; then
        return 0
    fi
    [[ -e "$target" ]] || return 0
    read -r mode uid gid <<<"$(stat -c '%a %u %g' -- "$target")" || die "stat failed for $target"
    printf 'mode\t%s\t%s\t%s\t%s\n' "$target" "$mode" "$uid" "$gid" >>"$TX_DIR/manifest"
}

tx_dir_created() {
    local dir="$1"
    ((TX_ACTIVE)) || return 0
    tx_has dir "$dir" && return 0
    printf 'dir\t%s\n' "$dir" >>"$TX_DIR/manifest"
}

tx_begin() {
    local manage_nft="${1:-0}"
    TX_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tsubasa-stream-tx.XXXXXX")" || die "cannot create rollback journal"
    chmod 700 -- "$TX_DIR" || die "cannot secure rollback journal"
    : >"$TX_DIR/manifest" || die "cannot initialize rollback journal"
    TX_ACTIVE=1
    TX_SEQ=0
    # Only install/upgrade may remove a table they created. new-device passes 0
    # and must never touch nftables even if a rollback happens.
    if [[ "$manage_nft" == "1" ]] && ! nft list table "$NFT_FAMILY" "$NFT_TABLE" >/dev/null 2>&1; then
        TX_NFT_EXISTED=0
    else
        TX_NFT_EXISTED=1
    fi
    trap on_exit EXIT
}

tx_commit() {
    TX_ACTIVE=0
    if [[ -n "$TX_DIR" ]]; then
        rm -rf -- "$TX_DIR" || true
    fi
    TX_DIR=""
    TX_SEQ=0
}

tx_rollback() {
    local -a lines=()
    local line kind a b c d e f i failed=0
    set +e
    if [[ -z "$TX_DIR" || ! -f "$TX_DIR/manifest" ]]; then
        TX_ACTIVE=0
        return 0
    fi
    mapfile -t lines <"$TX_DIR/manifest"
    if ((${#lines[@]} > 0)); then
        warn "operation failed: rolling back ${#lines[@]} recorded change(s), best effort"
    fi

    # 1. Stop/disable units this run started/enabled (ours only).
    for ((i = ${#lines[@]} - 1; i >= 0; i--)); do
        line="${lines[i]}"
        IFS=$'\t' read -r kind a b c d e f <<<"$line"
        case "$kind" in
            started)
                systemctl stop "$a" >/dev/null 2>&1 || { warn "rollback: could not stop $a"; failed=1; }
                ;;
            enabled)
                systemctl disable "$a" >/dev/null 2>&1 || { warn "rollback: could not disable $a"; failed=1; }
                ;;
        esac
    done

    # 2. Restore files, modes and remove directories created by this run.
    for ((i = ${#lines[@]} - 1; i >= 0; i--)); do
        line="${lines[i]}"
        IFS=$'\t' read -r kind a b c d e f <<<"$line"
        case "$kind" in
            file)
                if [[ "$b" == "present" ]]; then
                    if [[ -f "$TX_DIR/$c" ]]; then
                        rm -f -- "$a"
                        install -o "$e" -g "$f" -m "$d" -- "$TX_DIR/$c" "$a" >/dev/null 2>&1 \
                            || { warn "rollback: could not restore $a"; failed=1; }
                    else
                        warn "rollback: missing backup for $a"
                        failed=1
                    fi
                else
                    rm -f -- "$a" 2>/dev/null || { warn "rollback: could not remove $a"; failed=1; }
                fi
                ;;
            mode)
                # tx_mode_before writes: mode <path> <mode> <uid> <gid>
                chown "$c:$d" -- "$a" >/dev/null 2>&1 || true
                chmod "$b" -- "$a" >/dev/null 2>&1 || { warn "rollback: could not restore mode of $a"; failed=1; }
                ;;
            dir)
                rmdir -- "$a" >/dev/null 2>&1 || warn "rollback: left non-empty directory $a"
                ;;
        esac
    done

    systemctl daemon-reload >/dev/null 2>&1 || warn "rollback: systemctl daemon-reload failed"

    # 3. Restore the running configuration of units that were already active.
    for ((i = ${#lines[@]} - 1; i >= 0; i--)); do
        line="${lines[i]}"
        IFS=$'\t' read -r kind a b c d e f <<<"$line"
        case "$kind" in
            restarted)
                systemctl restart "$a" >/dev/null 2>&1 || { warn "rollback: could not restart previously active $a"; failed=1; }
                ;;
            reloaded)
                if systemctl is-active --quiet "$a"; then
                    systemctl reload "$a" >/dev/null 2>&1 || { warn "rollback: could not reload previously active $a"; failed=1; }
                else
                    systemctl start "$a" >/dev/null 2>&1 || { warn "rollback: could not restart previously active $a"; failed=1; }
                fi
                ;;
            stopped)
                # Recorded by remove_dns_forwarder for a unit that was active
                # before this run disabled/stopped it.
                systemctl start "$a" >/dev/null 2>&1 || { warn "rollback: could not restart previously active $a"; failed=1; }
                ;;
            disabled)
                systemctl enable "$a" >/dev/null 2>&1 || { warn "rollback: could not re-enable previously enabled $a"; failed=1; }
                ;;
        esac
    done

    # 4. Restore the live forwarding value only if this run changed it.
    for ((i = ${#lines[@]} - 1; i >= 0; i--)); do
        line="${lines[i]}"
        IFS=$'\t' read -r kind a b c d e f <<<"$line"
        if [[ "$kind" == "forward" ]]; then
            sysctl -q -w "net.ipv4.ip_forward=$a" >/dev/null 2>&1 || warn "rollback: could not restore net.ipv4.ip_forward=$a"
        fi
    done

    # 4b. Restore the optional forwarder's .254 address if removal deleted it.
    for ((i = ${#lines[@]} - 1; i >= 0; i--)); do
        line="${lines[i]}"
        IFS=$'\t' read -r kind a b c d e f <<<"$line"
        if [[ "$kind" == "dnsaddr" ]]; then
            ip addr replace "$a" dev "$b" >/dev/null 2>&1 || warn "rollback: could not restore $a on $b"
        fi
    done

    # 5. Remove the nft table only when install/upgrade created it in this run.
    if ((TX_NFT_EXISTED == 0)) && command -v nft >/dev/null 2>&1; then
        if nft list table "$NFT_FAMILY" "$NFT_TABLE" >/dev/null 2>&1; then
            nft delete table "$NFT_FAMILY" "$NFT_TABLE" >/dev/null 2>&1 || warn "rollback: could not delete nft table $NFT_FAMILY $NFT_TABLE"
        fi
    fi

    rm -rf -- "$TX_DIR" 2>/dev/null || true
    TX_DIR=""
    TX_ACTIVE=0
    if ((failed)); then
        warn "rollback finished with warnings; review systemctl status and the files named above"
    else
        log "rollback finished"
    fi
    return 0
}

# ---- atomic writes / private directories ------------------------------------
atomic_write() {
    local target="$1" mode="$2" dir base
    dir="$(dirname -- "$target")"
    base="$(basename -- "$target")"
    [[ -d "$dir" ]] || die "directory does not exist: $dir"
    tx_file_before "$target"
    TMP_FILE="$(mktemp "$dir/.$base.tmp.XXXXXX")" || die "mktemp failed in $dir"
    chmod "$mode" "$TMP_FILE" || die "chmod failed on temporary file in $dir"
    cat >"$TMP_FILE" || die "failed to write temporary file for $target"
    if [[ -f "$target" ]] && cmp -s -- "$TMP_FILE" "$target"; then
        rm -f -- "$TMP_FILE"
        TMP_FILE=""
        chmod "$mode" "$target" 2>/dev/null || true
        WRITE_CHANGED=0
DNS_FWD_CHANGED=0
DNS_ADDR_UNIT_CHANGED=0
DNS_UNIT_CHANGED=0
        return 0
    fi
    mv -f -- "$TMP_FILE" "$target" || die "failed to replace $target"
    TMP_FILE=""
    WRITE_CHANGED=1
    return 0
}

out_dir_is_protected() {
    case "${1%/}" in
        ""|/|/root|/tmp|/var|/var/tmp|/home|/etc|/usr|/usr/local|/opt|/srv|/mnt|/media|/dev|/proc|/sys|/run)
            return 0
            ;;
    esac
    return 1
}

validate_out_dir_path() {
    local dir="$1"
    [[ -n "$dir" && "$dir" == /* ]] || return 1
    out_dir_is_protected "$dir" && return 1
    [[ -L "$dir" ]] && return 1
    if [[ -e "$dir" ]]; then
        [[ -d "$dir" ]] || return 1
        [[ "$(stat -c '%u' -- "$dir" 2>/dev/null)" == "0" ]] || return 1
    fi
    return 0
}

ensure_private_out_dir() {
    local dir="$1" mode
    validate_out_dir_path "$dir" || die "output directory is not safe: $dir (must be an absolute, root-owned, non-symlink directory; shared system directories are refused)"
    if [[ ! -e "$dir" ]]; then
        mkdir -p -- "$dir" || die "failed to create output directory $dir"
        chmod 700 -- "$dir" || die "failed to set mode 700 on output directory $dir"
        tx_dir_created "$dir"
    else
        mode="$(stat -c '%a' -- "$dir")" || die "cannot stat output directory $dir"
        if [[ "$mode" != "700" ]]; then
            tx_mode_before "$dir"
            chmod 700 -- "$dir" || die "failed to tighten output directory $dir to mode 700"
            log "tightened output directory $dir from mode $mode to 700"
        fi
    fi
    [[ -d "$dir" && ! -L "$dir" ]] || die "output path is not a real directory: $dir"
    [[ "$(stat -c '%u' -- "$dir" 2>/dev/null)" == "0" ]] || die "output directory must be owned by root: $dir"
    [[ "$(stat -c '%a' -- "$dir" 2>/dev/null)" == "700" ]] || die "output directory mode is not 700: $dir"
}

# ---- rendering: TOML, enrollment URI, QR ------------------------------------
render_client_toml() {
    local name="$1" pw addr
    pw="$(device_field "$name" PASSWORD)" || die "no such device or missing password: $name"
    addr="$(device_field "$name" ADDRESS)" || die "no such device or missing address: $name"
    [[ "$pw" =~ ^[0-9a-f]{64}$ ]] || die "device '$name' has an invalid password in state"
    [[ "$addr" =~ ^10\.10\.0\.[0-9]{1,3}$ ]] || die "device '$name' has an invalid address in state"
    validate_server_host "$SERVER_HOST" || die "server host is missing or invalid; re-run install --server-host <host>"
    validate_port "$LISTEN_PORT" || die "listen port is invalid: $LISTEN_PORT"
    cat <<EOF
$MARKER
# Client enrollment for device "$name". SECRET: equivalent to a password.
# Mode 0600. Do not commit, log, screenshot or share.
# Connection config only: the routing policy is chosen in the Android App.
password = "$pw"
exits = ["main=$SERVER_HOST:$LISTEN_PORT"]
active = "main"
transport = "udp"
tun-addr = "$addr/24"
dns = ["1.1.1.1", "8.8.8.8"]

[fec]
enabled = true

[obfs]
enabled = true

[streams]
tcp = true
udp = false
EOF
}

# Print the frozen enrollment URI for a TOML file. The password is only read
# from the file; nothing secret is placed on a command line or in logs.
enroll_uri_for_file() {
    local toml="$1"
    python3 - "$toml" <<'PY'
import base64
import sys
import zlib

with open(sys.argv[1], "rb") as fh:
    data = fh.read()
payload = base64.urlsafe_b64encode(zlib.compress(data, 9)).decode("ascii").rstrip("=")
sys.stdout.write("tsubasa-stream://enroll/v1/" + payload)
PY
}

write_qr_png_for_uri() {
    local uri="$1" target="$2" tmp
    command -v qrencode >/dev/null 2>&1 || die "qrencode is not installed; run install first"
    tx_file_before "$target"
    tmp="$(mktemp "${target%/*}/.${target##*/}.tmp.XXXXXX")" || die "mktemp failed next to $target"
    TMP_FILE="$tmp"
    if ! printf '%s' "$uri" | qrencode -t PNG -o "$tmp"; then
        die "qrencode failed while writing $target"
    fi
    chmod 600 -- "$tmp" || die "failed to set mode 600 on $tmp"
    mv -f -- "$tmp" "$target" || die "failed to install QR image at $target"
    TMP_FILE=""
    [[ "$(stat -c '%a' -- "$target" 2>/dev/null)" == "600" ]] || die "QR image is not mode 600: $target"
}

# Render one device's TOML + PNG into an already-safe 0700 directory. The QR
# encodes exactly the URI form of the bytes in the TOML file (no trailing NUL).
write_device_outputs() {
    local name="$1" dir="$2" toml png uri
    ensure_private_out_dir "$dir"
    toml="$dir/$name.toml"
    png="$dir/$name.png"
    [[ ! -L "$toml" ]] || die "refusing to write through symlink: $toml"
    [[ ! -L "$png" ]] || die "refusing to write through symlink: $png"
    atomic_write "$toml" 0600 <<<"$(render_client_toml "$name")"
    [[ "$(stat -c '%a' -- "$toml" 2>/dev/null)" == "600" ]] || die "client TOML is not mode 600: $toml"
    uri="$(enroll_uri_for_file "$toml")" || die "failed to encode enrollment URI for $name"
    [[ "$uri" == tsubasa-stream://enroll/v1/* ]] || die "enrollment URI has an unexpected prefix"
    write_qr_png_for_uri "$uri" "$png"
    log "device '$name': config $toml ; QR image $png"
}

write_all_device_outputs() {
    local name
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        write_device_outputs "$name" "$OUT_DIR"
    done < <(device_names_sorted)
}

# ---- rendering: system files ------------------------------------------------
write_nft_rules() {
    atomic_write "$NFT_FILE" 0600 <<EOF
#!/usr/sbin/nft -f
# Managed by deploy-tsubasa-stream.sh. This file touches ONLY
# table $NFT_FAMILY $NFT_TABLE. It never flushes the ruleset and never edits
# another table. Re-applying replaces only this table atomically.
#
# The public UDP port is accepted; forwarding and source NAT apply only to
# packets entering/leaving the dedicated TUN interface "$TUN_IF" and the
# tunnel subnet $CLIENT_SUBNET. All other traffic falls through to the host's
# other rules and is not modified here.

table $NFT_FAMILY $NFT_TABLE
delete table $NFT_FAMILY $NFT_TABLE

table $NFT_FAMILY $NFT_TABLE {
    chain input {
        type filter hook input priority filter; policy accept;
        udp dport $LISTEN_PORT accept
    }

    chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "$TUN_IF" oifname != "$TUN_IF" accept
        oifname "$TUN_IF" ct state established,related accept
    }

    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        iifname "$TUN_IF" ip saddr $CLIENT_SUBNET oifname != "$TUN_IF" masquerade
    }
}
EOF
    NFT_CHANGED="$WRITE_CHANGED"
}

write_firewall_unit() {
    atomic_write "$FIREWALL_UNIT" 0644 <<EOF
# Managed by deploy-tsubasa-stream.sh - do not edit by hand.
[Unit]
Description=Tsubasa stream nftables rules (table $NFT_FAMILY $NFT_TABLE)
Documentation=file://$NFT_FILE
DefaultDependencies=no
Wants=network-pre.target
Before=network-pre.target shutdown.target
Conflicts=shutdown.target
After=local-fs.target nftables.service
PartOf=nftables.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$NFT_BIN -f $NFT_FILE
ExecReload=$NFT_BIN -f $NFT_FILE
ExecStop=-$NFT_BIN delete table $NFT_FAMILY $NFT_TABLE

[Install]
WantedBy=sysinit.target
EOF
    FW_UNIT_CHANGED="$WRITE_CHANGED"
}

dns_forwarder_addr() {
    local base="${SERVER_TUN_ADDR%/*}" prefix="${SERVER_TUN_ADDR#*/}"
    [[ "$prefix" == "24" ]] || die "unsupported tunnel prefix /$prefix for the DNS forwarder (expected /24)"
    echo "${base%.*}.254"
}

# A file is ours only when it is a regular file carrying our marker. Symlinks
# are never treated as ours, so removal cannot follow them.
dns_file_is_ours() {
    [[ -f "$1" && ! -L "$1" ]] && file_has_marker "$1"
}

# True when this deployment has the optional forwarder. The Python file only
# counts when it is our marked file (a foreign file at that path is left
# alone); the unit names are specific to this script, so their presence alone
# means the forwarder is installed and must pass the doctor checks even if
# broken.
dns_forwarder_installed() {
    dns_file_is_ours "$DNS_FORWARDER" && return 0
    [[ -e "$DNS_UNIT" || -L "$DNS_UNIT" || -e "$DNS_ADDR_UNIT" || -L "$DNS_ADDR_UNIT" ]]
}

# Resolve the effective forwarder mode for this run.
#   install: yes only with --dns-forwarder; otherwise no.
#   upgrade: --dns-forwarder/--no-dns-forwarder force it; without either flag an
#            already-installed forwarder is kept and a new one is not installed.
resolve_dns_forwarder_mode() {
    local mode="$1"
    case "$OPT_DNS_FORWARDER" in
        yes) DNS_FORWARDER_ENABLED="yes" ;;
        no) DNS_FORWARDER_ENABLED="no" ;;
        "")
            if [[ "$mode" == "upgrade" ]] && dns_forwarder_installed; then
                DNS_FORWARDER_ENABLED="yes"
            else
                DNS_FORWARDER_ENABLED="no"
            fi
            ;;
        *) die "invalid DNS forwarder option value: $OPT_DNS_FORWARDER" ;;
    esac
}

write_tsubasa_unit() {
    atomic_write "$TSUBASA_UNIT" 0644 <<EOF
# Managed by deploy-tsubasa-stream.sh - do not edit by hand.
[Unit]
Description=Tsubasa stream VPN server (tsubasa-tun $TSUBASA_TUN_VERSION, UDP $LISTEN_PORT, TUN $TUN_IF)
Documentation=https://github.com/AFK-in-RL/tsubasa
After=network-online.target tsubasa-stream-firewall.service
Wants=network-online.target tsubasa-stream-firewall.service

[Service]
Type=exec
# No -gateway and -firewall=false: this script solely owns ip_forward and nftables
# rules in table inet tsubasa_stream. Leaving upstream's -firewall=true default on
# would add a second nft table tsubasa_<PORT>, edit host refusal chains and divert
# otherwise-unbound UDP ports on a host that runs other tunnels.
# No -password: each device's secret is read by tsubasa-tun from the root-only
# peers file. -multi (required since 312.25 for more than one device): without
# it two devices on one server take turns and UDP answers go to the wrong one.
ExecStart=$TSUBASA_BIN -mode server -listen 0.0.0.0:$LISTEN_PORT -tun-addr $SERVER_TUN_ADDR -tun $TUN_IF -fec -obfs -streams -multi -peers $PEERS_FILE -transport udp -firewall=false
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5s
KillSignal=SIGTERM
TimeoutStopSec=20s
LimitNOFILE=1048576

# TUN ioctls + network configuration; same capability set as upstream's unit.
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW
DeviceAllow=/dev/net/tun rw
NoNewPrivileges=yes
ProtectHome=yes
ProtectSystem=strict
ProtectControlGroups=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
PrivateTmp=yes
RestrictNamespaces=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
SyslogIdentifier=tsubasa-stream

[Install]
WantedBy=multi-user.target
EOF
    UNIT_CHANGED="$WRITE_CHANGED"
}

# The Android app hands the system this resolver so its plain UDP 53 questions
# reach the names desk (Android Private DNS would turn 1.1.1.1 into DoT). It is
# the last host of the tunnel network, never the gateway: Yamabiko 313.43's
# mesh node owns the address beside the client's (10.10.0.1) as its DNS and
# answers every question sent there as direct, before any list rule.
write_dns_forwarder() {

    atomic_write "$DNS_FORWARDER" 0644 <<EOF
#!/usr/bin/env python3
# Managed by deploy-tsubasa-stream.sh - do not edit by hand.
"""Plain UDP-53 forwarder on the tunnel address only; no DoT on 853. Relays to
clean upstreams from this server's own vantage point. Read by the Tsubasa
Android app in list mode (see DirectList.TUNNEL_DNS)."""
import os, socket, sys, threading, time
BIND = os.environ.get("TS_DNS_BIND", "$(dns_forwarder_addr)")
UPSTREAM = os.environ.get("TS_DNS_UPSTREAM", "$DNS_UPSTREAM").split()
TIMEOUT = float(os.environ.get("TS_DNS_TIMEOUT", "3.0"))
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
# The bind address lives on the TUN interface, which the service manager may
# recreate after this unit started: wait for it instead of dying.
for attempt in range(30):
    try:
        sock.bind((BIND, 53))
        break
    except OSError as e:
        if attempt == 29:
            print(f"tsubasa-dns: cannot bind {BIND}:53: {e}", file=sys.stderr)
            sys.exit(1)
        time.sleep(1)
def upstream_query(payload):
    for server in UPSTREAM:
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as up:
                up.settimeout(TIMEOUT)
                up.sendto(payload, (server, 53))
                data, _ = up.recvfrom(4096)
                return data
        except OSError:
            continue
    return None
def handle(payload, client):
    reply = upstream_query(payload)
    if reply is not None:
        try:
            sock.sendto(reply, client)
        except OSError:
            pass
sys.stderr.write("tsubasa-stream-dns: listening %s:53 -> %s\n" % (BIND, " ".join(UPSTREAM)))
sys.stderr.flush()
while True:
    try:
        payload, client = sock.recvfrom(4096)
    except OSError:
        continue
    if len(payload) >= 12:
        threading.Thread(target=handle, args=(payload, client), daemon=True).start()
EOF
    DNS_FWD_CHANGED="$WRITE_CHANGED"
}

write_dns_units() {
    local addr
    addr="$(dns_forwarder_addr)"
    atomic_write "$DNS_ADDR_UNIT" 0644 <<EOF
# Managed by deploy-tsubasa-stream.sh - do not edit by hand.
[Unit]
Description=Tsubasa stream DNS forwarder address ($addr on $TUN_IF)
After=tsubasa-stream.service
BindsTo=tsubasa-stream.service
PartOf=tsubasa-stream.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=-/sbin/ip addr replace $addr/32 dev $TUN_IF
ExecStop=-/sbin/ip addr del $addr/32 dev $TUN_IF

[Install]
WantedBy=multi-user.target
EOF
    DNS_ADDR_UNIT_CHANGED="$WRITE_CHANGED"
    atomic_write "$DNS_UNIT" 0644 <<EOF
# Managed by deploy-tsubasa-stream.sh - do not edit by hand.
[Unit]
Description=Tsubasa stream DNS forwarder (plain UDP 53 on $addr, no DoT)
Documentation=file://$DNS_FORWARDER
After=tsubasa-stream-dns-addr.service
Requires=tsubasa-stream-dns-addr.service
PartOf=tsubasa-stream.service

[Service]
Type=exec
ExecStart=/usr/bin/python3 $DNS_FORWARDER
Restart=on-failure
RestartSec=2
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
DynamicUser=yes

[Install]
WantedBy=multi-user.target
EOF
    DNS_UNIT_CHANGED="$WRITE_CHANGED"
}

# Remove the optional forwarder, but only artifacts that carry our marker.
# Called on install/upgrade when the effective mode is "no" and from uninstall.
# During a transaction, tx_file_before()/tx_record() let rollback restore the
# forwarder files, unit activity/enablement and the .254 address.
remove_dns_forwarder() {
    local unit="tsubasa-stream-dns.service" addr_unit="tsubasa-stream-dns-addr.service"
    local addr removed=0
    addr="$(dns_forwarder_addr)"

    if dns_file_is_ours "$DNS_UNIT"; then
        if systemctl is-active --quiet "$unit"; then
            tx_record stopped "$unit"
        fi
        if systemctl is-enabled --quiet "$unit" 2>/dev/null; then
            tx_record disabled "$unit"
        fi
        systemctl disable --now "$unit" >/dev/null 2>&1 || warn "could not disable/stop $unit; continuing with file removal"
        tx_file_before "$DNS_UNIT"
        rm -f -- "$DNS_UNIT" || die "failed to remove $DNS_UNIT"
        log "removed $DNS_UNIT"
        removed=1
    elif [[ -e "$DNS_UNIT" || -L "$DNS_UNIT" ]]; then
        warn "left $DNS_UNIT untouched (no marker from this script)"
    fi

    if dns_file_is_ours "$DNS_ADDR_UNIT"; then
        if systemctl is-active --quiet "$addr_unit"; then
            tx_record stopped "$addr_unit"
        fi
        if systemctl is-enabled --quiet "$addr_unit" 2>/dev/null; then
            tx_record disabled "$addr_unit"
        fi
        systemctl disable --now "$addr_unit" >/dev/null 2>&1 || warn "could not disable/stop $addr_unit; continuing with file removal"
        tx_file_before "$DNS_ADDR_UNIT"
        rm -f -- "$DNS_ADDR_UNIT" || die "failed to remove $DNS_ADDR_UNIT"
        log "removed $DNS_ADDR_UNIT"
        removed=1
    elif [[ -e "$DNS_ADDR_UNIT" || -L "$DNS_ADDR_UNIT" ]]; then
        warn "left $DNS_ADDR_UNIT untouched (no marker from this script)"
    fi

    if dns_file_is_ours "$DNS_FORWARDER"; then
        tx_file_before "$DNS_FORWARDER"
        rm -f -- "$DNS_FORWARDER" || die "failed to remove $DNS_FORWARDER"
        log "removed $DNS_FORWARDER"
        removed=1
    elif [[ -e "$DNS_FORWARDER" || -L "$DNS_FORWARDER" ]]; then
        warn "left $DNS_FORWARDER untouched (no marker from this script)"
    fi

    if ((removed)); then
        tx_record dnsaddr "$addr/32" "$TUN_IF"
        ip addr del "$addr/32" dev "$TUN_IF" >/dev/null 2>&1 || true
    fi
}

write_sysctl_conf() {
    atomic_write "$SYSCTL_FILE" 0644 <<EOF
# Managed by deploy-tsubasa-stream.sh - IPv4 forwarding for tsubasa-stream clients.
net.ipv4.ip_forward = 1
EOF
}

other_sysctl_enables_forward() {
    local f
    for f in /etc/sysctl.conf /etc/sysctl.d/*.conf /run/sysctl.d/*.conf /usr/lib/sysctl.d/*.conf /lib/sysctl.d/*.conf; do
        [[ -f "$f" ]] || continue
        [[ "$f" == "$SYSCTL_FILE" ]] && continue
        if grep -Eq '^[[:space:]]*net\.ipv4\.ip_forward[[:space:]]*=[[:space:]]*1[[:space:]]*$' "$f"; then
            return 0
        fi
    done
    return 1
}

# ---- binary provenance ------------------------------------------------------
validate_existing_binary() {
    local f="${1:-$TSUBASA_BIN}" mode
    [[ -f "$f" && ! -L "$f" ]] || die "Tsubasa binary is not a regular file: $f"
    [[ "$(stat -c '%u' -- "$f")" == "0" ]] || die "Tsubasa binary must be owned by root: $f"
    [[ -x "$f" ]] || die "Tsubasa binary is not executable: $f"
    mode="$(stat -c '%a' -- "$f")" || die "cannot stat $f"
    if (( (8#$mode & 8#022) != 0 )); then
        die "Tsubasa binary is writable by group or others (mode $mode): $f"
    fi
}

validate_binary_dir() {
    local dir="$1" mode
    [[ -d "$dir" && ! -L "$dir" ]] || die "binary directory is not a real directory: $dir"
    [[ "$(stat -c '%u' -- "$dir")" == "0" ]] || die "binary directory must be owned by root: $dir"
    mode="$(stat -c '%a' -- "$dir")" || die "cannot stat $dir"
    if (( (8#$mode & 8#022) != 0 )); then
        die "binary directory is writable by group or others (mode $mode): $dir"
    fi
}

# Download/copy a candidate, verify archive (when it is the pinned default URL)
# and member SHA-256. Sets FETCHED_CANDIDATE and, when the archive carries
# them, FETCHED_LICENSE / FETCHED_NOTICE. The caller owns TMP_DIR.
fetch_candidate() {
    local url="$1" expected="$2" download candidate hash
    FETCHED_CANDIDATE=""
    FETCHED_LICENSE=""
    FETCHED_NOTICE=""
    download="$TMP_DIR/download"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --connect-timeout 10 --max-time 180 -o "$download" "$url" >&2 \
            || die "failed to download tsubasa-tun from $url (GitHub may be unreachable; use --tsubasa-bin PATH or --tsubasa-url MIRROR)"
    elif command -v wget >/dev/null 2>&1; then
        wget -q -O "$download" --timeout=180 --tries=1 "$url" >&2 \
            || die "failed to download tsubasa-tun from $url (use --tsubasa-bin PATH or --tsubasa-url MIRROR)"
    else
        die "neither curl nor wget is installed; cannot download tsubasa-tun (use --tsubasa-bin PATH)"
    fi
    [[ -s "$download" ]] || die "download from $url produced an empty file"
    case "${url%%\?*}" in
        *.tar.gz|*.tgz)
            if [[ "$url" == "$TSUBASA_DEFAULT_URL" ]]; then
                hash="$(sha256_of "$download")" || die "cannot hash downloaded archive"
                if [[ "$hash" != "$TSUBASA_ARCHIVE_SHA256" ]]; then
                    die "downloaded Tsubasa archive SHA-256 mismatch (got $hash, expected $TSUBASA_ARCHIVE_SHA256); refusing to extract"
                fi
            else
                warn "custom archive URL: the archive hash is not pinned; the extracted tsubasa-tun member is verified against the pinned SHA-256"
            fi
            mkdir -m 700 -- "$TMP_DIR/extract" || die "cannot create archive extraction directory"
            # LICENSE and NOTICE are extracted with the binary and installed
            # beside it (0644). They are optional in a custom archive; the
            # installer falls back to built-in legal text when they are absent.
            tar --no-same-owner --no-same-permissions -xzf "$download" -C "$TMP_DIR/extract" --wildcards '*/tsubasa-tun' '*/LICENSE' '*/NOTICE' >&2 \
                || die "failed to extract tsubasa-tun from $url"
            candidate="$(find "$TMP_DIR/extract" -type f -name tsubasa-tun -print -quit 2>/dev/null)"
            [[ -n "$candidate" ]] || die "archive from $url did not contain a tsubasa-tun file"
            FETCHED_LICENSE="$(find "$TMP_DIR/extract" -type f -name LICENSE -print -quit 2>/dev/null)"
            FETCHED_NOTICE="$(find "$TMP_DIR/extract" -type f -name NOTICE -print -quit 2>/dev/null)"
            ;;
        *)
            candidate="$download"
            ;;
    esac
    hash="$(sha256_of "$candidate")" || die "cannot hash downloaded tsubasa-tun candidate"
    if [[ "$hash" != "$expected" ]]; then
        die "tsubasa-tun candidate SHA-256 mismatch (got $hash, expected $expected); refusing to install"
    fi
    FETCHED_CANDIDATE="$candidate"
}

verify_candidate_version() {
    local candidate="$1" out
    out="$("$candidate" -version 2>&1 | head -n 1 || true)"
    [[ "$out" == "tsubasa-tun $TSUBASA_TUN_VERSION "* ]] \
        || die "candidate does not report 'tsubasa-tun $TSUBASA_TUN_VERSION' (got: ${out:-no output}); wrong architecture or build"
}

# Resolve the verified candidate path. If an installed binary already matches
# the pinned hash and no explicit source was requested, reuse it (no download).
# Sets RESOLVED_CANDIDATE and CANDIDATE_LICENSE / CANDIDATE_NOTICE (may be empty).
resolve_candidate() {
    local existing_hash="" candidate
    RESOLVED_CANDIDATE=""
    CANDIDATE_LICENSE=""
    CANDIDATE_NOTICE=""
    if [[ -n "$OPT_BIN" ]]; then
        [[ -f "$OPT_BIN" ]] || die "--tsubasa-bin file not found: $OPT_BIN"
        candidate="$OPT_BIN"
        [[ "$(sha256_of "$candidate")" == "$TSUBASA_BIN_SHA256" ]] \
            || die "--tsubasa-bin $OPT_BIN does not match the pinned tsubasa-tun $TSUBASA_TUN_VERSION SHA-256 $TSUBASA_BIN_SHA256"
    elif [[ -z "$OPT_URL" && -f "$TSUBASA_BIN" ]]; then
        existing_hash="$(sha256_of "$TSUBASA_BIN" || true)"
        if [[ "$existing_hash" == "$TSUBASA_BIN_SHA256" ]]; then
            validate_existing_binary "$TSUBASA_BIN"
            verify_candidate_version "$TSUBASA_BIN"
            RESOLVED_CANDIDATE="$TSUBASA_BIN"
            return 0
        fi
        fetch_candidate "$TSUBASA_DEFAULT_URL" "$TSUBASA_BIN_SHA256"
        candidate="$FETCHED_CANDIDATE"
        CANDIDATE_LICENSE="$FETCHED_LICENSE"
        CANDIDATE_NOTICE="$FETCHED_NOTICE"
    else
        fetch_candidate "${OPT_URL:-$TSUBASA_DEFAULT_URL}" "$TSUBASA_BIN_SHA256"
        candidate="$FETCHED_CANDIDATE"
        CANDIDATE_LICENSE="$FETCHED_LICENSE"
        CANDIDATE_NOTICE="$FETCHED_NOTICE"
    fi
    verify_candidate_version "$candidate"
    RESOLVED_CANDIDATE="$candidate"
}

# ---- licensing / notices -----------------------------------------------------
# Upstream tsubasa-tun is PolyForm Noncommercial 1.0.0 with the Required Notice
# below. A release archive ships LICENSE and NOTICE; when the operator installs
# from --tsubasa-bin (no archive) or a mirror archive without those files, these
# built-in copies are installed instead, at the same 0644 paths beside the
# binary. Full license: https://polyformproject.org/licenses/noncommercial/1.0.0/
builtin_license_text() {
    cat <<'LICENSE_EOF'
# PolyForm Noncommercial License 1.0.0

<https://polyformproject.org/licenses/noncommercial/1.0.0>

## Acceptance

In order to get any license under these terms, you must agree
to them as both strict obligations and conditions to all
your licenses.

## Copyright License

The licensor grants you a copyright license for the
software to do everything you might do with the software
that would otherwise infringe the licensor's copyright
in it for any permitted purpose.  However, you may
only distribute the software according to [Distribution
License](#distribution-license) and make changes or new works
based on the software according to [Changes and New Works
License](#changes-and-new-works-license).

## Distribution License

The licensor grants you an additional copyright license
to distribute copies of the software.  Your license
to distribute covers distributing the software with
changes and new works permitted by [Changes and New Works
License](#changes-and-new-works-license).

## Notices

You must ensure that anyone who gets a copy of any part of
the software from you also gets a copy of these terms or the
URL for them above, as well as copies of any plain-text lines
beginning with `Required Notice:` that the licensor provided
with the software.  For example:

> Required Notice: Copyright Yoyodyne, Inc. (http://example.com)

## Changes and New Works License

The licensor grants you an additional copyright license to
make changes and new works based on the software for any
permitted purpose.

## Patent License

The licensor grants you a patent license for the software that
covers patent claims the licensor can license, or becomes able
to license, that you would infringe by using the software.

## Noncommercial Purposes

Any noncommercial purpose is a permitted purpose.

## Personal Uses

Personal use for research, experiment, and testing for
the benefit of public knowledge, personal study, private
entertainment, hobby projects, amateur pursuits, or religious
observance, without any anticipated commercial application,
is use for a permitted purpose.

## Noncommercial Organizations

Use by any charitable organization, educational institution,
public research organization, public safety or health
organization, environmental protection organization,
or government institution is use for a permitted purpose
regardless of the source of funding or obligations resulting
from the funding.

## Fair Use

You may have "fair use" rights for the software under the
law. These terms do not limit them.

## No Other Rights

These terms do not allow you to sublicense or transfer any of
your licenses to anyone else, or prevent the licensor from
granting licenses to anyone else.  These terms do not imply
any other licenses.

## Patent Defense

If you make any written claim that the software infringes or
contributes to infringement of any patent, your patent license
for the software granted under these terms ends immediately. If
your company makes such a claim, your patent license ends
immediately for work on behalf of your company.

## Violations

The first time you are notified in writing that you have
violated any of these terms, or done anything with the software
not covered by your licenses, your licenses can nonetheless
continue if you come into full compliance with these terms,
and take practical steps to correct past violations, within
32 days of receiving notice.  Otherwise, all your licenses
end immediately.

## No Liability

***As far as the law allows, the software comes as is, without
any warranty or condition, and the licensor will not be liable
to you for any damages arising out of these terms or the use
or nature of the software, under any kind of legal claim.***

## Definitions

The **licensor** is the individual or entity offering these
terms, and the **software** is the software the licensor makes
available under these terms.

**You** refers to the individual or entity agreeing to these
terms.

**Your company** is any legal entity, sole proprietorship,
or other kind of organization that you work for, plus all
organizations that have control over, are under the control of,
or are under common control with that organization.  **Control**
means ownership of substantially all the assets of an entity,
or the power to direct its management and policies by vote,
contract, or otherwise.  Control can be direct or indirect.

**Your licenses** are all the licenses granted to you for the
software under these terms.

**Use** means anything you do with the software requiring one
of your licenses.
LICENSE_EOF
}

builtin_notice_text() {
    cat <<'NOTICE_EOF'
Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)

tsubasa-tun 313.43 — https://github.com/AFK-in-RL/tsubasa/releases/tag/v313.43
Licensed under PolyForm Noncommercial License 1.0.0:
https://polyformproject.org/licenses/noncommercial/1.0.0/
Noncommercial use only unless separately licensed by the licensor.
NOTICE_EOF
}

install_legal_file() {
    local target="$1" source="$2" kind="$3" content
    if [[ -e "$target" || -L "$target" ]]; then
        [[ -f "$target" && ! -L "$target" ]] || die "$target is not a regular file"
        [[ "$(stat -c '%u' -- "$target")" == "0" ]] || die "$target must be owned by root"
    fi
    if [[ -n "$source" && -f "$source" && ! -L "$source" ]]; then
        atomic_write "$target" 0644 <"$source"
        log "installed upstream $kind from the release archive at $target (0644)"
    elif [[ -f "$target" && -s "$target" ]]; then
        tx_mode_before "$target"
        chmod 0644 -- "$target" || die "failed to set mode 644 on $target"
        log "kept existing $target (0644)"
    else
        if [[ "$kind" == "LICENSE" ]]; then
            content="$(builtin_license_text)"
        else
            content="$(builtin_notice_text)"
        fi
        atomic_write "$target" 0644 <<<"$content"
        log "installed built-in $kind fallback at $target (0644); upstream source: https://github.com/AFK-in-RL/tsubasa/releases/tag/v313.43"
    fi
}

ensure_legal_files() {
    install_legal_file "$TSUBASA_LICENSE" "$CANDIDATE_LICENSE" LICENSE
    install_legal_file "$TSUBASA_NOTICE" "$CANDIDATE_NOTICE" NOTICE
}

ensure_bin_dir() {
    local mode
    if [[ -L "$OPT_ROOT" || ( -e "$OPT_ROOT" && ! -d "$OPT_ROOT" ) ]]; then
        die "$OPT_ROOT is not a real directory"
    fi
    if [[ ! -e "$OPT_ROOT" ]]; then
        install -d -o root -g root -m 755 -- "$OPT_ROOT" || die "failed to create $OPT_ROOT"
        tx_dir_created "$OPT_ROOT"
        CREATED_OPT_ROOT=1
    else
        validate_binary_dir "$OPT_ROOT"
    fi
    if [[ -L "$TSUBASA_DIR" || ( -e "$TSUBASA_DIR" && ! -d "$TSUBASA_DIR" ) ]]; then
        die "$TSUBASA_DIR is not a real directory"
    fi
    if [[ ! -e "$TSUBASA_DIR" ]]; then
        install -d -o root -g root -m 755 -- "$TSUBASA_DIR" || die "failed to create $TSUBASA_DIR"
        tx_dir_created "$TSUBASA_DIR"
        CREATED_BIN_DIR=1
    else
        validate_binary_dir "$TSUBASA_DIR"
        mode="$(stat -c '%a' -- "$TSUBASA_DIR")"
        if [[ "$mode" != "755" ]]; then
            tx_mode_before "$TSUBASA_DIR"
            chmod 755 -- "$TSUBASA_DIR" || die "failed to set mode 755 on $TSUBASA_DIR"
        fi
    fi
}

install_binary() {
    local candidate="$1" expected="$2" current="" tmp
    if [[ -f "$TSUBASA_BIN" ]]; then
        validate_existing_binary "$TSUBASA_BIN"
        current="$(sha256_of "$TSUBASA_BIN" || true)"
        if [[ "$current" == "$expected" ]]; then
            if [[ "$(stat -c '%a' -- "$TSUBASA_BIN")" != "755" ]]; then
                tx_mode_before "$TSUBASA_BIN"
                chmod 755 -- "$TSUBASA_BIN" || die "failed to set mode 755 on $TSUBASA_BIN"
            fi
            TSUBASA_BIN_CHANGED=0
            return 0
        fi
    fi
    tx_file_before "$TSUBASA_BIN"
    tmp="$(mktemp "$TSUBASA_DIR/.tsubasa-tun.new.XXXXXX")" || die "mktemp failed in $TSUBASA_DIR"
    TMP_FILE="$tmp"
    if ! install -o root -g root -m 755 -- "$candidate" "$tmp"; then
        die "failed to stage tsubasa-tun in $TSUBASA_DIR"
    fi
    mv -f -- "$tmp" "$TSUBASA_BIN" || die "failed to replace $TSUBASA_BIN"
    TMP_FILE=""
    TSUBASA_BIN_CHANGED=1
    BIN_OWNED=1
    validate_existing_binary "$TSUBASA_BIN"
    [[ "$(sha256_of "$TSUBASA_BIN")" == "$expected" ]] \
        || die "installed $TSUBASA_BIN does not match expected SHA-256 $expected"
}

# ---- packages / ports / interfaces ------------------------------------------
ensure_packages() {
    local pkgs=() need
    command -v nft >/dev/null 2>&1 || pkgs+=(nftables)
    if ! command -v ss >/dev/null 2>&1 || ! command -v ip >/dev/null 2>&1; then
        pkgs+=(iproute2)
    fi
    command -v qrencode >/dev/null 2>&1 || pkgs+=(qrencode)
    command -v python3 >/dev/null 2>&1 || pkgs+=(python3)
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        pkgs+=(curl)
    fi
    if ((${#pkgs[@]} == 0)); then
        return 0
    fi
    command -v apt-get >/dev/null 2>&1 || die "missing ${pkgs[*]} and apt-get is not available"
    log "installing missing packages: ${pkgs[*]}"
    DEBIAN_FRONTEND=noninteractive apt-get update -qq || die "apt-get update failed"
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${pkgs[@]}" \
        || die "apt-get install failed for: ${pkgs[*]}"
    for need in nft ss ip qrencode python3; do
        command -v "$need" >/dev/null 2>&1 || die "required tool still missing after install: $need"
    done
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        die "required tool still missing after install: curl or wget"
    fi
    NFT_BIN="$(command -v nft)"
}

port_listening() {
    local proto="$1" port="$2"
    case "$proto" in
        udp) ss -H -lun 2>/dev/null | awk -v p=":$port" '$4 ~ (p "$") { found = 1 } END { exit found ? 0 : 1 }' ;;
        tcp) ss -H -ltn 2>/dev/null | awk -v p=":$port" '$4 ~ (p "$") { found = 1 } END { exit found ? 0 : 1 }' ;;
        *) die "port_listening: unknown protocol $proto" ;;
    esac
}

our_service_configured_for_port() {
    local port="$1"
    [[ -f "$TSUBASA_UNIT" ]] && file_has_marker "$TSUBASA_UNIT" || return 1
    systemctl is-active --quiet tsubasa-stream.service || return 1
    grep -qE "^ExecStart=.* -listen 0\.0\.0\.0:${port}( |$)" "$TSUBASA_UNIT"
}

nft_table_exists() {
    command -v nft >/dev/null 2>&1 && nft list table "$NFT_FAMILY" "$NFT_TABLE" >/dev/null 2>&1
}

nft_table_has() {
    command -v nft >/dev/null 2>&1 || return 1
    nft list table "$NFT_FAMILY" "$NFT_TABLE" 2>/dev/null | grep -qF -- "$1"
}

detect_server_host() {
    local dev addr
    command -v ip >/dev/null 2>&1 || die "ip is not installed; pass --server-host HOST"
    dev="$(ip -4 route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')"
    [[ -n "$dev" ]] || die "cannot determine the default-route interface; pass --server-host HOST"
    addr="$(ip -4 -o addr show scope global dev "$dev" 2>/dev/null | awk '{ for (i = 1; i <= NF; i++) if ($i == "inet") { print $(i + 1); exit } }')"
    addr="${addr%%/*}"
    valid_ipv4 "$addr" || die "cannot determine an IPv4 address for $dev; pass --server-host HOST"
    printf '%s\n' "$addr"
}

# ---- preflight ---------------------------------------------------------------
preflight_static() {
    command -v systemctl >/dev/null 2>&1 || die "systemctl not found (systemd is required)"
    command -v sysctl >/dev/null 2>&1 || die "sysctl not found"
    local managed
    for managed in "$TSUBASA_UNIT" "$FIREWALL_UNIT" "$SYSCTL_FILE" "$NFT_FILE" "$STATE_FILE" "$PEERS_FILE" "$TSUBASA_LICENSE" "$TSUBASA_NOTICE"; do
        if [[ -L "$managed" ]]; then
            die "$managed is a symlink; refusing to manage a path that may redirect writes"
        fi
    done
    if [[ -e "$TSUBASA_UNIT" ]] && ! file_has_marker "$TSUBASA_UNIT"; then
        die "$TSUBASA_UNIT exists and was not created by this script; refusing to overwrite it"
    fi
    if [[ -e "$FIREWALL_UNIT" ]] && ! file_has_marker "$FIREWALL_UNIT"; then
        die "$FIREWALL_UNIT exists and was not created by this script; refusing to overwrite it"
    fi
    if [[ "$DNS_FORWARDER_ENABLED" == "yes" ]]; then
        local dns_managed
        for dns_managed in "$DNS_FORWARDER" "$DNS_UNIT" "$DNS_ADDR_UNIT"; do
            if [[ -L "$dns_managed" ]]; then
                die "$dns_managed is a symlink; refusing to manage a path that may redirect writes"
            fi
            if [[ -e "$dns_managed" ]] && ! file_has_marker "$dns_managed"; then
                die "$dns_managed exists and was not created by this script; refusing to overwrite it"
            fi
        done
    fi
    if [[ -e "$SYSCTL_FILE" ]] && ! file_has_marker "$SYSCTL_FILE"; then
        die "$SYSCTL_FILE exists and was not created by this script; refusing to overwrite it"
    fi
    if [[ -e "$NFT_FILE" ]] && ! file_has_marker "$NFT_FILE"; then
        die "$NFT_FILE exists and was not created by this script; refusing to overwrite it"
    fi
    if [[ -e "$STATE_FILE" ]] && ! state_is_ours; then
        die "$STATE_FILE exists and is not managed by this script; refusing to touch $STATE_DIR"
    fi
    if [[ -e "$STATE_DIR" && ! -d "$STATE_DIR" ]]; then
        die "$STATE_DIR is not a directory"
    fi
    if [[ -d "$STATE_DIR" ]] && [[ ! -f "$STATE_FILE" ]] && [[ -n "$(ls -A "$STATE_DIR" 2>/dev/null)" ]]; then
        die "$STATE_DIR is not empty and has no state file; it was not created by this script"
    fi
    if [[ -e "$PEERS_FILE" ]] && ! file_has_marker "$PEERS_FILE"; then
        die "$PEERS_FILE exists and was not created by this script"
    fi
    if [[ -e "$DEVICE_DIR" && ! -d "$DEVICE_DIR" ]]; then
        die "$DEVICE_DIR is not a directory"
    fi
    if [[ -d "$DEVICE_DIR" ]] && [[ ! -f "$STATE_FILE" ]] && [[ -n "$(ls -A "$DEVICE_DIR" 2>/dev/null)" ]]; then
        die "$DEVICE_DIR is not empty and there is no managed state file"
    fi
    if [[ -e "$OPT_ROOT" || -L "$OPT_ROOT" ]]; then
        validate_binary_dir "$OPT_ROOT"
    fi
    if [[ -e "$TSUBASA_DIR" || -L "$TSUBASA_DIR" ]]; then
        validate_binary_dir "$TSUBASA_DIR"
        if ! state_is_ours && [[ -n "$(ls -A "$TSUBASA_DIR" 2>/dev/null)" ]]; then
            die "$TSUBASA_DIR exists, is not empty and is not managed by this script; refusing to touch it"
        fi
    fi
    if [[ -e "$TSUBASA_BIN" || -L "$TSUBASA_BIN" ]]; then
        validate_existing_binary "$TSUBASA_BIN"
        if ! state_is_ours; then
            die "$TSUBASA_BIN exists without managed state; refusing to overwrite a foreign binary"
        fi
    fi
    if [[ -e "$OUT_DIR" || -L "$OUT_DIR" ]]; then
        validate_out_dir_path "$OUT_DIR" || die "output directory is not safe: $OUT_DIR"
    fi
    [[ -e "$TUN_DEVICE" ]] || die "$TUN_DEVICE is missing; this host cannot run tsubasa-tun TUN mode (enable TUN/TAP)"
}

preflight_conflicts() {
    if nft_table_exists; then
        if ! state_is_ours; then
            die "nft table $NFT_FAMILY $NFT_TABLE already exists but is not managed by this script; refusing to overwrite it"
        fi
    fi
    if port_listening udp "$LISTEN_PORT"; then
        if ! our_service_configured_for_port "$LISTEN_PORT"; then
            die "UDP $LISTEN_PORT is already in use by a process that is not this deployment; choose another --port"
        fi
    fi
    if command -v ip >/dev/null 2>&1 && ip link show dev "$TUN_IF" >/dev/null 2>&1; then
        if ! { state_is_ours && systemctl is-active --quiet tsubasa-stream.service; }; then
            die "network interface $TUN_IF already exists and is not owned by tsubasa-stream.service"
        fi
    fi
}

ensure_state_dirs() {
    local mode
    if [[ ! -e "$STATE_DIR" ]]; then
        install -d -o root -g root -m 700 -- "$STATE_DIR" || die "failed to create $STATE_DIR"
        tx_dir_created "$STATE_DIR"
    else
        [[ -d "$STATE_DIR" && ! -L "$STATE_DIR" ]] || die "$STATE_DIR is not a real directory"
        [[ "$(stat -c '%u' -- "$STATE_DIR")" == "0" ]] || die "$STATE_DIR must be owned by root"
        mode="$(stat -c '%a' -- "$STATE_DIR")"
        if [[ "$mode" != "700" ]]; then
            tx_mode_before "$STATE_DIR"
            chmod 700 -- "$STATE_DIR" || die "failed to set mode 700 on $STATE_DIR"
        fi
    fi
    if [[ ! -e "$DEVICE_DIR" ]]; then
        install -d -o root -g root -m 700 -- "$DEVICE_DIR" || die "failed to create $DEVICE_DIR"
        tx_dir_created "$DEVICE_DIR"
    else
        [[ -d "$DEVICE_DIR" && ! -L "$DEVICE_DIR" ]] || die "$DEVICE_DIR is not a real directory"
        [[ "$(stat -c '%u' -- "$DEVICE_DIR")" == "0" ]] || die "$DEVICE_DIR must be owned by root"
        mode="$(stat -c '%a' -- "$DEVICE_DIR")"
        if [[ "$mode" != "700" ]]; then
            tx_mode_before "$DEVICE_DIR"
            chmod 700 -- "$DEVICE_DIR" || die "failed to set mode 700 on $DEVICE_DIR"
        fi
    fi
}

# ---- applying the service/network changes -----------------------------------
start_or_update_firewall() {
    local unit="tsubasa-stream-firewall.service"
    if systemctl is-active --quiet "$unit"; then
        if ((FW_UNIT_CHANGED || NFT_CHANGED)); then
            # Record the intent before the action: a failed restart can leave
            # the unit stopped, and rollback must bring the old config back.
            tx_record restarted "$unit"
            systemctl restart "$unit" >/dev/null 2>&1 || die "failed to restart $unit"
        fi
    else
        tx_record started "$unit"
        systemctl start "$unit" >/dev/null 2>&1 || die "failed to start $unit"
    fi
    if ! systemctl is-enabled --quiet "$unit" 2>/dev/null; then
        tx_record enabled "$unit"
        systemctl enable "$unit" >/dev/null 2>&1 || die "failed to enable $unit"
    fi
}

start_or_update_dns() {
    # Runs after start_or_update_service: the TUN may have been recreated by the
    # main service restart, which drops secondary addresses on it. The forwarder
    # holds an already-bound UDP socket (valid once the address returns), so the
    # address only needs to be re-added -- without restarting either unit.
    local addr_unit="tsubasa-stream-dns-addr.service" unit="tsubasa-stream-dns.service"
    local i
    for ((i = 0; i < 50; i++)); do
        if ip link show dev "$TUN_IF" >/dev/null 2>&1; then break; fi
        sleep 0.2
    done
    ip addr replace "$(dns_forwarder_addr)/32" dev "$TUN_IF" >/dev/null 2>&1 || true
    if systemctl is-active --quiet "$addr_unit"; then
        if ((DNS_ADDR_UNIT_CHANGED)); then
            tx_record restarted "$addr_unit"
            systemctl restart "$addr_unit" >/dev/null 2>&1 || die "failed to restart $addr_unit"
        fi
    else
        tx_record started "$addr_unit"
        systemctl start "$addr_unit" >/dev/null 2>&1 || die "failed to start $addr_unit"
    fi
    if systemctl is-active --quiet "$unit"; then
        if ((DNS_UNIT_CHANGED || DNS_FWD_CHANGED)); then
            tx_record restarted "$unit"
            systemctl restart "$unit" >/dev/null 2>&1 || die "failed to restart $unit"
        fi
    else
        tx_record started "$unit"
        systemctl start "$unit" >/dev/null 2>&1 || die "failed to start $unit"
    fi
    local u
    for u in "$addr_unit" "$unit"; do
        if ! systemctl is-enabled --quiet "$u" 2>/dev/null; then
            tx_record enabled "$u"
            systemctl enable "$u" >/dev/null 2>&1 || die "failed to enable $u"
        fi
    done
}

start_or_update_service() {
    local unit="tsubasa-stream.service"
    if systemctl is-active --quiet "$unit"; then
        if ((UNIT_CHANGED || TSUBASA_BIN_CHANGED)); then
            tx_record restarted "$unit"
            systemctl restart "$unit" >/dev/null 2>&1 || die "failed to restart $unit"
        elif ((PEERS_CHANGED)); then
            tx_record reloaded "$unit"
            systemctl reload "$unit" >/dev/null 2>&1 || die "failed to reload $unit"
        fi
    else
        tx_record started "$unit"
        systemctl start "$unit" >/dev/null 2>&1 || die "failed to start $unit"
    fi
    if ! systemctl is-enabled --quiet "$unit" 2>/dev/null; then
        tx_record enabled "$unit"
        systemctl enable "$unit" >/dev/null 2>&1 || die "failed to enable $unit"
    fi
}

# ---- self-check / doctor -----------------------------------------------------
run_checks() {
    local fatal="$1" failures=0
    local timeout="$SELF_CHECK_TIMEOUT" poll="$SELF_CHECK_POLL_INTERVAL" deadline
    [[ "$timeout" =~ ^[0-9]+$ ]] || timeout=10
    [[ "$poll" =~ ^[0-9]+(\.[0-9]+)?$ ]] || poll=0.2
    deadline=$((SECONDS + timeout))
    local label="self-check"
    ((fatal)) || label="doctor"

    check() {
        local desc="$1"
        shift
        if "$@" >/dev/null 2>&1; then
            printf '  [ OK ] %s\n' "$desc"
        else
            printf '  [FAIL] %s\n' "$desc"
            failures=$((failures + 1))
        fi
    }
    check_wait() {
        local desc="$1"
        shift
        while :; do
            if "$@" >/dev/null 2>&1; then
                printf '  [ OK ] %s\n' "$desc"
                return 0
            fi
            if ((SECONDS >= deadline)); then
                printf '  [FAIL] %s (after waiting up to %ss)\n' "$desc" "$timeout"
                failures=$((failures + 1))
                return 0
            fi
            sleep "$poll" 2>/dev/null || sleep 1
        done
    }
    file_mode_is() { [[ "$(stat -c '%a' -- "$1" 2>/dev/null)" == "$2" ]]; }
    file_owned_by_root() { [[ "$(stat -c '%u' -- "$1" 2>/dev/null)" == "0" ]]; }
    ip_forward_is_one() { [[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null)" == "1" ]]; }
    dns_units_ok() {
        file_has_marker "$DNS_UNIT" && file_has_marker "$DNS_ADDR_UNIT" &&
            grep -qF -- "ExecStart=/usr/bin/python3 $DNS_FORWARDER" "$DNS_UNIT" &&
            grep -qF -- "ip addr replace $(dns_forwarder_addr)/32 dev $TUN_IF" "$DNS_ADDR_UNIT"
    }
    dns_forwarder_answers() {
        python3 - "$(dns_forwarder_addr)" <<'PY'
import socket, struct, sys
srv = sys.argv[1]
hdr = struct.pack(">HHHHHH", 0x4b1d, 0x0100, 1, 0, 0, 0)
qn = b"".join(bytes([len(p)]) + p.encode() for p in "example.com".split(".")) + b"\x00" + struct.pack(">HH", 1, 1)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(4)
s.sendto(hdr + qn, (srv, 53))
data, _ = s.recvfrom(4096)
flags = struct.unpack(">H", data[2:4])[0]
ancount = struct.unpack(">H", data[6:8])[0]
sys.exit(0 if (flags & 0x8000) and (flags & 0xF) == 0 and ancount >= 1 else 1)
PY
    }
    dns_no_dot() {
        ! timeout 3 bash -c "exec 3<>/dev/tcp/$(dns_forwarder_addr)/853" 2>/dev/null
    }
    tun_interface_ok() {
        ip -4 -o addr show dev "$TUN_IF" 2>/dev/null | grep -q "inet ${SERVER_TUN_ADDR} "
    }
    binary_matches_state() {
        local expected actual mode
        expected="$(state_get TSUBASA_SHA256 || true)"
        [[ -n "$expected" ]] || return 1
        actual="$(sha256_of "$TSUBASA_BIN" 2>/dev/null)" || return 1
        [[ "$actual" == "$expected" ]] || return 1
        [[ -f "$TSUBASA_BIN" && ! -L "$TSUBASA_BIN" && -x "$TSUBASA_BIN" ]] || return 1
        [[ "$(stat -c '%u' -- "$TSUBASA_BIN" 2>/dev/null)" == "0" ]] || return 1
        mode="$(stat -c '%a' -- "$TSUBASA_BIN" 2>/dev/null)" || return 1
        (( (8#$mode & 8#022) == 0 )) || return 1
    }
    binary_reports_pinned_version() {
        local out
        out="$("$TSUBASA_BIN" -version 2>&1 | head -n 1 || true)"
        [[ "$out" == "tsubasa-tun $TSUBASA_TUN_VERSION "* ]]
    }
    unit_exec_ok() {
        local line
        line="$(grep -m1 '^ExecStart=' "$TSUBASA_UNIT" 2>/dev/null)" || return 1
        [[ "$line" == "ExecStart=$TSUBASA_BIN -mode server -listen 0.0.0.0:$LISTEN_PORT "* ]] || return 1
        [[ "$line" == *" -tun-addr $SERVER_TUN_ADDR -tun $TUN_IF -fec -obfs -streams -multi -peers $PEERS_FILE -transport udp -firewall=false"* ]] || return 1
        [[ "$line" != *" -gateway"* && "$line" != *" -password"* ]]
    }
    unit_hardening_ok() {
        grep -qx 'AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW' "$TSUBASA_UNIT" 2>/dev/null \
            && grep -qx 'DeviceAllow=/dev/net/tun rw' "$TSUBASA_UNIT" 2>/dev/null \
            && grep -qx 'ProtectKernelTunables=yes' "$TSUBASA_UNIT" 2>/dev/null
    }
    state_version_ok() {
        [[ "$(state_get VERSION || true)" == "$STATE_VERSION" && "$(state_get TSUBASA_VERSION || true)" == "$TSUBASA_TUN_VERSION" ]]
    }
    peers_file_ok() {
        [[ -f "$PEERS_FILE" ]] && file_has_marker "$PEERS_FILE" && [[ "$(stat -c '%a' -- "$PEERS_FILE")" == "600" ]]
    }
    devices_present() {
        local n
        n="$(device_count)"
        [[ "$n" -ge 1 && "$n" -le "$MAX_DEVICES" ]]
    }
    device_files_private() {
        local f
        for f in "$DEVICE_DIR"/*; do
            [[ -f "$f" ]] || continue
            [[ "$(stat -c '%a' -- "$f")" == "600" ]] || return 1
            [[ "$(stat -c '%u' -- "$f")" == "0" ]] || return 1
        done
        return 0
    }
    client_outputs_private() {
        local name toml png
        while IFS= read -r name; do
            [[ -n "$name" ]] || continue
            toml="$OUT_DIR/$name.toml"
            png="$OUT_DIR/$name.png"
            [[ -f "$toml" && -f "$png" ]] || return 1
            [[ "$(stat -c '%a' -- "$toml")" == "600" && "$(stat -c '%a' -- "$png")" == "600" ]] || return 1
            [[ "$(stat -c '%u' -- "$toml")" == "0" && "$(stat -c '%u' -- "$png")" == "0" ]] || return 1
            head -c 8 -- "$png" | cmp -s - <(printf '\211PNG\r\n\032\n') || return 1
        done < <(device_names_sorted)
        return 0
    }
    no_shared_password_in_unit() {
        [[ -f "$TSUBASA_UNIT" ]] && ! grep -qE '^EnvironmentFile=|TSUBASA_PASSWORD| -password ' "$TSUBASA_UNIT"
    }
    legal_files_mode_ok() {
        [[ -f "$TSUBASA_LICENSE" && ! -L "$TSUBASA_LICENSE" ]] || return 1
        [[ -f "$TSUBASA_NOTICE" && ! -L "$TSUBASA_NOTICE" ]] || return 1
        [[ "$(stat -c '%a %u' -- "$TSUBASA_LICENSE")" == "644 0" ]] || return 1
        [[ "$(stat -c '%a %u' -- "$TSUBASA_NOTICE")" == "644 0" ]] || return 1
        return 0
    }
    license_text_ok() {
        [[ -f "$TSUBASA_LICENSE" ]] && grep -qF -- "PolyForm Noncommercial License 1.0.0" "$TSUBASA_LICENSE"
    }
    notice_text_ok() {
        [[ -f "$TSUBASA_NOTICE" ]] && grep -qF -- "Required Notice: Copyright 2026 AFK-in-RL (https://github.com/AFK-in-RL)" "$TSUBASA_NOTICE"
    }

    # During install/upgrade the effective mode decides: an explicit "no" must
    # not fail on a foreign file left at a forwarder path. doctor has no
    # effective mode and checks by presence, so a broken installation is
    # still reported.
    local dns_check=0
    if [[ "$DNS_FORWARDER_ENABLED" == "yes" ]]; then
        dns_check=1
    elif [[ -z "$DNS_FORWARDER_ENABLED" ]] && dns_forwarder_installed; then
        dns_check=1
    fi
    printf '[tsubasa-stream] %s\n' "$label" >&2
    check_wait "tsubasa-stream.service active" systemctl is-active --quiet tsubasa-stream.service
    check_wait "tsubasa-stream-firewall.service active" systemctl is-active --quiet tsubasa-stream-firewall.service
    if ((dns_check)); then
        check_wait "tsubasa-stream-dns.service active" systemctl is-active --quiet tsubasa-stream-dns.service
        check "DNS forwarder units are ours" dns_units_ok
        check_wait "DNS forwarder listens on $(dns_forwarder_addr):53" port_listening udp 53
        check "DNS forwarder answers a plain UDP 53 query" dns_forwarder_answers
        check "DNS forwarder serves no DoT on 853" dns_no_dot
    else
        printf '  [ OK ] DNS forwarder not installed (not used by default)\n'
    fi
    check "service unit is ours and starts the pinned binary with expected flags" unit_exec_ok
    check "service unit has TUN capabilities and does not own kernel forwarding" unit_hardening_ok
    check "service unit contains no shared-password source" no_shared_password_in_unit
    check_wait "UDP $LISTEN_PORT is listening" port_listening udp "$LISTEN_PORT"
    check_wait "TUN interface $TUN_IF has $SERVER_TUN_ADDR" tun_interface_ok
    check_wait "nft table $NFT_FAMILY $NFT_TABLE exists" nft_table_exists
    check "nft: accept udp/$LISTEN_PORT" nft_table_has "udp dport $LISTEN_PORT accept"
    check "nft: forward from $TUN_IF" nft_table_has "iifname \"$TUN_IF\" oifname != \"$TUN_IF\" accept"
    check "nft: masquerade $CLIENT_SUBNET from $TUN_IF" nft_table_has "iifname \"$TUN_IF\" ip saddr $CLIENT_SUBNET oifname != \"$TUN_IF\" masquerade"
    check "net.ipv4.ip_forward = 1" ip_forward_is_one
    check "sysctl file is ours and sets ip_forward" file_has_marker "$SYSCTL_FILE"
    check "tsubasa-tun matches recorded SHA-256 and is root-owned, not group/world-writable" binary_matches_state
    check "tsubasa-tun reports pinned version $TSUBASA_TUN_VERSION" binary_reports_pinned_version
    check "$TSUBASA_BIN is mode 755" file_mode_is "$TSUBASA_BIN" 755
    check "LICENSE and NOTICE installed beside tsubasa-tun as root-owned mode 644" legal_files_mode_ok
    check "LICENSE text is PolyForm Noncommercial 1.0.0" license_text_ok
    check "NOTICE carries the upstream Required Notice" notice_text_ok
    check "state dir mode 700" file_mode_is "$STATE_DIR" 700
    check "devices dir mode 700" file_mode_is "$DEVICE_DIR" 700
    check "state file mode 600" file_mode_is "$STATE_FILE" 600
    check "peers.toml mode 600 and ours" peers_file_ok
    check "at least one and at most $MAX_DEVICES devices" devices_present
    check "device credential files are root-owned mode 600" device_files_private
    check "client TOML and PNG files are root-owned mode 600" client_outputs_private
    check "state records script version $SCRIPT_VERSION and tsubasa-tun $TSUBASA_TUN_VERSION" state_version_ok
    check "out-dir is mode 700" file_mode_is "$OUT_DIR" 700

    if ((failures > 0)); then
        if ((fatal)); then
            die "self-check failed: $failures item(s); fix before handing out client configs"
        fi
        printf '[tsubasa-stream] doctor: %s check(s) failed\n' "$failures" >&2
        return 1
    fi
    log "$label passed"
    return 0
}

self_check() {
    run_checks 1
}

# ---- install / upgrade -------------------------------------------------------
print_install_plan() {
    local mode="$1" state_existed="$2" current="" action
    log "dry-run: no files, services, rules or sysctl values will be changed"
    if ((state_existed)); then
        log "dry-run: existing deployment found; mode=$mode (re-apply/upgrade, preserve devices and passwords)"
    else
        log "dry-run: fresh installation; mode=$mode"
    fi
    log "dry-run: tsubasa-tun $TSUBASA_TUN_VERSION ($TSUBASA_ARCH), pinned SHA-256 $TSUBASA_BIN_SHA256"
    if [[ -n "$OPT_BIN" ]]; then
        log "dry-run: would verify local candidate $OPT_BIN against the pinned SHA-256"
    elif [[ -z "$OPT_URL" && -f "$TSUBASA_BIN" ]]; then
        current="$(sha256_of "$TSUBASA_BIN" || true)"
        if [[ "$current" == "$TSUBASA_BIN_SHA256" ]]; then
            log "dry-run: installed binary already matches the pinned hash; would reuse $TSUBASA_BIN"
        else
            log "dry-run: would download $TSUBASA_DEFAULT_URL, verify archive/member SHA-256, and replace $TSUBASA_BIN"
        fi
    else
        log "dry-run: would download ${OPT_URL:-$TSUBASA_DEFAULT_URL}, verify archive/member SHA-256, and install $TSUBASA_BIN"
    fi
    log "dry-run: binary target $TSUBASA_BIN (mode 755); never touches $OPT_ROOT/tsubasa-tun"
    log "dry-run: would install LICENSE and NOTICE at $TSUBASA_LICENSE and $TSUBASA_NOTICE (0644; upstream archive copies or built-in PolyForm Noncommercial 1.0.0 text / Required Notice)"
    log "dry-run: would write $TSUBASA_UNIT, $FIREWALL_UNIT, $SYSCTL_FILE"
    log "dry-run: would write $NFT_FILE and load only table $NFT_FAMILY $NFT_TABLE (udp/$LISTEN_PORT accept, forward/NAT for $TUN_IF / $CLIENT_SUBNET)"
    log "dry-run: would ensure net.ipv4.ip_forward=1 (current original recorded: ${IP_FORWARD_ORIGINAL:-$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo unknown)})"
    log "dry-run: would write state $STATE_DIR (0700), peers $PEERS_FILE (0600), device files in $DEVICE_DIR (0600)"
    if [[ ! -f "$DEVICE_DIR/${OPT_DEVICE:-phone-01}" ]] && [[ "$(device_count)" -eq 0 ]]; then
        log "dry-run: would create first device '${OPT_DEVICE:-phone-01}' at the next free tunnel address"
    elif ((OPT_DEVICE_GIVEN)) && [[ ! -f "$DEVICE_DIR/$OPT_DEVICE" ]]; then
        log "dry-run: would add device '$OPT_DEVICE' at the next free tunnel address"
    else
        log "dry-run: would keep existing device(s) and passwords"
    fi
    log "dry-run: would enable/start tsubasa-stream.service and tsubasa-stream-firewall.service"
    if [[ "$DNS_FORWARDER_ENABLED" == "yes" ]]; then
        if dns_forwarder_installed; then
            log "dry-run: would keep the tunnel DNS forwarder and refresh it if needed ($DNS_FORWARDER on $(dns_forwarder_addr):53, plain UDP only; the Android app's system resolver)"
        else
            log "dry-run: would install and start the tunnel DNS forwarder ($DNS_FORWARDER on $(dns_forwarder_addr):53, plain UDP only; the Android app's system resolver)"
        fi
    elif dns_forwarder_installed; then
        log "dry-run: would remove the tunnel DNS forwarder ($DNS_UNIT, $DNS_ADDR_UNIT, $DNS_FORWARDER and $(dns_forwarder_addr)/32 on $TUN_IF); it is optional and off by default"
    else
        log "dry-run: would omit the tunnel DNS forwarder (not installed; optional, off by default; pass --dns-forwarder to install it)"
    fi
    log "dry-run: would write client TOML and QR PNG files to $OUT_DIR (0700, files 0600):"
    if [[ -f "$DEVICE_DIR/${OPT_DEVICE:-phone-01}" ]] || [[ "$(device_count)" -gt 0 ]]; then
        while IFS= read -r action; do
            [[ -n "$action" ]] && log "dry-run:   $OUT_DIR/$action.toml and .png"
        done < <(device_names_sorted)
    fi
    if ((OPT_DEVICE_GIVEN)) && [[ ! -f "$DEVICE_DIR/$OPT_DEVICE" ]]; then
        log "dry-run:   $OUT_DIR/$OPT_DEVICE.toml and .png"
    elif [[ "$(device_count)" -eq 0 ]]; then
        log "dry-run:   $OUT_DIR/${OPT_DEVICE:-phone-01}.toml and .png"
    fi
    log "dry-run: would run self-check; no secrets are printed"
}

run_install() {
    local mode="$1" state_existed=0 candidate=""
    require_root
    detect_arch
    apply_arch_defaults

    if state_is_ours; then
        state_existed=1
        load_state
    elif [[ "$mode" == "upgrade" ]]; then
        die "no managed tsubasa-stream deployment found; run install first"
    fi

    if [[ "$mode" == "install" ]]; then
        [[ -n "$OPT_PORT" ]] && LISTEN_PORT="$OPT_PORT"
        [[ -n "$OPT_SERVER_HOST" ]] && SERVER_HOST="$OPT_SERVER_HOST"
        [[ -n "$OPT_OUT_DIR" ]] && OUT_DIR="$OPT_OUT_DIR"
    fi
    resolve_dns_forwarder_mode "$mode"
    validate_port "$LISTEN_PORT" || die "invalid port: $LISTEN_PORT (use 1-65535)"
    if [[ -n "$SERVER_HOST" ]]; then
        validate_server_host "$SERVER_HOST" || die "invalid server host: $SERVER_HOST"
    fi
    validate_out_dir_path "$OUT_DIR" || die "output directory is not safe: $OUT_DIR (must be an absolute, root-owned, non-symlink directory; shared system directories are refused)"
    if ((OPT_DEVICE_GIVEN)); then
        validate_device_name "$OPT_DEVICE" || die "invalid device name: $OPT_DEVICE"
    fi
    if [[ -n "$OPT_BIN" && -n "$OPT_URL" ]]; then
        die "--tsubasa-bin and --tsubasa-url are mutually exclusive"
    fi

    preflight_static

    if ((DRY_RUN)); then
        if [[ -z "$SERVER_HOST" ]]; then
            SERVER_HOST="$(detect_server_host 2>/dev/null || true)"
        fi
        print_install_plan "$mode" "$state_existed"
        return 0
    fi

    ensure_packages
    preflight_conflicts
    if [[ -z "$SERVER_HOST" ]]; then
        SERVER_HOST="$(detect_server_host)"
    fi

    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tsubasa-stream-work.XXXXXX")" || die "cannot create temporary work directory"
    chmod 700 -- "$TMP_DIR" || die "cannot secure temporary work directory"

    tx_begin 1
    ensure_bin_dir
    resolve_candidate
    candidate="$RESOLVED_CANDIDATE"
    [[ -n "$candidate" ]] || die "could not resolve a verified tsubasa-tun candidate"
    install_binary "$candidate" "$TSUBASA_BIN_SHA256"
    ensure_legal_files
    ensure_state_dirs

    # First device: on a fresh install always; on re-install only if explicitly named and missing.
    if [[ "$mode" == "install" ]]; then
        if [[ "$(device_count)" -eq 0 ]]; then
            create_device "${OPT_DEVICE:-phone-01}"
        elif ((OPT_DEVICE_GIVEN)) && [[ ! -f "$DEVICE_DIR/$OPT_DEVICE" ]]; then
            create_device "$OPT_DEVICE"
        fi
    fi
    [[ "$(device_count)" -ge 1 ]] || die "no devices configured; refusing to start a server nobody can enroll"

    # Persisted original forwarding value is captured only once.
    if [[ -z "$IP_FORWARD_ORIGINAL" ]]; then
        local cur
        cur="$(sysctl -n net.ipv4.ip_forward 2>/dev/null | tr -d '[:space:]')"
        [[ "$cur" == "0" || "$cur" == "1" ]] || die "cannot read net.ipv4.ip_forward (got '${cur:-empty}')"
        IP_FORWARD_ORIGINAL="$cur"
    fi

    atomic_write "$PEERS_FILE" 0600 <<<"$(render_peers_toml)"
    PEERS_CHANGED="$WRITE_CHANGED"
    write_sysctl_conf
    write_nft_rules
    write_firewall_unit
    write_tsubasa_unit
    if [[ "$DNS_FORWARDER_ENABLED" == "yes" ]]; then
        write_dns_forwarder
        write_dns_units
    else
        # Default/off: remove only our own previously installed forwarder.
        remove_dns_forwarder
    fi
    atomic_write "$STATE_FILE" 0600 <<<"$(render_state)"

    # Enable IPv4 forwarding (live) and journal the previous value if changed.
    local cur_fwd
    cur_fwd="$(sysctl -n net.ipv4.ip_forward 2>/dev/null | tr -d '[:space:]')"
    if [[ "$cur_fwd" != "1" ]]; then
        tx_record "forward	$cur_fwd"
        sysctl -q -w net.ipv4.ip_forward=1 >/dev/null || die "failed to enable net.ipv4.ip_forward"
    fi

    systemctl daemon-reload >/dev/null 2>&1 || die "systemctl daemon-reload failed"
    start_or_update_firewall
    start_or_update_service
    if [[ "$DNS_FORWARDER_ENABLED" == "yes" ]]; then
        start_or_update_dns
    fi

    # Generate client configs/QR only after the server is verified; any failure
    # here rolls the whole operation back.
    write_all_device_outputs
    self_check
    tx_commit
    log "install complete (mode=$mode, tsubasa-tun $TSUBASA_TUN_VERSION)"
    log "server: $SERVER_HOST UDP $LISTEN_PORT, TUN $TUN_IF ($SERVER_TUN_ADDR), table $NFT_FAMILY $NFT_TABLE"
    if [[ "$DNS_FORWARDER_ENABLED" == "yes" ]]; then
        log "DNS forwarder: enabled ($(dns_forwarder_addr):53, plain UDP only)"
    else
        log "DNS forwarder: not installed (optional, off by default)"
    fi
    log "device configs are in $OUT_DIR (0700); files are 0600 and contain passwords"
    while IFS= read -r name; do
        [[ -n "$name" ]] && log "  device '$name': $OUT_DIR/$name.toml and $OUT_DIR/$name.png"
    done < <(device_names_sorted)
    log "display a QR on this terminal with: $SCRIPT_NAME show-qr <name>"
}

cmd_install() {
    local opt value
    while (($#)); do
        opt="$1"
        case "$opt" in
            --dns-forwarder)
                OPT_DNS_FORWARDER="yes"
                shift
                continue
                ;;
            --no-dns-forwarder)
                OPT_DNS_FORWARDER="no"
                shift
                continue
                ;;
            --server-host|--port|--out-dir|--device|--tsubasa-bin|--tsubasa-url)
                (($# >= 2)) || usage_error "$opt requires a value"
                value="$2"
                shift 2
                ;;
            --server-host=*|--port=*|--out-dir=*|--device=*|--tsubasa-bin=*|--tsubasa-url=*)
                value="${opt#*=}"
                opt="${opt%%=*}"
                shift
                ;;
            *) usage_error "unknown install option: $opt" ;;
        esac
        case "$opt" in
            --server-host) OPT_SERVER_HOST="$value" ;;
            --port) OPT_PORT="$value" ;;
            --out-dir) OPT_OUT_DIR="$value" ;;
            --device) OPT_DEVICE="$value"; OPT_DEVICE_GIVEN=1 ;;
            --tsubasa-bin) OPT_BIN="$value" ;;
            --tsubasa-url) OPT_URL="$value" ;;
        esac
    done
    run_install install
}

cmd_upgrade() {
    local opt value
    while (($#)); do
        opt="$1"
        case "$opt" in
            --dns-forwarder)
                OPT_DNS_FORWARDER="yes"
                shift
                continue
                ;;
            --no-dns-forwarder)
                OPT_DNS_FORWARDER="no"
                shift
                continue
                ;;
            --tsubasa-bin|--tsubasa-url)
                (($# >= 2)) || usage_error "$opt requires a value"
                value="$2"
                shift 2
                ;;
            --tsubasa-bin=*|--tsubasa-url=*)
                value="${opt#*=}"
                opt="${opt%%=*}"
                shift
                ;;
            *) usage_error "unknown upgrade option: $opt" ;;
        esac
        case "$opt" in
            --tsubasa-bin) OPT_BIN="$value" ;;
            --tsubasa-url) OPT_URL="$value" ;;
        esac
    done
    run_install upgrade
}

# ---- status / doctor ---------------------------------------------------------
cmd_status() {
    (($# == 0)) || usage_error "status takes no arguments"
    if ! state_is_ours; then
        if [[ -e "$TSUBASA_UNIT" || -e "$STATE_DIR" ]]; then
            log "not installed by this script (found files without our marker/state)"
        else
            log "not installed"
        fi
        return 1
    fi
    TSUBASA_ARCH="$(state_get TSUBASA_ARCH || true)"
    [[ -n "$TSUBASA_ARCH" ]] || detect_arch
    local svc_active svc_enabled fw_active fw_enabled fwd nft_state bin_hash n
    svc_active="$(systemctl is-active tsubasa-stream.service 2>/dev/null || true)"
    svc_enabled="$(systemctl is-enabled tsubasa-stream.service 2>/dev/null || true)"
    fw_active="$(systemctl is-active tsubasa-stream-firewall.service 2>/dev/null || true)"
    fw_enabled="$(systemctl is-enabled tsubasa-stream-firewall.service 2>/dev/null || true)"
    fwd="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo unknown)"
    nft_state="absent"; nft_table_exists && nft_state="present"
    bin_hash="$(sha256_of "$TSUBASA_BIN" 2>/dev/null || echo missing)"
    n="$(device_count)"
    printf 'tsubasa-stream: installed\n'
    printf '  tsubasa-tun: %s (%s)  binary: %s\n' "$TSUBASA_TUN_VERSION" "$TSUBASA_ARCH" "$TSUBASA_BIN"
    printf '  binary sha256: %s\n' "$bin_hash"
    printf '  server host: %s  listen: udp/%s\n' "$(state_get SERVER_HOST || true)" "$(state_get LISTEN_PORT || true)"
    printf '  service: tsubasa-stream.service active=%s enabled=%s\n' "${svc_active:-unknown}" "${svc_enabled:-unknown}"
    printf '  firewall: tsubasa-stream-firewall.service active=%s enabled=%s\n' "${fw_active:-unknown}" "${fw_enabled:-unknown}"
    printf '  nft table: %s %s (%s)\n' "$NFT_FAMILY" "$NFT_TABLE" "$nft_state"
    printf '  ip_forward: %s (original before install: %s)\n' "$fwd" "$(state_get IP_FORWARD_ORIGINAL || true)"
    printf '  tun: %s %s\n' "$TUN_IF" "$SERVER_TUN_ADDR"
    local dns_state="not installed"
    if dns_forwarder_installed; then dns_state="installed"; fi
    printf '  dns forwarder: %s (optional, off by default)\n' "$dns_state"
    printf '  devices (%s):\n' "$n"
    local name
    while IFS= read -r name; do
        [[ -n "$name" ]] || continue
        printf '    %s  %s\n' "$name" "$(device_field "$name" ADDRESS || true)"
    done < <(device_names_sorted)
    printf '  out-dir: %s\n' "$(state_get OUT_DIR || true)"
    printf '  state: %s\n' "$STATE_DIR"
    printf '  license/notice: %s , %s\n' "$TSUBASA_LICENSE" "$TSUBASA_NOTICE"
    return 0
}

cmd_doctor() {
    (($# == 0)) || usage_error "doctor takes no arguments"
    require_root
    if ! state_is_ours; then
        log "not installed: $STATE_FILE is missing or not managed by this script"
        return 1
    fi
    detect_arch
    apply_arch_defaults
    load_state
    run_checks 0
}

# ---- show-qr -----------------------------------------------------------------
cmd_show_qr() {
    local name="" opt
    while (($#)); do
        opt="$1"
        case "$opt" in
            --name)
                (($# >= 2)) || usage_error "--name requires a value"
                name="$2"; shift 2 ;;
            --name=*) name="${opt#*=}"; shift ;;
            -*) usage_error "unknown show-qr option: $opt" ;;
            *)
                [[ -z "$name" ]] || usage_error "show-qr takes at most one device name"
                name="$opt"; shift ;;
        esac
    done
    require_root
    state_is_ours || die "not installed; run install first"
    detect_arch
    apply_arch_defaults
    load_state
    local names=() n
    mapfile -t names < <(device_names_sorted)
    if [[ -z "$name" ]]; then
        if [[ ${#names[@]} -eq 1 ]]; then
            name="${names[0]}"
        else
            usage_error "specify a device name (devices: ${names[*]:-none})"
        fi
    fi
    validate_device_name "$name" || die "invalid device name: $name"
    [[ -f "$DEVICE_DIR/$name" ]] || die "no such device: $name"
    command -v qrencode >/dev/null 2>&1 || die "qrencode is not installed; run install first"
    local tmp uri
    tmp="$(mktemp "${TMPDIR:-/tmp}/tsubasa-stream-qr.XXXXXX")" || die "cannot create temporary file"
    TMP_FILE="$tmp"
    chmod 600 -- "$tmp" || die "cannot secure temporary file"
    render_client_toml "$name" >"$tmp" || die "failed to render client TOML for $name"
    uri="$(enroll_uri_for_file "$tmp")" || die "failed to encode enrollment URI for $name"
    rm -f -- "$tmp"; TMP_FILE=""
    printf '[tsubasa-stream] QR for device %s (%s). This encodes a secret; do not log or screenshot it.\n' "$name" "$(device_field "$name" ADDRESS || true)" >&2
    printf '%s' "$uri" | qrencode -t ANSIUTF8 || die "qrencode failed while drawing the QR for $name"
}

# ---- new-device --------------------------------------------------------------
cmd_new_device() {
    local name="" opt
    while (($#)); do
        opt="$1"
        case "$opt" in
            --name)
                (($# >= 2)) || usage_error "--name requires a value"
                name="$2"; shift 2 ;;
            --name=*) name="${opt#*=}"; shift ;;
            -*) usage_error "unknown new-device option: $opt" ;;
            *)
                [[ -z "$name" ]] || usage_error "new-device takes at most one device name"
                name="$opt"; shift ;;
        esac
    done
    require_root
    state_is_ours || die "not installed; run install first"
    detect_arch
    apply_arch_defaults
    load_state
    validate_port "$LISTEN_PORT" || die "stored port is invalid"
    validate_server_host "$SERVER_HOST" || die "stored server host is invalid"
    if [[ -z "$name" ]]; then
        name="$(auto_device_name)" || die "no free automatic device name (maximum $MAX_DEVICES devices)"
    fi
    validate_device_name "$name" || die "invalid device name: $name (use 1-32 of A-Z a-z 0-9 _ -, starting with a letter or digit)"
    [[ ! -e "$DEVICE_DIR/$name" ]] || die "device '$name' already exists; choose another name"
    (( $(device_count) < MAX_DEVICES )) || die "maximum of $MAX_DEVICES devices reached"
    local addr
    addr="$(allocate_address)" || die "no free tunnel address"
    if ((DRY_RUN)); then
        log "dry-run: no changes will be made"
        log "dry-run: would add device '$name' at $addr, write $DEVICE_DIR/$name (0600)"
        log "dry-run: would rewrite $PEERS_FILE (0600) and reload tsubasa-stream.service with SIGHUP"
        log "dry-run: would write $OUT_DIR/$name.toml and $OUT_DIR/$name.png (0600) in a 0700 directory"
        return 0
    fi
    ensure_packages
    [[ -d "$STATE_DIR" && -d "$DEVICE_DIR" ]] || die "state directories are missing; run install again"
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tsubasa-stream-work.XXXXXX")" || die "cannot create temporary work directory"
    chmod 700 -- "$TMP_DIR" || die "cannot secure temporary work directory"
    tx_begin 0
    create_device "$name"
    atomic_write "$PEERS_FILE" 0600 <<<"$(render_peers_toml)"
    PEERS_CHANGED="$WRITE_CHANGED"
    if ((PEERS_CHANGED)); then
        tx_record reloaded tsubasa-stream.service
        systemctl reload tsubasa-stream.service >/dev/null 2>&1 || die "failed to reload tsubasa-stream.service with the new device"
        systemctl is-active --quiet tsubasa-stream.service || die "tsubasa-stream.service is not active after reload"
    fi
    write_device_outputs "$name" "$OUT_DIR"
    tx_commit
    log "new device '$name' added at $addr; server reloaded"
    log "config: $OUT_DIR/$name.toml ; QR image: $OUT_DIR/$name.png (both 0600, contain the device password)"
    log "display QR: $SCRIPT_NAME show-qr $name"
}

# ---- uninstall ---------------------------------------------------------------
cmd_uninstall() {
    (($# == 0)) || usage_error "uninstall takes no arguments"
    require_root
    local own_tsubasa=0 own_fw=0 own_sysctl=0 own_nft=0 own_state=0 own_dns=0 found=0
    file_has_marker "$TSUBASA_UNIT" && { own_tsubasa=1; found=1; }
    file_has_marker "$FIREWALL_UNIT" && { own_fw=1; found=1; }
    if dns_file_is_ours "$DNS_UNIT" || dns_file_is_ours "$DNS_ADDR_UNIT" || dns_file_is_ours "$DNS_FORWARDER"; then
        own_dns=1
        found=1
    fi
    file_has_marker "$SYSCTL_FILE" && { own_sysctl=1; found=1; }
    file_has_marker "$NFT_FILE" && { own_nft=1; found=1; }
    state_is_ours && { own_state=1; found=1; }

    if ((DRY_RUN)); then
        log "dry-run: no changes will be made"
        if ((found == 0)); then
            log "dry-run: no tsubasa-stream deployment owned by this script found; nothing would be removed"
            return 0
        fi
        ((own_tsubasa)) && log "dry-run: would disable --now tsubasa-stream.service and remove $TSUBASA_UNIT"
        ((own_fw)) && log "dry-run: would disable --now tsubasa-stream-firewall.service and remove $FIREWALL_UNIT"
        ((own_dns)) && log "dry-run: would disable --now the DNS forwarder units and remove $DNS_UNIT, $DNS_ADDR_UNIT, $DNS_FORWARDER"
        if ((own_nft || own_state)); then
            log "dry-run: would delete only nft table $NFT_FAMILY $NFT_TABLE if it exists, and remove $NFT_FILE"
        fi
        ((own_sysctl)) && log "dry-run: would remove $SYSCTL_FILE"
        if ((own_state)); then
            local orig_fwd
            orig_fwd="$(state_get IP_FORWARD_ORIGINAL || true)"
            log "dry-run: would remove managed binary $TSUBASA_BIN, its LICENSE/NOTICE ($TSUBASA_LICENSE, $TSUBASA_NOTICE), and state dir $STATE_DIR"
            if [[ "$orig_fwd" == "0" ]] && ! other_sysctl_enables_forward; then
                log "dry-run: would restore net.ipv4.ip_forward=0 (original was 0 and no other sysctl file enables it)"
            else
                log "dry-run: would leave net.ipv4.ip_forward as is (original=${orig_fwd:-unknown}, another config may enable it)"
            fi
            log "dry-run: client configs in $(state_get OUT_DIR || true) would be left in place; destroy them manually"
        fi
        return 0
    fi

    if ((found == 0)); then
        local p
        for p in "$TSUBASA_UNIT" "$FIREWALL_UNIT" "$DNS_UNIT" "$DNS_ADDR_UNIT" "$DNS_FORWARDER" "$SYSCTL_FILE"; do
            [[ -e "$p" ]] && warn "left $p (no marker from this script)"
        done
        if [[ -d "$STATE_DIR" ]]; then
            warn "left $STATE_DIR (no state marker from this script)"
        fi
        if nft_table_exists; then
            warn "left nft table $NFT_FAMILY $NFT_TABLE (no ownership record from this script)"
        fi
        log "no tsubasa-stream deployment owned by this script found; nothing to remove"
        return 0
    fi

    local orig_fwd="" config_dir="" bin_owned="0" bin_sha="" created_bin_dir="0" created_opt_root="0" bin_path=""
    if ((own_state)); then
        orig_fwd="$(state_get IP_FORWARD_ORIGINAL || true)"
        config_dir="$(state_get OUT_DIR || true)"
        bin_owned="$(state_get BIN_OWNED || echo 0)"
        bin_sha="$(state_get TSUBASA_SHA256 || true)"
        created_bin_dir="$(state_get CREATED_BIN_DIR || echo 0)"
        created_opt_root="$(state_get CREATED_OPT_ROOT || echo 0)"
        bin_path="$(state_get BIN_PATH || true)"
    fi

    # Stop only units that carry our marker, or were recorded in our state and
    # whose unit file has vanished.
    if ((own_tsubasa)); then
        systemctl disable --now tsubasa-stream.service >/dev/null 2>&1 || true
    elif ((own_state)) && [[ ! -e "$TSUBASA_UNIT" ]]; then
        systemctl disable --now tsubasa-stream.service >/dev/null 2>&1 || true
    elif [[ -e "$TSUBASA_UNIT" ]]; then
        warn "left tsubasa-stream.service untouched (unit file has no marker from this script)"
    fi
    if ((own_fw)); then
        systemctl disable --now tsubasa-stream-firewall.service >/dev/null 2>&1 || true
    elif ((own_state)) && [[ ! -e "$FIREWALL_UNIT" ]]; then
        systemctl disable --now tsubasa-stream-firewall.service >/dev/null 2>&1 || true
    elif [[ -e "$FIREWALL_UNIT" ]]; then
        warn "left tsubasa-stream-firewall.service untouched (unit file has no marker from this script)"
    fi
    if ((own_dns)); then
        remove_dns_forwarder
    elif [[ -e "$DNS_UNIT" || -e "$DNS_ADDR_UNIT" || -e "$DNS_FORWARDER" || -L "$DNS_UNIT" || -L "$DNS_ADDR_UNIT" || -L "$DNS_FORWARDER" ]]; then
        warn "left the DNS forwarder files untouched (no marker from this script)"
    fi

    # Our nft table only. The firewall unit's ExecStop normally removed it; this
    # covers a missing/inactive unit file and never flushes the ruleset.
    if command -v nft >/dev/null 2>&1 && nft_table_exists; then
        if ((own_nft || own_state)); then
            nft delete table "$NFT_FAMILY" "$NFT_TABLE" >/dev/null 2>&1 || warn "failed to delete nft table $NFT_FAMILY $NFT_TABLE; remove it manually"
            log "removed nft table $NFT_FAMILY $NFT_TABLE (owned by this deployment)"
        else
            warn "left nft table $NFT_FAMILY $NFT_TABLE (not identified as this script's resource)"
        fi
    fi

    if [[ -f "$TSUBASA_UNIT" ]]; then
        if ((own_tsubasa)); then rm -f -- "$TSUBASA_UNIT"; log "removed $TSUBASA_UNIT"; else warn "left $TSUBASA_UNIT (not created by this script)"; fi
    fi
    if [[ -f "$FIREWALL_UNIT" ]]; then
        if ((own_fw)); then rm -f -- "$FIREWALL_UNIT"; log "removed $FIREWALL_UNIT"; else warn "left $FIREWALL_UNIT (not created by this script)"; fi
    fi
    if [[ -f "$NFT_FILE" ]]; then
        if ((own_nft)); then rm -f -- "$NFT_FILE"; log "removed $NFT_FILE"; else warn "left $NFT_FILE (not created by this script)"; fi
    fi
    systemctl daemon-reload >/dev/null 2>&1 || warn "systemctl daemon-reload failed"

    if [[ -f "$SYSCTL_FILE" ]]; then
        if ((own_sysctl)); then rm -f -- "$SYSCTL_FILE"; log "removed $SYSCTL_FILE"; else warn "left $SYSCTL_FILE (not created by this script)"; fi
    fi

    # Forwarding restore policy: only restore 0 when this script recorded an
    # original value of 0, our sysctl file (or our state when the file is already
    # gone) proves ownership, the live value is still 1, and no other sysctl
    # configuration enables forwarding. Otherwise leave the live value alone.
    if ((own_state)) && [[ "$orig_fwd" == "0" ]]; then
        if [[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null || true)" == "1" ]]; then
            if other_sysctl_enables_forward; then
                log "net.ipv4.ip_forward stays 1 because another sysctl configuration enables it"
            else
                sysctl -q -w net.ipv4.ip_forward=0 || warn "failed to restore net.ipv4.ip_forward=0"
                log "restored net.ipv4.ip_forward to its pre-install value 0"
            fi
        fi
    elif ((own_state)) && [[ "$orig_fwd" == "1" ]]; then
        log "net.ipv4.ip_forward was already 1 before install; left unchanged"
    fi

    # Remove only the managed binary, and only if its bytes still match state.
    if ((own_state)) && [[ "$bin_owned" == "1" && "$bin_path" == "$TSUBASA_BIN" && -f "$bin_path" ]]; then
        local actual
        actual="$(sha256_of "$bin_path" 2>/dev/null || true)"
        if [[ -n "$bin_sha" && "$actual" == "$bin_sha" ]]; then
            rm -f -- "$bin_path" || warn "failed to remove managed $bin_path"
            log "removed managed tsubasa-tun binary $bin_path"
        else
            warn "left $bin_path: its SHA-256 no longer matches the managed deployment"
        fi
    elif ((own_state)) && [[ "$bin_owned" == "1" ]]; then
        warn "managed tsubasa-tun binary is missing or its path is not $TSUBASA_BIN; left untouched"
    fi
    # LICENSE/NOTICE live beside our binary in the dedicated directory and are
    # removed with this deployment only (never the shared /opt/tsubasa files).
    if ((own_state)); then
        local legal
        for legal in "$TSUBASA_LICENSE" "$TSUBASA_NOTICE"; do
            if [[ -f "$legal" && ! -L "$legal" ]]; then
                rm -f -- "$legal" || warn "failed to remove $legal"
                log "removed $legal"
            fi
        done
    fi
    if ((own_state)) && [[ "$created_bin_dir" == "1" && -d "$TSUBASA_DIR" ]]; then
        rmdir -- "$TSUBASA_DIR" 2>/dev/null || warn "left non-empty $TSUBASA_DIR; inspect before removing"
    fi
    if ((own_state)) && [[ "$created_opt_root" == "1" && -d "$OPT_ROOT" ]]; then
        rmdir -- "$OPT_ROOT" 2>/dev/null || true
    fi

    if ((own_state)); then
        if [[ -n "$config_dir" && -d "$config_dir" ]]; then
            warn "exported client configs in $config_dir were NOT removed; they contain passwords—destroy them manually"
        fi
        rm -rf -- "$STATE_DIR" || die "failed to remove $STATE_DIR"
        log "removed $STATE_DIR (state, devices, peers, nft rules)"
    elif [[ -d "$STATE_DIR" ]]; then
        rmdir -- "$STATE_DIR" 2>/dev/null || warn "left $STATE_DIR (not managed by this script)"
    fi

    log "uninstall finished: only this script's services, nft table, binary directory and files were removed"
    log "apt packages installed by install were NOT removed"
}

# ---- main --------------------------------------------------------------------
main() {
    local args=() a
    for a in "$@"; do
        case "$a" in
            --dry-run) DRY_RUN=1 ;;
            --help|-h) usage; exit 0 ;;
            --version) printf '%s %s (tsubasa-tun %s)\n' "$SCRIPT_NAME" "$SCRIPT_VERSION" "$TSUBASA_TUN_VERSION"; exit 0 ;;
            *) args+=("$a") ;;
        esac
    done
    set -- "${args[@]}"
    (($# >= 1)) || { usage >&2; exit 2; }
    local cmd="$1"
    shift
    trap on_exit EXIT
    case "$cmd" in
        install) cmd_install "$@" ;;
        status) cmd_status "$@" ;;
        doctor) cmd_doctor "$@" ;;
        upgrade) cmd_upgrade "$@" ;;
        uninstall) cmd_uninstall "$@" ;;
        show-qr) cmd_show_qr "$@" ;;
        new-device) cmd_new_device "$@" ;;
        *) usage_error "unknown subcommand: $cmd" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
