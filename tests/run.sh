#!/usr/bin/env bash
# Lightweight regression tests without root or real network changes.
# shellcheck disable=SC2030,SC2031,SC2329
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
export INCYTUN2PROXY_T2P_DIR="$TMP/t2p-bin"
export INCYTUN2PROXY_T2P_BACKUP="$TMP/install/lib/incyTun2proxy/tun2proxy.bak"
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
  *" -unpH "*)
    if [[ -n ${FAKE_SS_UDP_CONNS:-} ]]; then printf '%s\n' "$FAKE_SS_UDP_CONNS"; fi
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

# warp-cli stub: tracks mode, proxy port and connection state in files.
export CF_STUB_DIR="$TMP/cf"
mkdir -p "$CF_STUB_DIR"
cat > "$TMP/bin/warp-cli" <<'STUB'
#!/usr/bin/env bash
dir="${CF_STUB_DIR:?}"
json=0
args=()
for a in "$@"; do
  case "$a" in
    --accept-tos|--no-ansi) ;;
    -j) json=1 ;;
    *) args+=("$a") ;;
  esac
done
cmd="${args[0]:-}"
mode="$(cat "$dir/mode" 2>/dev/null || echo warp)"
connected=0
[[ -f "$dir/connected" ]] && connected=1
case "$cmd" in
  settings)
    if (( json )); then
      if [[ -f "$dir/port" ]]; then
        printf '{"settings":{"operation_mode":"%s","proxy_port":%s}}\n' "$mode" "$(cat "$dir/port")"
      else
        printf '{"settings":{"operation_mode":"%s"}}\n' "$mode"
      fi
    else
      printf 'Operation mode: %s\n' "$mode"
      if [[ -f "$dir/port" ]]; then printf 'Proxy port: %s\n' "$(cat "$dir/port")"; fi
    fi ;;
  status)
    if (( connected )); then
      if (( json )); then printf '{"status":"Connected"}\n'; else printf 'Status update: Connected\n'; fi
    else
      if (( json )); then printf '{"status":"Disconnected"}\n'; else printf 'Status update: Disconnected\n'; fi
    fi ;;
  mode|set-mode)
    printf '%s\n' "${args[1]:-}" > "$dir/mode" ;;
  proxy|set-proxy-port)
    if [[ ${args[1]:-} == port ]]; then printf '%s\n' "${args[2]:-}" > "$dir/port"; else printf '%s\n' "${args[1]:-}" > "$dir/port"; fi ;;
  connect)
    : > "$dir/connected" ;;
  disconnect)
    rm -f "$dir/connected" ;;
  --version|-V)
    echo "warp-cli 2026.1.0" ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$TMP/bin/warp-cli"

export PATH="$TMP/bin:$PATH"
export INCYTUN2PROXY_WARP_CLI="$TMP/bin/warp-cli"
export FAKE_SS_CONNS="" FAKE_SS_UDP_CONNS="" FAKE_SS_LISTEN="" FAKE_SS_LISTEN_PROC=""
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
parse_url cloudflare
assert_eq "$PROXY_URL" "socks5://127.0.0.1:40000"
assert_eq "$PROXY_SPEC" "cloudflare://40000"
assert_eq "$PROXY_PROVIDER" "cloudflare"
assert_eq "$CLOUDFLARE" "1"
assert_eq "$LOCAL" "1"
assert_eq "$CURL_PROXY" "socks5h://127.0.0.1:40000"
parse_url "warp://127.0.0.1:41000"
assert_eq "$PORT" "41000"
assert_eq "$PROXY_URL" "socks5://127.0.0.1:41000"
if parse_url "cloudflare://70000" 2>/dev/null; then fail "parse_url accepted invalid Cloudflare port"; fi
# A failed parse must not leak the previous provider state.
assert_eq "$CLOUDFLARE" "0"
assert_eq "$PROXY_PROVIDER" ""
assert_eq "$PROXY_SPEC" ""
parse_url 10808
assert_eq "$CLOUDFLARE" "0"
assert_eq "$PROXY_PROVIDER" ""
if parse_url "socks5://127.0.0.1:0" 2>/dev/null; then fail "parse_url accepted port 0"; fi
if parse_url "socks5://127.0.0.1:65536" 2>/dev/null; then fail "parse_url accepted port 65536"; fi
parse_url "socks5://127.0.0.1:65535"
assert_eq "$PORT" "65535"
parse_url "socks5://127.0.0.1:00080"
assert_eq "$PORT" "80"
parse_url 10808
pass "parse_url and mask_url"

