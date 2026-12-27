#!/usr/bin/env bash
# Start/stop tun2proxy, network cleanup and watchdogs.

# ---------- start and stop tun2proxy ----------

rotate_log() {
  mkdir -p "$(dirname "$LOG_FILE")"
  if [[ -f $LOG_FILE ]] && (( $(stat -c %s "$LOG_FILE") > 5242880 )); then
    # copytruncate: open file descriptors of watchers and tun2proxy stay valid.
    cp -f "$LOG_FILE" "$LOG_FILE.1" && : > "$LOG_FILE"
  fi
}

start_t2p() {
  ulimit -n "$NOFILE" 2>/dev/null || true
  nohup "$T2P_BIN" --setup --proxy "$PROXY_URL" "${T2P_ARGS[@]}" >>"$LOG_FILE" 2>&1 9>&- &
  local pid=$!
  write_pid_file "$PID_FILE" "$pid"
  disown
}

# Stop tun2proxy: first politely (SIGINT, like Ctrl+C), then harder. Background
# processes often ignore SIGINT, so it only gets 1.5 s.
stop_t2p() {
  local pid="" start="" sig i waits
  { IFS= read -r pid; IFS= read -r start; } < "$PID_FILE" 2>/dev/null || true
  if ! pid_running "$pid" "$start"; then
    return 0
  fi
  log "stopping tun2proxy (pid $pid)"
  for sig in INT TERM KILL; do
    kill "-$sig" "$pid" 2>/dev/null || return 0
    case "$sig" in
      INT)  waits=6 ;;
      TERM) waits=10 ;;
      *)    waits=4 ;;
    esac
    for ((i = 0; i < waits; i++)); do
      kill -0 "$pid" 2>/dev/null || return 0
      sleep 0.25
    done
  done
}

# Print the last log lines to the terminal. In background stderr already goes to the log, so don't duplicate.
show_log_tail() {
  [[ -f $LOG_FILE ]] || return 0
  if [[ "$(stat -L -c %d:%i /dev/fd/2)" == "$(stat -c %d:%i "$LOG_FILE")" ]]; then
    return 0
  fi
  tail -n 15 "$LOG_FILE" >&2
}

cleanup_resolv_conf() {
  local m real mi="${INCYTUN2PROXY_MOUNTINFO:-/proc/self/mountinfo}"
  [[ -r $mi ]] || return 0
  real="$(readlink -f /etc/resolv.conf 2>/dev/null || true)"
  for m in /etc/resolv.conf "$real"; do
    [[ -n $m ]] || continue
    if awk -v m="$m" '$5 == m { found = 1 } END { exit !found }' "$mi" 2>/dev/null; then
      umount "$m" 2>/dev/null || umount /etc/resolv.conf 2>/dev/null || true
      return 0
    fi
  done
  return 0
}

cleanup_net() {
  ip link del "$TUN_NAME" 2>/dev/null
  if [[ -f $ROUTES_FILE ]]; then
    local net
    while read -r net; do
      [[ -n $net ]] && ip route del "$net" 2>/dev/null
    done < "$ROUTES_FILE"
    rm -f "$ROUTES_FILE"
  fi
  cleanup_resolv_conf
  return 0
}

# Stop both watchers and leave a marker so they don't restart themselves.
stop_watchers() {
  : > "$WATCH_STOP_FILE"
  local p s f
  for f in "$GUARD_PID_FILE" "$HEALTH_PID_FILE"; do
    [[ -f $f ]] || continue
    while IFS= read -r p; do
      [[ -n $p ]] || continue
      s=""
      IFS= read -r s || true
      pid_running "$p" "$s" && kill "$p" 2>/dev/null || true
    done < "$f"
  done
  rm -f "$WD_FILE" "$GUARD_PID_FILE" "$HEALTH_PID_FILE"
}

# Full shutdown (internal operation; does not mark the tunnel as manually off).
cmd_off() {
  stop_watchers

  stop_t2p
  rm -f "$PID_FILE" "$ACTIVE_FILE" "$WEDGE_FILE"

  cleanup_net
  if [[ $KEEP_ZAPRET != 1 ]]; then
    cf_release_proxy
    start_zapret
  fi
  ok "disabled"
}

# `incyTun2proxy off`: same, but records that the tunnel was turned off manually,
# and autostart will not re-enable it until the VPN reconnects.
cmd_stop() {
  : > "$MANUAL_FILE"
  cmd_off
  if systemctl is-active --quiet "$UNIT_NAME" 2>/dev/null; then
    log "autostart will not re-enable the tunnel until the VPN reconnects (or until incyTun2proxy on)"
  fi
}

# `incyTun2proxy repair`: recover networking after a failure:
# kill stuck processes, remove tun/routes/stale state files, restore zapret.
cmd_repair() {
  log "recovering network..."
  KEEP_ZAPRET=0
  cmd_off
  rm -f "$BASELINE_FILE" "$RESTARTS_FILE" "$WEDGE_FILE" "$MANUAL_FILE"
  ok "network cleaned up; turn the tunnel back on: incyTun2proxy on"
}

# ---------- watchdogs ----------

# PID of a live watcher from a file (empty if missing or dead).
watcher_pid() {
  local f="$1" pid="" start=""
  [[ -f $f ]] || return 0
  { IFS= read -r pid || return 0; IFS= read -r start || true; } 2>/dev/null < "$f"
  if pid_running "$pid" "$start"; then printf '%s' "$pid"; fi
  return 0
}

