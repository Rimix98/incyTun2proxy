#!/usr/bin/env bash
# Shared settings, state, output and locking.

VERSION="2.0"

# ---------- settings ----------
CONF_FILE="${INCYTUN2PROXY_CONF:-/etc/incyTun2proxy.conf}"
DEFAULT_URL="socks5://127.0.0.1:10808"
TUN_NAME="tun0"
TUN_IP="10.0.0.33"          # tun2proxy tun interface address (default)
TEST_URL="${INCYTUN2PROXY_TEST_URL:-https://example.com}"
TRACE_URL="https://1.1.1.1/cdn-cgi/trace"

MAX_SESSIONS=65536          # tun2proxy session limit (its default is 200);
                            # raised for headroom so a burst of new connections cannot kill the tunnel
NOFILE=262144               # open-file limit for tun2proxy
PORT_GONE_LIMIT=20          # seconds without a listening port before the tunnel is turned off
PROXY_FAIL_LIMIT=9          # consecutive checks (≈90 s) when the proxy stops passing traffic
TUNNEL_FAIL_LIMIT=3         # consecutive checks when the tunnel fails while the proxy is alive
MAX_RESTARTS=3              # restarts per window before the tunnel is turned off
RESTART_WINDOW=300          # seconds
HEALTH_INTERVAL="${INCYTUN2PROXY_HEALTH_INTERVAL:-10}"
# Default tun2proxy settings (can be overridden in /etc/incyTun2proxy.conf:
# VERBOSITY=warn|info|debug|error|off, DNS_MODE=direct|virtual|over-tcp, MTU=1500,
# T2P_EXTRA_ARGS="--tcp-mss 1400").
T2P_VERBOSITY="${INCYTUN2PROXY_VERBOSITY:-warn}"
T2P_DNS="${INCYTUN2PROXY_DNS:-}"
T2P_MTU="${INCYTUN2PROXY_MTU:-}"
T2P_EXTRA_ARGS="${INCYTUN2PROXY_T2P_EXTRA_ARGS:-}"
# --------------------------------

STATE_DIR="${INCYTUN2PROXY_STATE_DIR:-/run/incyTun2proxy}"
LOG_FILE="${INCYTUN2PROXY_LOG:-/var/log/incyTun2proxy.log}"
PID_FILE="$STATE_DIR/tun2proxy.pid"
WD_FILE="$STATE_DIR/watchers.pid"
GUARD_PID_FILE="$STATE_DIR/guard.pid"
HEALTH_PID_FILE="$STATE_DIR/health.pid"
WATCH_STOP_FILE="$STATE_DIR/watchers.stop"
ZAPRET_FILE="$STATE_DIR/zapret.units"
BASELINE_FILE="$STATE_DIR/leak.baseline"
ROUTES_FILE="$STATE_DIR/bypass.routes"
KNOWN_FILE="$STATE_DIR/known.addrs"   # proxy server addresses; survive tunnel restarts
ACTIVE_FILE="$STATE_DIR/active.url"
WEDGE_FILE="$STATE_DIR/wedge"
RESTARTS_FILE="$STATE_DIR/restarts"
MANUAL_FILE="$STATE_DIR/manual-off"   # user turned the tunnel off manually
LOCK_FILE="$STATE_DIR/lock"
SELF="${SELF:-$(readlink -f "$0")}"
LIB_DIR="${LIB_DIR:-}"

# Where `install` puts files
INSTALL_BIN="${INCYTUN2PROXY_INSTALL_BIN:-/usr/local/bin/incyTun2proxy}"
COMPAT_AUTO="${INCYTUN2PROXY_COMPAT_AUTO:-/usr/local/bin/incyTun2proxy-auto}"
UNIT_NAME="incyTun2proxy-auto.service"
UNIT_DIR="${INCYTUN2PROXY_UNIT_DIR:-/etc/systemd/system}"
UNIT_FILE="$UNIT_DIR/$UNIT_NAME"
SHARE_DIR="${INCYTUN2PROXY_SHARE:-/usr/local/share}"
INSTALL_LIB_DIR="${INCYTUN2PROXY_INSTALL_LIB_DIR:-/usr/local/lib/incyTun2proxy}"

# Where `update` installs its tun2proxy binary and keeps the backup.
T2P_TARGET_DIR="${INCYTUN2PROXY_T2P_DIR:-/usr/local/bin}"
T2P_TARGET="$T2P_TARGET_DIR/tun2proxy-bin"
T2P_BACKUP="${INCYTUN2PROXY_T2P_BACKUP:-/usr/local/lib/incyTun2proxy/tun2proxy.bak}"
T2P_LIBC="${T2P_LIBC:-musl}"