# --- config read/write ----------------------------------------------------
conf_put PROXY_URL "socks5://127.0.0.1:10808"
assert_eq "$(conf_get PROXY_URL)" "socks5://127.0.0.1:10808"
assert_eq "$(conf_url)" "socks5://127.0.0.1:10808"
conf_put T2P_VERSION "1.2.3"
assert_eq "$(conf_get PROXY_URL)" "socks5://127.0.0.1:10808"
assert_eq "$(conf_get T2P_VERSION)" "1.2.3"
pass "conf_get/conf_put keep other keys"

printf '  VERBOSITY=debug \t# inline comment\r\n' >> "$CONF_FILE"
assert_eq "$(conf_get VERBOSITY)" "debug"
conf_put VERBOSITY "warn"
assert_eq "$(conf_get VERBOSITY)" "warn"
assert_eq "$(conf_get PROXY_URL)" "socks5://127.0.0.1:10808"
conf_put VERBOSITY ""
assert_eq "$(conf_get VERBOSITY)" ""
pass "conf_get trims whitespace, CR and inline comments"

# --- cmd_set prompt default yes only in interactive mode ----------------
if command -v script >/dev/null 2>&1 && command -v timeout >/dev/null 2>&1; then
  cat > "$TMP/cmd_set_tty.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
source "$ROOT/incyTun2proxy"
t2p_running() { return 0; }
cmd_on() { printf '%s' "\$1" > "$TMP/cmd_set_applied"; }
cmd_set 10810
EOF
  printf '\n' | timeout 10 script -qec "bash '$TMP/cmd_set_tty.sh'" /dev/null >/dev/null
  assert_eq "$(cat "$TMP/cmd_set_applied")" "socks5://127.0.0.1:10810"
  rm -f "$TMP/cmd_set_applied"
fi
(
  t2p_running() { return 0; }
  cmd_on() { : > "$TMP/cmd_set_noninteractive_applied"; }
  cmd_set 10811 </dev/null >/dev/null 2>&1
)
[[ ! -e $TMP/cmd_set_noninteractive_applied ]] || fail "noninteractive cmd_set switched proxy"
conf_put PROXY_URL "socks5://127.0.0.1:10808"
pass "cmd_set prompt defaults to yes interactively and not noninteractively"

