#!/usr/bin/env bash
# User commands for controlling the tunnel.

# ---------- commands ----------

cmd_on() {
  local url="${1:-}" active="" from_default=0 t0="${EPOCHREALTIME:-}" i
  PROXY_NAME=""
  if [[ -z $url ]]; then
    url="$(conf_url)"
    [[ -z "$(conf_get PROXY_URL)" ]] && from_default=1
  fi
  parse_url "$url" || exit 1
  url="$PROXY_SPEC"
  rm -f "$MANUAL_FILE"

  [[ -f $ACTIVE_FILE ]] && active="$(<"$ACTIVE_FILE")"
  if t2p_running; then
    if [[ $url != "$active" ]]; then
      log "switching to $(mask_url "$url")"
      cmd_off
    else
      ok "already enabled ($(mask_url "$url"))"
      return 0
    fi
  fi

  local bin
  bin="$(find_t2p)" || {
    err "tun2proxy not found (neither tun2proxy-bin nor tun2proxy)"
    log "install it: cargo install tun2proxy   (check environment: incyTun2proxy doctor)"
    exit 1
  }

  if (( CLOUDFLARE )); then
    if ! cf_prepare_proxy; then
      cf_release_proxy
      exit 1
    fi
  fi

  if ! proxy_alive; then
    err "proxy $(mask_url "$PROXY_URL") does not respond or pass traffic"
    log "not enabling TUN, otherwise internet will be lost"
    if (( from_default )); then
      log "proxy is not set, used default $DEFAULT_URL"
    fi
    log "is the VPN client running? Another proxy: incyTun2proxy on 10808 | host:port | http://host:port"
    (( CLOUDFLARE )) && cf_release_proxy
    exit 1
  fi

  detect_gw
  if [[ -z $DEV ]]; then
    (( CLOUDFLARE )) && cf_release_proxy
    die "no default route found"
  fi

  # Addresses that must not go through the tunnel. To already known local
  # proxy servers add all its current connections (including stuck ones
  # with the tunnel address), otherwise they loop again after restart.
  load_known
  local initial=() ip
  if (( LOCAL )); then
    mapfile -t initial < <({
      for ip in "${!KNOWN[@]}"; do printf '%s\n' "${ip%/32}"; done
      proxy_all_peers | awk '{print $1}'
    } | awk 'NF' | sort -u)
    if (( CLOUDFLARE && ${#initial[@]} == 0 )); then
      # WARP may still be establishing its upstream socket right after connect.
      for ((i = 0; i < 30; i++)); do
        sleep 0.1
        mapfile -t initial < <(proxy_all_peers | awk '{print $1}' | sort -u)
        (( ${#initial[@]} )) && break
      done
    fi
    if (( ${#initial[@]} == 0 )); then
      (( CLOUDFLARE )) && cf_release_proxy
      if (( CLOUDFLARE )); then
        die "no Cloudflare endpoint addresses found for warp-svc. Is Cloudflare One Client connected?"
      fi
      die "no server addresses found for the process listening on port $PORT. Is the VPN on?"
    fi
  else
    mapfile -t initial < <(getent ahostsv4 "$HOST" | awk '{print $1}' | sort -u)
    if (( ${#initial[@]} == 0 )); then
      die "could not resolve IPv4 address for $HOST"
    fi
  fi

  trap 'warn "interrupted, rolling back"; cmd_off; exit 1' INT TERM

  if [[ $KEEP_ZAPRET != 1 ]]; then
    stop_zapret
  fi

  rotate_log
  local extra=() routes_tmp="$ROUTES_FILE.tmp.$$"
  mapfile -t extra < <(t2p_extra_args "$bin")
  T2P_BIN="$bin"
  T2P_ARGS=("${extra[@]}")
  : > "$routes_tmp"
  local route_failed="" applied=()
  for ip in "${initial[@]}"; do
    local net="$ip"
    [[ $net == */* ]] || net="$net/32"
    if ! apply_route "$net"; then
      route_failed="$net"
      break
    fi
    applied+=("$net")
    T2P_ARGS+=(--bypass "$net")
    if ! grep -qxF -- "$net" "$routes_tmp" 2>/dev/null; then
      printf '%s\n' "$net" >> "$routes_tmp"
    fi
    remember_addr "$net"
  done
  if [[ -z $route_failed ]] && ! mv -f "$routes_tmp" "$ROUTES_FILE"; then
    route_failed="$ROUTES_FILE"
  fi
  if [[ -n $route_failed ]]; then
    local r
    for r in "${applied[@]}"; do ip route del "$r" 2>/dev/null || true; done
    rm -f "$routes_tmp"
    trap - INT TERM
    err "could not configure bypass routes ($route_failed), not starting the tunnel"
    cmd_off
    exit 1
  fi
  log "bypassing the tunnel: ${initial[*]}"
  if (( ${#extra[@]} > 0 )); then
    log "tun2proxy options: ${extra[*]}"
  fi

  if (( LOCAL )); then
    leak_sockets > "$BASELINE_FILE"
  else
    : > "$BASELINE_FILE"
  fi
  if [[ -s $BASELINE_FILE ]]; then
    log "found old proxy sockets with address $TUN_IP: $(wc -l < "$BASELINE_FILE") (left from previous attempts), ignoring"
  fi

  log "starting tun2proxy ($(mask_url "$PROXY_URL"))"
  start_t2p
  write_secret_file "$ACTIVE_FILE" "$url"

  # Wait for the actual event rather than a fixed time: the default route moved to tun.
  # If tun2proxy exited, return immediately without waiting for the timeout.
  local i up=0
  for ((i = 0; i < 100; i++)); do
    (( LOCAL )) && learn_bypass
    t2p_running || break
    if [[ " $(ip -4 route get 1.1.1.1 2>/dev/null) " == *" dev $TUN_NAME "* ]]; then
      up=1
      break
    fi
    sleep 0.1
  done
  if (( ! up )); then
    # Fallback: the interface exists and the process is alive, internet check decides next.
    if ! ip link show "$TUN_NAME" &>/dev/null || ! t2p_running; then
      err "tun2proxy did not start. Log:"
      show_log_tail
      cmd_off
      exit 1
    fi
  fi

  if ! wait_net 15; then
    err "internet through the tunnel does not work, rolling back. Log:"
    show_log_tail
    cmd_off
    exit 1
  fi

  if (( LOCAL )); then
    # Quick loop check; pick up addresses often while watchers are not running yet.
    load_known
    local settle n
    for ((settle = 0; settle < 5; settle++)); do
      learn_bypass
      sleep 0.1
    done
    n="$(leak_count)"
    if (( n > 30 )); then
      err "loop: $n new proxy connections are going through the tunnel, rolling back."
      cmd_off
      exit 1
    fi
  fi

  stop_watchers
  rm -f "$WEDGE_FILE" "$WATCH_STOP_FILE" "$GUARD_PID_FILE" "$HEALTH_PID_FILE"
  local gpid hpid
  ( guard_loop ) 9>&- >>"$LOG_FILE" 2>&1 &
  gpid=$!
  disown
  write_pid_file "$GUARD_PID_FILE" "$gpid"
  ( health_loop ) 9>&- >>"$LOG_FILE" 2>&1 &
  hpid=$!
  disown
  write_pid_file "$HEALTH_PID_FILE" "$hpid"
  refresh_wd_file

  trap - INT TERM
  local took=""
  if [[ -n $t0 && -n ${EPOCHREALTIME:-} ]]; then
    local ms=$(( (${EPOCHREALTIME/[.,]/} - ${t0/[.,]/}) / 1000 ))
    printf -v took ' in %d.%d s' $((ms / 1000)) $((ms % 1000 / 100))
  fi
  ok "enabled$took: all traffic goes through $(mask_url "$url")"
}

# Restart without restoring zapret; if it fails, restore direct access.
cmd_restart() {
  local url="" rc=0
  [[ -f $ACTIVE_FILE ]] && url="$(<"$ACTIVE_FILE")"
  [[ -n $url ]] || url="$(conf_url)"
  log "restarting tunnel"
  KEEP_ZAPRET=1
  cmd_off
  if ! ( cmd_on "$url" ); then
    rc=1
    KEEP_ZAPRET=0
    warn "restart failed, restoring direct access"
    cf_release_proxy
    start_zapret
  fi
  KEEP_ZAPRET=0
  return "$rc"
}

cmd_toggle() {
  lock
  if t2p_running; then
    cmd_stop
  else
    cmd_on ""
  fi
}

cmd_set() {
  local url="${1:-}"
  if [[ -z $url ]]; then
    if [[ -t 0 ]]; then
      read -rs -p "Proxy (10808, host:port or full URL) [$(mask_url "$(conf_url)")]: " url
      echo >&2
      url="${url:-$(conf_url)}"
    else
      die "specify a proxy: incyTun2proxy set 10808 | host:port | socks5://host:port"
    fi
  fi
  parse_url "$url" || exit 1
  url="$PROXY_SPEC"
  conf_put PROXY_URL "$url" || die "failed to save settings to $CONF_FILE"
  ok "saved: $(mask_url "$url")"
  if t2p_running; then
    local a="" apply=0
    if [[ -t 0 ]] && IFS= read -r -p "The previous proxy is active now. Switch to the new one? [Y/n] " a; then
      case "${a:-y}" in
        [Yy]*) apply=1 ;;
      esac
    fi
    if (( apply )); then
      cmd_on "$url"
    else
      log "to apply the new proxy: incyTun2proxy on"
    fi
  fi
}

cmd_log() {
  if [[ ${1:-} == --clear || ${1:-} == -c ]]; then
    if [[ -f $LOG_FILE ]]; then : > "$LOG_FILE"; fi
    rm -f "$LOG_FILE.1"
    ok "log cleared"
    return 0
  fi
  if [[ ! -f $LOG_FILE ]]; then
    log "no log yet"
    return 0
  fi
  if [[ ${1:-} == -f || ${1:-} == --follow ]]; then
    tail -n 40 -f "$LOG_FILE"
  else
    tail -n 80 "$LOG_FILE"
  fi
}

# Escape a string for JSON.
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

json_opt_str() {
  if [[ -n ${1:-} ]]; then
    printf '"%s"' "$(json_escape "$1")"
  else
    printf 'null'
  fi
}

# stdin: lines -> JSON array of strings.
json_lines_array() {
  local first=1 line
  printf '['
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    (( first )) || printf ', '
    first=0
    printf '"%s"' "$(json_escape "$line")"
  done
  printf ']'
}

# Status. Slow checks (proxy, tunnel, external IPs) run simultaneously,
# so status takes as long as the slowest one, not their sum.
# --json prints machine-readable JSON to stdout without colors or text.
cmd_status() {
  local json=0
  case "${1:-}" in
    --json|-j) json=1 ;;
  esac

  local url
  if [[ -f $ACTIVE_FILE ]] && t2p_running; then
    url="$(<"$ACTIVE_FILE")"
  else
    url="$(conf_url)"
  fi
  parse_url "$url" || exit 1

  local f="$STATE_DIR/status.$$" p1 p2 p3 p4 running=0
  t2p_running && running=1
  ( proxy_alive && echo 1 || echo 0 ) > "$f.p" & p1=$!
  ( tunnel_ok && echo 1 || echo 0 ) > "$f.n" & p2=$!
  ( trace_ip 2 ) > "$f.d" & p3=$!
  ( trace_ip 3 -x "$CURL_PROXY" ) > "$f.v" & p4=$!
  wait "$p1" "$p2" "$p3" "$p4"

  local proxy_ok=0 net_ok=0 ip_direct="" ip_proxy=""
  [[ -f "$f.p" && "$(<"$f.p")" == 1 ]] && proxy_ok=1
  [[ -f "$f.n" && "$(<"$f.n")" == 1 ]] && net_ok=1
  [[ -f "$f.d" ]] && ip_direct="$(<"$f.d")"
  [[ -f "$f.v" ]] && ip_proxy="$(<"$f.v")"
  rm -f "$f.p" "$f.n" "$f.d" "$f.v"

  local pid="" t2pbin="" t2pver=""
  { read -r pid < "$PID_FILE"; } 2>/dev/null
  if [[ -n $pid ]] && ! t2p_running; then pid=""; fi
  if t2pbin="$(find_t2p 2>/dev/null)"; then
    t2pver="$(t2p_version "$t2pbin")"
  else
    t2pbin=""
  fi

  local tun_exists=0
  ip link show "$TUN_NAME" &>/dev/null && tun_exists=1

  local routes="" zapret="" z=""
  [[ -s $ROUTES_FILE ]] && routes="$(<"$ROUTES_FILE")"
  zapret="$(active_zapret_units)"
  z="${zapret//$'\n'/ }"
  z="${z% }"

  local autostart="not_installed"
  if systemctl is-active --quiet "$UNIT_NAME" 2>/dev/null; then
    if [[ -e $MANUAL_FILE ]]; then autostart="active_paused"; else autostart="active"; fi
  elif systemctl is-enabled --quiet "$UNIT_NAME" 2>/dev/null; then
    autostart="enabled"
  elif [[ -f $UNIT_FILE ]]; then
    autostart="disabled"
  fi

  local leaks=0
  (( LOCAL && running )) && leaks="$(leak_count)"

  local restarts=0
  if [[ -f $RESTARTS_FILE ]]; then
    restarts="$(awk -v c="$(( $(date +%s) - RESTART_WINDOW ))" '$1 >= c { n++ } END { print n + 0 }' "$RESTARTS_FILE")"
  fi

  local sess_warn=0
  if [[ -f $LOG_FILE ]]; then
    sess_warn="$(grep -ci 'too many sessions' "$LOG_FILE" 2>/dev/null || true)"
    sess_warn="${sess_warn:-0}"
  fi

  local sessions=0
  (( running )) && sessions="$(t2p_session_count)"

  local guard_pid="" health_pid=""
  guard_pid="$(watcher_pid "$GUARD_PID_FILE")"
  health_pid="$(watcher_pid "$HEALTH_PID_FILE")"

  if (( json )); then
    local pid_json=null ver_json=null guard_json=null health_json=null
    local routes_json='[]' zapret_json='[]'
    [[ -n $pid ]] && pid_json="$pid"
    ver_json="$(json_opt_str "$t2pver")"
    [[ -n $guard_pid ]] && guard_json="$guard_pid"
    [[ -n $health_pid ]] && health_json="$health_pid"
    if [[ -n $routes ]]; then
      routes_json="$(printf '%s\n' "$routes" | json_lines_array)"
    fi
    if [[ -n $zapret ]]; then
      zapret_json="$(printf '%s\n' "$zapret" | json_lines_array)"
    fi
    printf '{\n'
    printf '  "running": %s,\n' "$( ((running)) && echo true || echo false )"
    printf '  "proxy": "%s",\n' "$(json_escape "$(mask_url "$PROXY_URL")")"
    printf '  "proxy_provider": %s,\n' "$(json_opt_str "$PROXY_PROVIDER")"
    printf '  "proxy_local": %s,\n' "$( ((LOCAL)) && echo true || echo false )"
    printf '  "proxy_alive": %s,\n' "$( ((proxy_ok)) && echo true || echo false )"
    printf '  "internet": %s,\n' "$( ((net_ok)) && echo true || echo false )"
    printf '  "tun_interface": %s,\n' "$( ((tun_exists)) && echo true || echo false )"
    printf '  "tun2proxy_pid": %s,\n' "$pid_json"
    printf '  "tun2proxy_version": %s,\n' "$ver_json"
    printf '  "sessions": %s,\n' "$sessions"
    printf '  "session_limit_warnings": %s,\n' "$sess_warn"
    printf '  "bypass_routes": %s,\n' "$routes_json"
    printf '  "zapret": %s,\n' "$zapret_json"
    printf '  "autostart": "%s",\n' "$autostart"
    printf '  "leaks": %s,\n' "$leaks"
    printf '  "restarts": %s,\n' "$restarts"
    printf '  "restart_window_seconds": %s,\n' "$RESTART_WINDOW"
    printf '  "external_ip_direct": %s,\n' "$(json_opt_str "$ip_direct")"
    printf '  "external_ip_via_proxy": %s,\n' "$(json_opt_str "$ip_proxy")"
    printf '  "watchdogs": {"guard_pid": %s, "health_pid": %s}\n' "$guard_json" "$health_json"
    printf '}\n'
    return 0
  fi

  if (( running )); then
    printf '%s●%s %stunnel enabled%s\n' "$C_GRN" "$C_RST" "$C_BLD" "$C_RST" >&2
  else
    printf '%s○%s %stunnel disabled%s\n' "$C_YEL" "$C_RST" "$C_BLD" "$C_RST" >&2
  fi
  row "proxy" "$(mask_url "${PROXY_SPEC:-$PROXY_URL}") ($( (( LOCAL )) && echo local || echo remote ))"
  if (( CLOUDFLARE )); then
    if cf_available; then
      local cf_mode cf_state
      cf_mode="$(cf_operation_mode)"
      if cf_connected; then cf_state="connected"; else cf_state="disconnected"; fi
      row "cloudflare" "$cf_state${cf_mode:+, mode $cf_mode}"
    else
      row "cloudflare" "warp-cli not found"
    fi
  fi
  if (( running )); then
    row "tun2proxy" "running (pid $pid${t2pver:+, $t2pver})"
    row "sessions" "$sessions"
  else
    row "tun2proxy" "not running${t2pver:+, $t2pver}"
  fi
  if (( tun_exists )); then
    row "$TUN_NAME" "present"
  else
    row "$TUN_NAME" "absent"
  fi
  if [[ -n $routes ]]; then
    row "bypass" "${routes//$'\n'/ }"
  fi
  row "zapret" "${z:-not running}"
  case "$autostart" in
    active)        row "autostart" "running" ;;
    active_paused) row "autostart" "running, paused: turned off manually" ;;
    enabled)       row "autostart" "enabled, but service is not running" ;;
    disabled)      row "autostart" "disabled (incyTun2proxy autostart on)" ;;
    *)             row "autostart" "not installed (sudo incyTun2proxy install)" ;;
  esac
  if (( running )); then
    if [[ -n $guard_pid && -n $health_pid ]]; then
      row "watchdogs" "fast $guard_pid, health $health_pid"
    else
      row "watchdogs" "${C_YEL}not all running${C_RST} (fast: ${guard_pid:-none}, health: ${health_pid:-none})"
    fi
  fi
  if (( LOCAL && running )); then
    row "leaks" "new proxy connections through the tunnel: $leaks"
  fi
  (( restarts > 0 )) && row "restarts" "$restarts in the last $RESTART_WINDOW s"
  (( sess_warn > 0 )) && row "session limit" "tun2proxy warnings in log: $sess_warn"
  row "external IP" "direct: ${ip_direct:-?}, via proxy: ${ip_proxy:-?}"
  if (( proxy_ok )); then
    row "proxy response" "${C_GRN}responding${C_RST}"
  else
    row "proxy response" "${C_RED}NOT responding${C_RST}"
  fi
  if (( net_ok )); then
    row "internet" "${C_GRN}working${C_RST}"
  else
    row "internet" "${C_RED}NOT working${C_RST}"
  fi
}