refresh_wd_file() {
  local g="" h="" tmp="$WD_FILE.tmp.$$"
  if [[ -f $GUARD_PID_FILE ]]; then IFS= read -r g < "$GUARD_PID_FILE" || true; fi
  if [[ -f $HEALTH_PID_FILE ]]; then IFS= read -r h < "$HEALTH_PID_FILE" || true; fi
  if ! {
    if [[ -n $g ]]; then printf '%s\n' "$g"; fi
    if [[ -n $h ]]; then printf '%s\n' "$h"; fi
  } > "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$WD_FILE" || { rm -f "$tmp"; return 1; }
}

# Restart a crashed watcher (unless the tunnel is being stopped).
ensure_health_watcher() {
  [[ -e $WATCH_STOP_FILE ]] && return 0
  [[ -n "$(watcher_pid "$HEALTH_PID_FILE")" ]] && return 0
  local pid
  ( health_loop ) 9>&- >>"$LOG_FILE" 2>&1 &
  pid=$!
  write_pid_file "$HEALTH_PID_FILE" "$pid"
  refresh_wd_file
  log "health watcher crashed, restarted (pid $pid)"
}

ensure_guard_watcher() {
  [[ -e $WATCH_STOP_FILE ]] && return 0
  [[ -n "$(watcher_pid "$GUARD_PID_FILE")" ]] && return 0
  local pid
  ( guard_loop ) 9>&- >>"$LOG_FILE" 2>&1 &
  pid=$!
  write_pid_file "$GUARD_PID_FILE" "$pid"
  refresh_wd_file
  log "fast watcher crashed, restarted (pid $pid)"
}

restart_allowed() {
  local now cutoff
  now="$(date +%s)"
  cutoff=$((now - RESTART_WINDOW))
  touch "$RESTARTS_FILE"
  awk -v c="$cutoff" '$1 >= c' "$RESTARTS_FILE" > "$RESTARTS_FILE.tmp" \
    && mv -f "$RESTARTS_FILE.tmp" "$RESTARTS_FILE"
  (( $(wc -l < "$RESTARTS_FILE") < MAX_RESTARTS )) || return 1
  echo "$now" >> "$RESTARTS_FILE"
}

recover() {
  # A manual stop or a shutdown of the watchdogs must win over a recovery.
  [[ -e $WATCH_STOP_FILE || -e $MANUAL_FILE ]] && return 0
  if restart_allowed; then
    INCYTUN2PROXY_WATCHDOG=1 "$SELF" restart
  else
    warn "more than $MAX_RESTARTS restarts in $RESTART_WINDOW s, turning the tunnel off"
    INCYTUN2PROXY_WATCHDOG=1 "$SELF" _off
  fi
}

# Fast watcher (every 0.25 s): is tun2proxy alive, new proxy server addresses,
# proxy port, routes. Heavy checks (port, routes) run every 5 seconds,
# file reads are done by bash itself, without cat or grep.
guard_loop() {
  local tick=0 port_gone=0 pid pstart
  load_known
  while true; do
    [[ -e $WATCH_STOP_FILE ]] && return 0
    # Check for new proxy addresses more often than once a second: during a loop
    # the tun2proxy session counter grows very fast.
    sleep 0.25
    [[ -e $WATCH_STOP_FILE ]] && return 0
    tick=$((tick + 1))
    pid="" pstart=""
    { IFS= read -r pid; IFS= read -r pstart; } < "$PID_FILE" 2>/dev/null || true
    if ! pid_running "$pid" "$pstart"; then
      warn "tun2proxy exited on its own"
      recover
      return
    fi
    if [[ -e $WEDGE_FILE ]]; then
      rm -f "$WEDGE_FILE"
      warn "tunnel passes no traffic while the proxy is alive"
      recover
      return
    fi
    if (( LOCAL )); then
      learn_bypass
      if (( tick % 20 == 0 )); then
        PROXY_NAME=""   # the process on the port may have restarted under another name
        ensure_health_watcher
        if proxy_listening; then
          port_gone=0
        else
          port_gone=$((port_gone + 5))
        fi
        if (( port_gone >= PORT_GONE_LIMIT )); then
          warn "proxy has not been listening on port $PORT for $PORT_GONE_LIMIT s, turning the tunnel off"
          INCYTUN2PROXY_WATCHDOG=1 "$SELF" _off
          return
        fi
      fi
    fi
    if (( tick % 20 == 0 )); then
      refresh_routes
    fi
  done
}

# Slow watcher (every HEALTH_INTERVAL seconds): end-to-end traffic checks.
# Proxy and tunnel checks run simultaneously.
health_loop() {
  local p_fail=0 t_fail=0 pa ta p_ok t_ok
  while true; do
    [[ -e $WATCH_STOP_FILE ]] && return 0
    sleep "$HEALTH_INTERVAL"
    [[ -e $WATCH_STOP_FILE ]] && return 0
    rotate_log
    ensure_guard_watcher
    proxy_alive & pa=$!
    tunnel_ok & ta=$!
    p_ok=0 t_ok=0
    wait "$pa" && p_ok=1
    wait "$ta" && t_ok=1
    if (( p_ok )); then
      p_fail=0
    else
      p_fail=$((p_fail + 1))
      # Tunnel failures during a proxy outage are not a wedged tunnel.
      t_fail=0
    fi
    if (( t_ok )); then
      t_fail=0
    else
      t_fail=$((t_fail + 1))
    fi
    if (( p_fail >= PROXY_FAIL_LIMIT )); then
      warn "proxy passed no traffic for $p_fail checks in a row, turning the tunnel off"
      INCYTUN2PROXY_WATCHDOG=1 "$SELF" _off
      return
    fi
    if (( t_fail >= TUNNEL_FAIL_LIMIT && p_fail == 0 )); then
      touch "$WEDGE_FILE"
      t_fail=0
    fi
  done
}