# --- Cloudflare One Client proxy mode lifecycle ---------------------------
FAKE_SYSTEMCTL_ACTIVE=0
printf 'warp\n' > "$CF_STUB_DIR/mode"
: > "$CF_STUB_DIR/connected"
rm -f "$CF_STATE_FILE" "$CF_STUB_DIR/port"
parse_url cloudflare
FAKE_SS_LISTEN='LISTEN 0 128 127.0.0.1:40000 0.0.0.0:*'
cf_prepare_proxy >/dev/null 2>&1 || fail "cf_prepare_proxy failed"
assert_eq "$(cat "$CF_STUB_DIR/mode")" "proxy"
assert_eq "$(cat "$CF_STUB_DIR/port")" "40000"
[[ -f $CF_STUB_DIR/connected ]] || fail "cf_prepare_proxy did not connect WARP"
assert_eq "$(cf_state_get mode)" "warp"
assert_eq "$(cf_state_get connected)" "1"
cf_client_up || fail "cf_client_up is false for connected WARP"
cf_release_proxy
assert_eq "$(cat "$CF_STUB_DIR/mode")" "warp"
[[ -f $CF_STUB_DIR/connected ]] || fail "cf_release_proxy did not restore connected state"
[[ ! -e $CF_STATE_FILE ]] || fail "cf_release_proxy left state file"
# Previously disconnected client stays disconnected after release.
printf 'doh\n' > "$CF_STUB_DIR/mode"
rm -f "$CF_STUB_DIR/connected"
parse_url cloudflare
cf_prepare_proxy >/dev/null 2>&1 || fail "cf_prepare_proxy failed from disconnected state"
cf_release_proxy
assert_eq "$(cat "$CF_STUB_DIR/mode")" "doh"
[[ ! -f $CF_STUB_DIR/connected ]] || fail "cf_release_proxy left WARP connected"
# Previous proxy mode with a disconnected client is restored as proxy+disconnected.
printf 'proxy\n' > "$CF_STUB_DIR/mode"
rm -f "$CF_STUB_DIR/connected" "$CF_STATE_FILE"
parse_url cloudflare
cf_prepare_proxy >/dev/null 2>&1 || fail "cf_prepare_proxy failed from proxy mode"
[[ -f $CF_STUB_DIR/connected ]] || fail "cf_prepare_proxy did not connect proxy mode"
cf_release_proxy
assert_eq "$(cat "$CF_STUB_DIR/mode")" "proxy"
[[ ! -f $CF_STUB_DIR/connected ]] || fail "cf_release_proxy did not disconnect restored proxy mode"
# Previous connected state is restored even if WARP dropped while the tunnel ran.
printf 'warp\n' > "$CF_STUB_DIR/mode"
: > "$CF_STUB_DIR/connected"
rm -f "$CF_STATE_FILE"
parse_url cloudflare
cf_prepare_proxy >/dev/null 2>&1 || fail "cf_prepare_proxy failed for reconnect test"
rm -f "$CF_STUB_DIR/connected"
cf_release_proxy
assert_eq "$(cat "$CF_STUB_DIR/mode")" "warp"
[[ -f $CF_STUB_DIR/connected ]] || fail "cf_release_proxy did not reconnect WARP"
# A previous custom proxy port is restored after a tunnel on another port.
printf 'warp\n' > "$CF_STUB_DIR/mode"
: > "$CF_STUB_DIR/connected"
printf '40000\n' > "$CF_STUB_DIR/port"
rm -f "$CF_STATE_FILE"
parse_url "cloudflare://40001"
cf_prepare_proxy >/dev/null 2>&1 || fail "cf_prepare_proxy failed for custom port"
assert_eq "$(cat "$CF_STUB_DIR/port")" "40001"
cf_release_proxy
assert_eq "$(cat "$CF_STUB_DIR/port")" "40000"
assert_eq "$(cat "$CF_STUB_DIR/mode")" "warp"
# Already connected proxy-mode client reconnects when the tunnel needs another port.
printf 'proxy\n' > "$CF_STUB_DIR/mode"
: > "$CF_STUB_DIR/connected"
rm -f "$CF_STATE_FILE"
parse_url "cloudflare://40001"
cf_prepare_proxy >/dev/null 2>&1 || fail "cf_prepare_proxy failed for connected proxy port change"
assert_eq "$(cat "$CF_STUB_DIR/port")" "40001"
[[ -f $CF_STUB_DIR/connected ]] || fail "cf_prepare_proxy did not keep WARP connected"
cf_release_proxy
assert_eq "$(cat "$CF_STUB_DIR/port")" "40000"
assert_eq "$(cat "$CF_STUB_DIR/mode")" "proxy"
[[ -f $CF_STUB_DIR/connected ]] || fail "cf_release_proxy disconnected previously connected proxy mode"
rm -f "$CF_STUB_DIR/port"
parse_url 10808
pass "Cloudflare One Client proxy mode prepare and restore"

# --- Cloudflare mode parsing and custom port preference ------------------
(
  _cf() { case " $* " in *" -j "*) printf '{\n  "settings": {\n    "mode": "Proxy"\n  }\n}\n' ;; *) return 1 ;; esac; }
  assert_eq "$(cf_operation_mode)" "proxy"
)
(
  _cf() { case " $* " in *" -j "*) return 1 ;; *) printf 'Mode: Warp\n' ;; esac; }
  assert_eq "$(cf_operation_mode)" "warp"
)
rm -f "$ACTIVE_FILE"
conf_put PROXY_URL "cloudflare://40001"
assert_eq "$(cf_preferred_spec)" "cloudflare://40001"
printf 'socks5://127.0.0.1:10808\n' > "$ACTIVE_FILE"
assert_eq "$(cf_preferred_spec)" "cloudflare://40001"
printf 'cloudflare://40002\n' > "$ACTIVE_FILE"
assert_eq "$(cf_preferred_spec)" "cloudflare://40001"
(
  lock() { :; }
  cmd_on() { printf '%s' "$1" > "$TMP/cf-on-spec"; }
  cmd_cloudflare on
)
assert_eq "$(cat "$TMP/cf-on-spec")" "cloudflare://40001"
rm -f "$ACTIVE_FILE"
conf_put PROXY_URL "socks5://127.0.0.1:10808"
pass "Cloudflare mode parsing and custom port preference"

