#!/usr/bin/env bash
# Lightweight regression tests without root or real network changes.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

export INCYTUN2PROXY_TEST=1
export INCYTUN2PROXY_STATE_DIR="$TMP/state"
export INCYTUN2PROXY_CONF="$TMP/incyTun2proxy.conf"
export INCYTUN2PROXY_LOG="$TMP/incyTun2proxy.log"
export INCYTUN2PROXY_INSTALL_BIN="$TMP/install/bin/incyTun2proxy"
export INCYTUN2PROXY_COMPAT_AUTO="$TMP/install/bin/incyTun2proxy-auto"
export INCYTUN2PROXY_UNIT_DIR="$TMP/unit"
export INCYTUN2PROXY_SHARE="$TMP/share"
export INCYTUN2PROXY_INSTALL_LIB_DIR="$TMP/install/lib/incyTun2proxy"
export INCYTUN2PROXY_OLD_BIN="$TMP/old/bin/proxy-mode"
export INCYTUN2PROXY_OLD_AUTO_BIN="$TMP/old/bin/proxy-mode-auto"
export INCYTUN2PROXY_OLD_UNIT_FILE="$TMP/unit/proxy-mode-auto.service"
export INCYTUN2PROXY_OLD_CONF="$TMP/old/etc/proxy-mode.conf"
export INCYTUN2PROXY_OLD_STATE_DIR="$TMP/old/run/proxy-mode"
export INCYTUN2PROXY_OLD_LOG="$TMP/old/log/proxy-mode.log"
export INCYTUN2PROXY_OLD_LIB_DIR="$TMP/old/lib/proxy-mode"
export IP_LOG="$TMP/ip.log"
mkdir -p "$INCYTUN2PROXY_STATE_DIR" "$TMP/bin"
: > "$IP_LOG"

# ip stub: records calls and responds predictably.
cat > "$TMP/bin/ip" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$IP_LOG"
case "$*" in
  "-4 route show default") printf '%s\n' "${FAKE_DEFAULT:-default via 192.168.1.1 dev eth0}" ;;
  "-4 route show") printf '%s\n' "${FAKE_ROUTES:-}" ;;
  "route replace"*) : ;;
  "link del"*) : ;;
  "route del"*) : ;;
  "link show"*) exit 0 ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$TMP/bin/ip"

# ss stub: listening port, connections from FAKE_SS_CONNS and -K log.
cat > "$TMP/bin/ss" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *" -K "*) printf '%s\n' "$*" >> "${SS_KILL_LOG:-/dev/null}"; exit 0 ;;
esac
case " $* " in
  *" -tlnpH "*)
    if [[ -n ${FAKE_SS_LISTEN_PROC:-} ]]; then
      printf '%s\n' "$FAKE_SS_LISTEN_PROC"
    else
      printf '%s\n' 'LISTEN 0 128 127.0.0.1:10808 0.0.0.0:* users:(("incy",pid=111,fd=4))'
    fi
    exit 0 ;;
  *" -tlnH "*)
    printf '%s\n' "${FAKE_SS_LISTEN:-LISTEN 0 128 127.0.0.1:10808 0.0.0.0:*}"
    exit 0 ;;
  *" -tnpH "*)
    if [[ -n ${FAKE_SS_CONNS:-} ]]; then printf '%s\n' "$FAKE_SS_CONNS"; fi
    exit 0 ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$TMP/bin/ss"

# curl stub: trace returns different IPs directly and via proxy.
cat > "$TMP/bin/curl" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *"https://1.1.1.1/cdn-cgi/trace"*)
    case " $* " in
      *" -x "*) printf 'ip=%s\n' "${FAKE_TRACE_PROXY:-203.0.113.10}" ;;
      *)        printf 'ip=%s\n' "${FAKE_TRACE_DIRECT:-198.51.100.20}" ;;
    esac
    exit 0 ;;
esac
exit "${FAKE_CURL_RC:-0}"
STUB
chmod +x "$TMP/bin/curl"

# systemctl stub: no systemd in the test environment.
cat > "$TMP/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *" is-active "*) exit "${FAKE_SYSTEMCTL_ACTIVE:-3}" ;;
  *" is-enabled "*) exit "${FAKE_SYSTEMCTL_ENABLED:-1}" ;;
  *" list-units "*)
    if [[ -n ${FAKE_ZAPRET_UNITS:-} ]]; then printf '%s\n' "$FAKE_ZAPRET_UNITS"; fi
    exit 0 ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$TMP/bin/systemctl"