# Parsed proxy values (filled by parse_url)
SCHEME="" HOST="" PORT="" LOCAL=0 PROXY_URL="" CURL_PROXY=""
# Proxy provider: empty for a regular proxy, "cloudflare" for Cloudflare One Client.
PROXY_PROVIDER="" PROXY_SPEC="" CLOUDFLARE=0
# Default route before the tunnel is enabled (filled by detect_gw)
GW="" DEV=""
# tun2proxy launch command (filled by cmd_on)
T2P_BIN="" T2P_ARGS=()
# Set to 1 during restart: do not restore or re-stop zapret.
KEEP_ZAPRET=0
# Bypass addresses already added to routes, and cached proxy process name
declare -A KNOWN=()
PROXY_NAME=""

# ---------- output ----------
if [[ -t 2 && -z ${NO_COLOR:-} ]]; then
  TTY=1
  C_RED=$'\e[31m' C_GRN=$'\e[32m' C_YEL=$'\e[33m' C_DIM=$'\e[2m' C_BLD=$'\e[1m' C_RST=$'\e[0m'
else
  TTY=0 C_RED="" C_GRN="" C_YEL="" C_DIM="" C_BLD="" C_RST=""
fi

# In a terminal: icon and color. In logs/journald: time and prefix.
_msg() {
  local sym="$1" col="$2"
  shift 2
  if (( TTY )); then
    printf '%s%s%s %s\n' "$col" "$sym" "$C_RST" "$*" >&2
  else
    printf '%(%T)T [incyTun2proxy] %s\n' -1 "$*" >&2
  fi
}
log()  { _msg "·" "$C_DIM" "$@"; }
ok()   { _msg "✓" "$C_GRN" "$@"; }
warn() { _msg "!" "$C_YEL" "$@"; }
err()  { _msg "✗" "$C_RED" "$@"; }
die()  { err "$@"; exit 1; }

# Table row for status: "name  value"
row() {
  local pad=$((15 - ${#1}))
  (( pad < 1 )) && pad=1
  printf '  %s%s%*s%s %s\n' "$C_DIM" "$1" "$pad" "" "$C_RST" "$2" >&2
}

mask_url() {
  if [[ $1 =~ ^([a-z0-9]+://)[^/]*@([^@]*)$ ]]; then
    printf '%s***@%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
  else
    printf '%s' "$1"
  fi
}

lock() {
  exec 9>"$LOCK_FILE"
  if ! flock -w 90 9; then
    die "incyTun2proxy is busy with another operation, try again"
  fi
}

# Atomically add a line to a state file without duplicates (tmp + mv).
state_add_line() {
  local file="$1" line="$2" tmp
  [[ -n $line ]] || return 0
  if [[ -f $file ]] && grep -qxF -- "$line" "$file" 2>/dev/null; then
    return 0
  fi
  mkdir -p "$(dirname "$file")" || return 1
  tmp="$file.tmp.$$"
  if ! {
    [[ -f $file ]] && cat "$file"
    printf '%s\n' "$line"
  } > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
}

# Atomically write a secrets file (mode 0600).
write_secret_file() {
  local file="$1" value="$2" tmp
  tmp="$file.tmp.$$"
  mkdir -p "$(dirname "$file")" || return 1
  if ! ( umask 077; printf '%s\n' "$value" > "$tmp" ); then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
}

# Process start time (field 22 of /proc/PID/stat); identifies PID reuse.
proc_starttime() {
  local pid="${1:-}" stat rest
  local -a fields=()
  [[ -n $pid && -r /proc/$pid/stat ]] || return 1
  IFS= read -r stat < "/proc/$pid/stat" || return 1
  # The comm field can contain spaces or parentheses; strip through the last ")".
  rest="${stat##*) }"
  IFS=' ' read -ra fields <<<"$rest"
  [[ -n ${fields[19]:-} ]] || return 1
  printf '%s' "${fields[19]}"
}

# Is PID (optionally at the recorded start time) still the same live process?
pid_running() {
  local pid="${1:-}" start="${2:-}" cur cmd=""
  [[ -n $pid ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  if [[ -n $start ]]; then
    cur="$(proc_starttime "$pid")" || return 1
    [[ $cur == "$start" ]]
    return
  fi
  # Legacy PID file without a start time: at least require a live cmdline.
  IFS= read -r -d '' cmd < "/proc/$pid/cmdline" 2>/dev/null || true
  [[ -n $cmd ]]
}

# Atomically record PID and its start time so PID reuse is detected.
write_pid_file() {
  local file="$1" pid="$2" tmp="$1.tmp.$$" start=""
  [[ -n $pid ]] || return 1
  start="$(proc_starttime "$pid" 2>/dev/null || true)"
  mkdir -p "$(dirname "$file")" || return 1
  if ! {
    printf '%s\n' "$pid"
    if [[ -n $start ]]; then printf '%s\n' "$start"; fi
  } > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$file" || { rm -f "$tmp"; return 1; }
}