# --- Cloudflare UDP endpoints are learned as bypass routes ----------------
FAKE_SS_LISTEN_PROC='LISTEN 0 128 127.0.0.1:40000 0.0.0.0:* users:(("warp-svc",pid=111,fd=4))'
FAKE_SS_UDP_CONNS='ESTAB 0 0 192.168.1.157:51820 162.159.192.1:2408 users:(("warp-svc",pid=111,fd=5))
ESTAB 0 0 192.168.1.157:51821 192.168.1.10:53 users:(("warp-svc",pid=111,fd=6))
ESTAB 0 0 192.168.1.157:51822 100.100.1.1:53 users:(("warp-svc",pid=111,fd=7))'
CLOUDFLARE=1
udp_peers="$(proxy_udp_peers)"
[[ $udp_peers == *"162.159.192.1 192.168.1.157"* ]] || fail "proxy_udp_peers missed WARP endpoint: $udp_peers"
if [[ $udp_peers == *"192.168.1.10"* ]]; then fail "proxy_udp_peers included a private address"; fi
if [[ $udp_peers == *"100.100.1.1"* ]]; then fail "proxy_udp_peers included a CGNAT address"; fi
rm -f "$KNOWN_FILE" "$ROUTES_FILE"
KNOWN=()
PROXY_NAME=""
GW="192.168.1.1"
DEV="eth0"
FAKE_SS_CONNS=""
learn_bypass 2>/dev/null
grep -qxF '162.159.192.1/32' "$KNOWN_FILE" || fail "learn_bypass did not persist WARP UDP endpoint"
grep -qxF '162.159.192.1/32' "$ROUTES_FILE" || fail "learn_bypass did not add WARP UDP route"
# UDP sockets bound to the tun address are leaks too.
PROXY_NAME="warp-svc"
FAKE_SS_UDP_CONNS='ESTAB 0 0 10.0.0.33:51820 162.159.192.1:2408 users:(("warp-svc",pid=111,fd=5))'
leaks="$(leak_sockets)"
[[ $leaks == *"10.0.0.33:51820 162.159.192.1:2408"* ]] || fail "leak_sockets missed WARP UDP leak: $leaks"
CLOUDFLARE=0
PROXY_NAME=""
FAKE_SS_UDP_CONNS=""
FAKE_SS_LISTEN_PROC=""
pass "Cloudflare UDP endpoints are bypassed"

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

# --- update checksum extraction and options -------------------------------
json_compact='{"assets":[{"name":"tun2proxy-x86_64-unknown-linux-musl.zip","digest":"sha256:ABCDEF0123"}]}'
assert_eq "$(parse_github_asset_digest "$json_compact" "tun2proxy-x86_64-unknown-linux-musl.zip")" "abcdef0123"
json_pretty='{
  "assets": [
    {"name": "other.zip", "digest": "sha256:1111"},
    {"name": "tun2proxy-x86_64-unknown-linux-musl.zip", "size": 1, "digest": "sha256:2222AAAA"}
  ]
}'
assert_eq "$(parse_github_asset_digest "$json_pretty" "tun2proxy-x86_64-unknown-linux-musl.zip")" "2222aaaa"
# A missing digest must not borrow the next asset's digest.
json_null='{"assets":[{"name":"target.zip","digest":null},{"name":"next.zip","digest":"sha256:ABCD"}]}'
assert_eq "$(parse_github_asset_digest "$json_null" "target.zip")" ""
# HTML rows only match the exact asset name, not a longer prefixed name.
html_rows=$'<a href="/x/target.zip.sha256"><span>target.zip.sha256</span></a>\n<span>sha256:aaaa</span>\n<a href="/x/target.zip"><span>target.zip</span></a>\n<span>sha256:bbbb</span>'
assert_eq "$(parse_html_asset_digest "$html_rows" "target.zip")" "bbbb"
html_no_digest=$'<a href="/x/target.zip"><span>target.zip</span></a>\n<a href="/x/next.zip"><span>next.zip</span></a>\n<span>sha256:cccc</span>'
assert_eq "$(parse_html_asset_digest "$html_no_digest" "target.zip")" ""
update_help="$(cmd_update --help 2>&1)"
[[ $update_help == *--allow-unverified* ]] || fail "update help lacks --allow-unverified"
pass "update checksum parsing and flags"