export PATH="$TMP/bin:$PATH"
export FAKE_SS_CONNS="" FAKE_SS_LISTEN="" FAKE_SS_LISTEN_PROC=""
export FAKE_CURL_RC=0 FAKE_ZAPRET_UNITS="" FAKE_SYSTEMCTL_ACTIVE="" FAKE_SYSTEMCTL_ENABLED=""

# shellcheck source=/dev/null
source "$ROOT/incyTun2proxy"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_eq() { [[ "$1" == "$2" ]] || fail "expected [$2], got [$1]"; }
pass() { printf 'ok - %s\n' "$1"; }

# --- parse_url / mask_url -------------------------------------------------
parse_url 10808
assert_eq "$PROXY_URL" "socks5://127.0.0.1:10808"
assert_eq "$LOCAL" "1"
assert_eq "$CURL_PROXY" "socks5h://127.0.0.1:10808"
parse_url "socks5://user:pass@1.2.3.4:1080"
assert_eq "$HOST" "1.2.3.4"
assert_eq "$LOCAL" "0"
assert_eq "$(mask_url "$PROXY_URL")" "socks5://***@1.2.3.4:1080"
if parse_url "not a proxy" 2>/dev/null; then fail "parse_url accepted invalid URL"; fi
pass "parse_url and mask_url"

# --- config read/write ----------------------------------------------------
conf_put PROXY_URL "socks5://127.0.0.1:10808"
assert_eq "$(conf_get PROXY_URL)" "socks5://127.0.0.1:10808"
assert_eq "$(conf_url)" "socks5://127.0.0.1:10808"
conf_put T2P_VERSION "1.2.3"
assert_eq "$(conf_get PROXY_URL)" "socks5://127.0.0.1:10808"
assert_eq "$(conf_get T2P_VERSION)" "1.2.3"
pass "conf_get/conf_put keep other keys"

# --- bypass addresses persist across reload -------------------------------
: > "$IP_LOG"
GW="192.168.1.1"
DEV="eth0"
KNOWN=()
rm -f "$KNOWN_FILE" "$ROUTES_FILE"
add_bypass "10.20.30.40/32"
add_bypass "10.20.30.40/32"
assert_eq "$(wc -l < "$KNOWN_FILE")" "1"
assert_eq "$(wc -l < "$ROUTES_FILE")" "1"
load_known
[[ -n ${KNOWN[10.20.30.40/32]+x} ]] || fail "known address not loaded"
grep -q "route replace 10.20.30.40/32 via 192.168.1.1 dev eth0" "$IP_LOG" \
  || fail "apply_route command not issued"
pass "add_bypass persists and deduplicates addresses"

# --- refresh_routes restores missing routes on gateway change -------------
: > "$IP_LOG"
GW="10.0.0.1"
DEV="eth0"
refresh_routes
grep -q "route replace 10.20.30.40/32 via 192.168.1.1 dev eth0" "$IP_LOG" \
  || fail "refresh_routes did not restore route after gateway change"
pass "refresh_routes restores bypass routes"

# --- route lookup helpers -------------------------------------------------
detect_gw
assert_eq "$GW" "192.168.1.1"
assert_eq "$DEV" "eth0"
pass "detect_gw detects physical default route"

# --- t2p argument probing -------------------------------------------------
cat > "$TMP/fake-tun2proxy" <<'STUB'
#!/usr/bin/env bash
if [[ ${1:-} == --version ]]; then echo "tun2proxy 9.9.9"; exit 0; fi
cat <<'HELP'
  --proxy <URL>
  --max-sessions <number>
  --exit-on-fatal-error
  --tun <name>
  --verbosity <level>
  --dns <strategy>
  --mtu <bytes>