# --- usage exposes repair command ----------------------------------------
usage_out="$(usage 2>&1)"
[[ $usage_out == *'incyTun2proxy repair'* ]] || fail "usage has no repair command"
[[ $usage_out == *cloudflare* ]] || fail "usage has no Cloudflare One Client command"
pass "usage lists repair and cloudflare commands"

# --- cleanup keeps known addresses but clears active routes ---------------
printf '10.20.30.40/32\n' > "$ROUTES_FILE"
cleanup_net >/dev/null 2>&1 || true
[[ ! -e $ROUTES_FILE ]] || fail "ROUTES_FILE was not removed by cleanup_net"
[[ -s $KNOWN_FILE ]] || fail "KNOWN_FILE was removed by cleanup_net"
pass "cleanup_net clears active state and preserves known addresses"

# --- cleanup_resolv_conf finds bind mounts and symlink targets ------------
(
  INCYTUN2PROXY_MOUNTINFO="$TMP/mountinfo"
  ULOG="$TMP/umount.log"; : > "$ULOG"
  readlink() { printf '/run/systemd/resolve/stub-resolv.conf'; }
  umount() { printf '%s\n' "$*" >> "$ULOG"; return 0; }
  ip() { return 0; }
  ROUTES_FILE="$TMP/no-routes"
  printf '36 25 0:33 / /etc/resolv.conf rw - tmpfs tmpfs rw\n' > "$INCYTUN2PROXY_MOUNTINFO"
  cleanup_net
  grep -qxF '/etc/resolv.conf' "$ULOG" || fail "cleanup_net missed bind-mounted resolv.conf"
  : > "$ULOG"
  printf '36 25 0:33 / /run/systemd/resolve/stub-resolv.conf rw - tmpfs tmpfs rw\n' > "$INCYTUN2PROXY_MOUNTINFO"
  cleanup_net
  grep -qxF '/run/systemd/resolve/stub-resolv.conf' "$ULOG" || fail "cleanup_net missed resolv.conf symlink target"
  : > "$ULOG"
  printf '36 25 0:33 / / rw - ext4 /dev/sda1 rw\n' > "$INCYTUN2PROXY_MOUNTINFO"
  cleanup_net
  [[ ! -s $ULOG ]] || fail "cleanup_net unmounted an unrelated mount"
)
pass "cleanup_net unmounts tunnel resolv.conf safely"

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

# --- PID files include start time to reject recycled PIDs -----------------
sleep 30 &
pid_test_proc=$!
write_pid_file "$TMP/pidfile" "$pid_test_proc"
assert_eq "$(wc -l < "$TMP/pidfile")" "2"
assert_eq "$(proc_starttime "$pid_test_proc")" "$(sed -n '2p' "$TMP/pidfile")"
pid_running "$pid_test_proc" "$(sed -n '2p' "$TMP/pidfile")" || fail "pid_running rejected matching start time"
if pid_running "$pid_test_proc" "1"; then fail "pid_running accepted a mismatched start time"; fi
printf '%s\n1\n' "$pid_test_proc" > "$TMP/pidfile-stale"
assert_eq "$(pid_running "$pid_test_proc" 1 && echo yes || echo no)" "no"
printf '%s\n' "$$" > "$TMP/pidfile-legacy"
pid_running "$$" "" || fail "legacy one-line PID file stopped working"
write_pid_file "$PID_FILE" "$pid_test_proc"
printf '%s\n1\n' "$pid_test_proc" > "$PID_FILE"
if t2p_running; then fail "t2p_running accepted a recycled PID"; fi
rm -f "$PID_FILE" "$TMP/pidfile" "$TMP/pidfile-stale" "$TMP/pidfile-legacy"
kill "$pid_test_proc" 2>/dev/null || true
wait "$pid_test_proc" 2>/dev/null || true
pass "PID start time validation rejects recycled PIDs"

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
# A recycled watcher PID (mismatched start time) is treated as dead.
sleep 30 &
stale_pid_proc=$!
write_pid_file "$GUARD_PID_FILE" "$stale_pid_proc"
assert_eq "$(watcher_pid "$GUARD_PID_FILE")" "$stale_pid_proc"
printf '%s\n1\n' "$stale_pid_proc" > "$GUARD_PID_FILE"
assert_eq "$(watcher_pid "$GUARD_PID_FILE")" ""
kill "$stale_pid_proc" 2>/dev/null || true
wait "$stale_pid_proc" 2>/dev/null || true
rm -f "$GUARD_PID_FILE"
# stop_watchers only kills live watchers matching their recorded start time.
sleep 30 &
watcher_live=$!
write_pid_file "$GUARD_PID_FILE" "$watcher_live"
stop_watchers
sleep 0.1
if kill -0 "$watcher_live" 2>/dev/null; then
  kill "$watcher_live" 2>/dev/null || true
  fail "stop_watchers did not kill the live watcher"