HELP
STUB
chmod +x "$TMP/fake-tun2proxy"
assert_eq "$(t2p_version "$TMP/fake-tun2proxy")" "9.9.9"
args="$(t2p_extra_args "$TMP/fake-tun2proxy" | tr '\n' ' ')"
[[ $args == *"--max-sessions 65536"* ]] || fail "missing --max-sessions: $args"
[[ $args == *"--exit-on-fatal-error"* ]] || fail "missing --exit-on-fatal-error: $args"
[[ $args == *"--tun tun0"* ]] || fail "missing --tun: $args"
[[ $args == *"--verbosity warn"* ]] || fail "missing default verbosity: $args"
conf_put VERBOSITY "error"
conf_put DNS_MODE "virtual"
conf_put MTU "1400"
conf_put T2P_EXTRA_ARGS "--tcp-mss 1360"
args="$(t2p_extra_args "$TMP/fake-tun2proxy" | tr '\n' ' ')"
[[ $args == *"--verbosity error"* ]] || fail "missing configured verbosity: $args"
[[ $args == *"--dns virtual"* ]] || fail "missing configured DNS: $args"
[[ $args == *"--mtu 1400"* ]] || fail "missing configured MTU: $args"
[[ $args == *"--tcp-mss 1360"* ]] || fail "missing extra args: $args"
conf_put VERBOSITY ""
conf_put DNS_MODE ""
conf_put MTU ""
conf_put T2P_EXTRA_ARGS ""
pass "t2p_version and t2p_extra_args"

# --- usage exposes repair command ----------------------------------------
usage 2>&1 | grep -q 'incyTun2proxy repair' || fail "usage has no repair command"
pass "usage lists repair command"

# --- cleanup keeps known addresses but clears active routes ---------------
printf '10.20.30.40/32\n' > "$ROUTES_FILE"
cleanup_net >/dev/null 2>&1 || true
[[ ! -e $ROUTES_FILE ]] || fail "ROUTES_FILE was not removed by cleanup_net"
[[ -s $KNOWN_FILE ]] || fail "KNOWN_FILE was removed by cleanup_net"
pass "cleanup_net clears active state and preserves known addresses"

# --- atomic state helpers -------------------------------------------------
state_add_line "$TMP/state-test" "alpha"
state_add_line "$TMP/state-test" "alpha"
state_add_line "$TMP/state-test" "beta"
assert_eq "$(wc -l < "$TMP/state-test")" "2"
[[ -z "$(find "$TMP" -maxdepth 1 -name 'state-test.tmp.*')" ]] || fail "temp files left behind"
write_secret_file "$TMP/secret" "s3cret"
assert_eq "$(stat -c %a "$TMP/secret")" "600"
assert_eq "$(<"$TMP/secret")" "s3cret"
pass "state_add_line and write_secret_file are atomic and deduplicated"

# --- log rotation keeps existing fds valid -------------------------------
LOG_FILE="$TMP/rotate.log"
rm -f "$LOG_FILE" "$LOG_FILE.1"
exec 8>>"$LOG_FILE"
printf 'before\n' >&8
truncate -s 6000000 "$LOG_FILE"
rotate_log
printf 'after\n' >&8
exec 8>&-
[[ -s "$LOG_FILE.1" ]] || fail "rotate_log did not create .1"
grep -aq 'before' "$LOG_FILE.1" || fail "rotated log lost old contents"
grep -aq 'after' "$LOG_FILE" || fail "old fd did not continue writing to the active log"
pass "rotate_log preserves open file descriptors"

# --- process-scoped loop killing -----------------------------------------
export SS_KILL_LOG="$TMP/ss-kill.log"
: > "$SS_KILL_LOG"
PROXY_NAME="incy"
TUN_IP="10.0.0.33"
FAKE_SS_CONNS='ESTAB 0 0 10.0.0.33:41234 185.73.195.116:443 users:(("incy",pid=111,fd=5))
ESTAB 0 0 10.0.0.33:55555 1.1.1.1:443 users:(("firefox",pid=222,fd=6))'
kill_proxy_loops 185.73.195.116
grep -q 'src 10.0.0.33 dst 185.73.195.116 sport = :41234 dport = :443' "$SS_KILL_LOG" \
  || fail "kill_proxy_loops did not kill the proxy loop socket"
if grep -Eq '55555|1\.1\.1\.1' "$SS_KILL_LOG"; then
  fail "kill_proxy_loops touched unrelated sockets"
fi
pass "kill_proxy_loops only kills proxy process sockets"

# --- learn_bypass adds new peers and kills their looped sockets ----------
rm -f "$KNOWN_FILE" "$ROUTES_FILE"
: > "$SS_KILL_LOG"
KNOWN=()
PROXY_NAME=""
GW="192.168.1.1"
DEV="eth0"
FAKE_SS_CONNS='ESTAB 0 0 10.0.0.33:40001 203.0.113.5:443 users:(("incy",pid=111,fd=5))
ESTAB 0 0 10.0.0.33:40002 203.0.113.6:443 users:(("incy",pid=111,fd=6))'
learn_bypass 2>/dev/null
grep -qxF '203.0.113.5/32' "$KNOWN_FILE" || fail "learn_bypass did not persist new peer"
grep -qxF '203.0.113.6/32' "$ROUTES_FILE" || fail "learn_bypass did not add route"
grep -q 'dst 203.0.113.5' "$SS_KILL_LOG" || fail "learn_bypass did not kill looped peer socket"
pass "learn_bypass learns peers and kills only proxy loops"

# --- watchdog supervision helpers ----------------------------------------
WATCH_STOP_FILE="$STATE_DIR/watchers.stop"
rm -f "$WATCH_STOP_FILE"
echo "$$" > "$GUARD_PID_FILE"
: > "$HEALTH_PID_FILE"
refresh_wd_file
assert_eq "$(wc -l < "$WD_FILE")" "1"
assert_eq "$(watcher_pid "$GUARD_PID_FILE")" "$$"
assert_eq "$(watcher_pid "$HEALTH_PID_FILE")" ""
: > "$WATCH_STOP_FILE"
rm -f "$GUARD_PID_FILE"
ensure_guard_watcher 2>/dev/null
[[ ! -e $GUARD_PID_FILE ]] || fail "ensure_guard_watcher spawned while stopping"
# Watcher stubs: verify that a crashed watcher is restarted.
guard_loop() { sleep 0.05; }
health_loop() { sleep 0.05; }
rm -f "$WATCH_STOP_FILE" "$GUARD_PID_FILE"
ensure_guard_watcher 2>/dev/null
old_pid="$(<"$GUARD_PID_FILE")"
[[ -n $old_pid ]] || fail "ensure_guard_watcher did not start watcher"
sleep 0.2
ensure_guard_watcher 2>/dev/null
new_pid="$(<"$GUARD_PID_FILE")"
[[ -n $new_pid && $new_pid != "$old_pid" ]] || fail "dead watcher was not restarted"
kill "$new_pid" 2>/dev/null || true
: > "$WATCH_STOP_FILE"
rm -f "$GUARD_PID_FILE" "$HEALTH_PID_FILE" "$WD_FILE"
pass "watchdog liveness and restart helpers"

# --- status --json and log --clear ---------------------------------------
LOG_FILE="$TMP/status.log"
printf '10.20.30.40/32\n' > "$ROUTES_FILE"
printf 'socks5://127.0.0.1:10808\n' > "$ACTIVE_FILE"
sleep 30 &
FAKE_PID=$!
echo "$FAKE_PID" > "$PID_FILE"
echo "$FAKE_PID" > "$GUARD_PID_FILE"
echo "999999" > "$HEALTH_PID_FILE"
echo "$(date +%s)" > "$RESTARTS_FILE"
printf 'Too many sessions that over 4096\n' > "$LOG_FILE"
printf 'old\n' > "$LOG_FILE.1"
FAKE_SS_CONNS="ESTAB 0 0 127.0.0.1:43000 203.0.113.5:443 users:((\"incy\",pid=$FAKE_PID,fd=5))"
FAKE_CURL_RC=0
json_out="$(cmd_status --json 2>"$TMP/status.err")"
if command -v python3 &>/dev/null; then
  printf '%s' "$json_out" | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["running"] is True
assert d["proxy_alive"] is True
assert d["internet"] is True
assert d["sessions"] == 1, d["sessions"]
assert d["session_limit_warnings"] == 1
assert d["bypass_routes"] == ["10.20.30.40/32"]
assert d["external_ip_direct"] == "198.51.100.20"
assert d["external_ip_via_proxy"] == "203.0.113.10"
assert d["watchdogs"]["guard_pid"] == int(sys.argv[1])
' "$FAKE_PID" || fail "status --json is not valid or missing fields"
else
  [[ $json_out == *'"running": true'* ]] || fail "status --json missing running"
  [[ $json_out == *'"bypass_routes": ["10.20.30.40/32"]'* ]] || fail "status --json missing routes"
fi
[[ -s "$TMP/status.err" ]] && fail "status --json wrote to stderr: $(<"$TMP/status.err")"
cmd_log --clear 2>/dev/null
[[ ! -s $LOG_FILE ]] || fail "log --clear did not truncate the log"
[[ ! -e $LOG_FILE.1 ]] || fail "log --clear did not remove rotated log"
kill "$FAKE_PID" 2>/dev/null || true
wait "$FAKE_PID" 2>/dev/null || true
rm -f "$PID_FILE" "$GUARD_PID_FILE" "$HEALTH_PID_FILE" "$WD_FILE" "$ACTIVE_FILE" "$ROUTES_FILE"
FAKE_SS_CONNS=""
pass "status --json and log --clear"