fi
wait "$watcher_live" 2>/dev/null || true
rm -f "$WATCH_STOP_FILE" "$GUARD_PID_FILE" "$HEALTH_PID_FILE" "$WD_FILE"
pass "watchdog liveness and restart helpers"

# --- watchdog actions re-check stop markers after locking ----------------
(
  calls=0
  cmd_restart() { calls=$((calls + 1)); }
  cmd_off() { calls=$((calls + 1)); }
  : > "$WATCH_STOP_FILE"
  INCYTUN2PROXY_WATCHDOG=1 main restart
  INCYTUN2PROXY_WATCHDOG=1 main _off
  [[ $calls == 0 ]] || fail "watchdog action ignored stop marker"
  rm -f "$WATCH_STOP_FILE"
  INCYTUN2PROXY_WATCHDOG=1 main restart
  [[ $calls == 1 ]] || fail "watchdog restart did not run without marker"
  INCYTUN2PROXY_WATCHDOG=1 main _off
  [[ $calls == 2 ]] || fail "watchdog _off did not run without marker"
)
pass "watchdog actions honor stop markers after locking"

# --- recover() defers to a stop/manual-off marker -------------------------
rm -f "$RESTARTS_FILE" "$WEDGE_FILE"
: > "$WATCH_STOP_FILE"
recover 2>/dev/null
[[ ! -e $RESTARTS_FILE ]] || fail "recover restarted despite the watcher stop marker"
rm -f "$WATCH_STOP_FILE" "$MANUAL_FILE"
: > "$MANUAL_FILE"
recover 2>/dev/null
[[ ! -e $RESTARTS_FILE ]] || fail "recover restarted despite manual-off"
rm -f "$MANUAL_FILE"
pass "recover honors stop and manual-off markers"

# --- health watcher does not wedge after a proxy outage -------------------
(
  WEDGE_FILE="$TMP/health-wedge"; rm -f "$WEDGE_FILE"
  PCOUNT="$TMP/health-p"; TCOUNT="$TMP/health-t"; SCOUNT="$TMP/health-s"
  : > "$PCOUNT"; : > "$TCOUNT"; : > "$SCOUNT"
  HEALTH_INTERVAL=0 PROXY_FAIL_LIMIT=9 TUNNEL_FAIL_LIMIT=3
  sleep() {
    local n=$(( $(<"$SCOUNT") + 1 ))
    printf '%s\n' "$n" > "$SCOUNT"
    if (( n > 4 )); then kill -TERM "$BASHPID"; fi
    return 0
  }
  ensure_guard_watcher() { return 0; }
  proxy_alive() {
    local n=$(( $(<"$PCOUNT") + 1 ))
    printf '%s\n' "$n" > "$PCOUNT"
    (( n > 2 ))   # fail the first two checks, then recover
  }
  tunnel_ok() {
    local n=$(( $(<"$TCOUNT") + 1 ))
    printf '%s\n' "$n" > "$TCOUNT"
    return 1      # tunnel check fails on every attempt
  }
  health_loop & hp=$!
  wait "$hp" 2>/dev/null || true
  [[ ! -e $WEDGE_FILE ]] || fail "health_loop wedged the tunnel after tunnel failures during a proxy outage"
)
pass "health watcher ignores tunnel failures during a proxy outage"

# --- zapret units survive repeated stops and failed starts ----------------
rm -f "$ZAPRET_FILE"
printf 'zapret-tcp.service\n' > "$ZAPRET_FILE"
FAKE_ZAPRET_UNITS=""
stop_zapret 2>/dev/null
grep -qxF 'zapret-tcp.service' "$ZAPRET_FILE" || fail "stop_zapret dropped previously saved units"
systemctl() { return 1; }
start_zapret 2>/dev/null || true
grep -qxF 'zapret-tcp.service' "$ZAPRET_FILE" || fail "failed zapret start lost the unit"
unset -f systemctl
systemctl() { return 0; }
start_zapret 2>/dev/null
[[ ! -e $ZAPRET_FILE ]] || fail "successful zapret start left unit file behind"
unset -f systemctl
pass "zapret unit state is preserved until restart succeeds"