# --- repair clears stale runtime state but keeps known addresses ---------
rm -f "$WATCH_STOP_FILE"
printf '1.2.3.4/32\n' > "$KNOWN_FILE"
printf '10.0.0.33\n' > "$BASELINE_FILE"
printf '12345\n' > "$RESTARTS_FILE"
: > "$WEDGE_FILE"
: > "$MANUAL_FILE"
echo "999999" > "$PID_FILE"
cmd_repair >/dev/null 2>&1
[[ -e $WATCH_STOP_FILE ]] || fail "repair did not stop watchers"
[[ ! -e $WEDGE_FILE && ! -e $MANUAL_FILE && ! -e $RESTARTS_FILE && ! -e $BASELINE_FILE ]] \
  || fail "repair left stale state files"
[[ ! -e $PID_FILE && ! -e $ACTIVE_FILE && ! -e $WD_FILE ]] || fail "repair left stale pids"
[[ -s $KNOWN_FILE ]] || fail "repair dropped known addresses"
pass "repair clears stale runtime state and preserves known addresses"

# --- install migrates old proxy-mode files ---------------------------------
rm -f "$INSTALL_BIN" "$UNIT_FILE" "$CONF_FILE" "$LOG_FILE" "$LOG_FILE.1"
rm -rf "$STATE_DIR" "$INSTALL_LIB_DIR"
mkdir -p "$(dirname "$OLD_BIN")" "$(dirname "$OLD_CONF")" "$(dirname "$OLD_LOG")" \
         "$OLD_STATE_DIR" "$OLD_LIB_DIR" "$UNIT_DIR" "$SHARE_DIR/bash-completion/completions"
printf '#!/bin/sh\n' > "$OLD_BIN"
printf '#!/bin/sh\n' > "$OLD_AUTO_BIN"
printf 'PROXY_URL=socks5://127.0.0.1:10808\n' > "$OLD_CONF"
printf '192.0.2.10/32\n' > "$OLD_STATE_DIR/known.addrs"
printf 'old log line\n' > "$OLD_LOG"
printf '[Unit]\n' > "$OLD_UNIT_FILE"
printf '# old completion\n' > "$SHARE_DIR/bash-completion/completions/proxy-mode"
cmd_install --no-start >/dev/null 2>&1
[[ ! -e $OLD_BIN && ! -e $OLD_AUTO_BIN && ! -e $OLD_UNIT_FILE && ! -e $OLD_CONF ]] \
  || fail "install did not remove old proxy-mode files"
[[ ! -e $OLD_LOG && ! -e $OLD_STATE_DIR && ! -e $OLD_LIB_DIR ]] \
  || fail "install did not remove old log/state/lib"
[[ ! -e "$SHARE_DIR/bash-completion/completions/proxy-mode" ]] \
  || fail "install did not remove old completion"
assert_eq "$(conf_get PROXY_URL)" "socks5://127.0.0.1:10808"
grep -qxF '192.0.2.10/32' "$KNOWN_FILE" || fail "install did not migrate known addresses"
grep -q 'old log line' "$LOG_FILE" || fail "install did not migrate the log"
[[ -f $INSTALL_BIN && -f $UNIT_FILE ]] || fail "install did not create new files"
pass "install migrates old proxy-mode installation"

# --- uninstall --purge removes state as well -----------------------------
mkdir -p "$(dirname "$INSTALL_BIN")" "$(dirname "$UNIT_FILE")" "$SHARE_DIR"
printf '#!/bin/sh\n' > "$INSTALL_BIN"
printf '[Unit]\n' > "$UNIT_FILE"
printf 'old\n' > "$CONF_FILE"
printf 'old\n' > "$LOG_FILE"
mkdir -p "$STATE_DIR"
printf 'state\n' > "$STATE_DIR/known.addrs"
cmd_uninstall --purge >/dev/null 2>&1
[[ ! -e $INSTALL_BIN && ! -e $UNIT_FILE && ! -e $CONF_FILE && ! -e $LOG_FILE ]] \
  || fail "uninstall --purge left files behind"
[[ ! -e $STATE_DIR ]] || fail "uninstall --purge left state dir behind"
pass "uninstall --purge removes state directory"

printf 'all tests passed\n'