# --- cmd_on aborts when a bypass route cannot be installed --------------
rm -f "$PID_FILE" "$ACTIVE_FILE" "$ROUTES_FILE" "$WATCH_STOP_FILE"
if (
  apply_route() { return 1; }
  getent() { printf '%s\n' "1.2.3.4"; }
  find_t2p() { printf '%s\n' "/bin/true"; }
  proxy_alive() { return 0; }
  stop_zapret() { return 0; }
  cmd_on "socks5://1.2.3.4:1080"
) >/dev/null 2>"$TMP/route-fail.err"; then
  fail "cmd_on started the tunnel despite a bypass route failure"
fi
grep -q 'could not configure bypass routes' "$TMP/route-fail.err" \
  || fail "cmd_on did not report the bypass route failure"
[[ ! -e $PID_FILE && ! -e $ACTIVE_FILE ]] || fail "cmd_on left tunnel state after route failure"
rm -f "$WATCH_STOP_FILE" "$ROUTES_FILE"
pass "cmd_on aborts on bypass route failure"

# --- status --json and log --clear ---------------------------------------
LOG_FILE="$TMP/status.log"
printf '10.20.30.40/32\n' > "$ROUTES_FILE"
printf 'socks5://127.0.0.1:10808\n' > "$ACTIVE_FILE"
sleep 30 &
FAKE_PID=$!
write_pid_file "$PID_FILE" "$FAKE_PID"
write_pid_file "$GUARD_PID_FILE" "$FAKE_PID"
printf '999999\n' > "$HEALTH_PID_FILE"
date +%s > "$RESTARTS_FILE"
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
assert d["proxy_provider"] is None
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

# --- install keeps the Cloudflare proxy spec ------------------------------
cat > "$TMP/bin/tun2proxy-bin" <<'STUB'
#!/usr/bin/env bash
if [[ ${1:-} == --version ]]; then echo "tun2proxy 9.9.9"; exit 0; fi
exit 0
STUB
chmod +x "$TMP/bin/tun2proxy-bin"
cmd_install cloudflare >/dev/null 2>&1 || fail "cmd_install cloudflare failed"
assert_eq "$(conf_get PROXY_URL)" "cloudflare://40000"
rm -f "$TMP/bin/tun2proxy-bin"
pass "install saves the Cloudflare proxy spec"

# --- uninstall --purge removes state as well -----------------------------
mkdir -p "$(dirname "$INSTALL_BIN")" "$(dirname "$UNIT_FILE")" "$SHARE_DIR" "$INSTALL_LIB_DIR"
printf '#!/bin/sh\n' > "$INSTALL_BIN"
printf '[Unit]\n' > "$UNIT_FILE"
printf '# module\n' > "$INSTALL_LIB_DIR/cloudflare.sh"
printf 'old\n' > "$CONF_FILE"
printf 'old\n' > "$LOG_FILE"
conf_put T2P_BIN "$T2P_TARGET"
mkdir -p "$(dirname "$T2P_TARGET")" "$(dirname "$T2P_BACKUP")"
printf '#!/bin/sh\n' > "$T2P_TARGET"
printf 'backup\n' > "$T2P_BACKUP"
printf '1.0.0\n' > "$T2P_BACKUP.version"
mkdir -p "$STATE_DIR"
printf 'state\n' > "$STATE_DIR/known.addrs"
cmd_uninstall --purge >/dev/null 2>&1
[[ ! -e $INSTALL_BIN && ! -e $UNIT_FILE && ! -e $CONF_FILE && ! -e $LOG_FILE ]] \
  || fail "uninstall --purge left files behind"
[[ ! -e $T2P_TARGET && ! -e $T2P_BACKUP && ! -e $T2P_BACKUP.version ]] \
  || fail "uninstall --purge left tun2proxy files behind"
[[ ! -e $INSTALL_LIB_DIR/cloudflare.sh ]] || fail "uninstall left cloudflare module behind"
[[ ! -e $STATE_DIR ]] || fail "uninstall --purge left state dir behind"
pass "uninstall --purge removes state directory"

printf 'all tests passed\n'
