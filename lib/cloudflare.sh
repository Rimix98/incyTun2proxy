#!/usr/bin/env bash
# Cloudflare One Client (WARP) integration: switch the client to SOCKS5 proxy
# mode, connect it and restore its previous mode when the tunnel is stopped.

CF_STATE_FILE="${INCYTUN2PROXY_CF_STATE:-$STATE_DIR/cloudflare.state}"
CF_DEFAULT_PORT=40000
WARP_CLI="${INCYTUN2PROXY_WARP_CLI:-warp-cli}"

cf_bin() {
  local p
  if [[ $WARP_CLI == */* ]]; then
    [[ -x $WARP_CLI ]] && { printf '%s' "$WARP_CLI"; return 0; }
  elif p="$(command -v "$WARP_CLI" 2>/dev/null)"; then
    printf '%s' "$p"
    return 0
  fi
  for p in /usr/sbin/warp-cli /usr/bin/warp-cli /usr/local/bin/warp-cli; do
    [[ -x $p ]] && { printf '%s' "$p"; return 0; }
  done
  return 1
}

cf_available() { cf_bin >/dev/null 2>&1; }

# Run warp-cli non-interactively (accept TOS, no pagination/colors).
_cf() {
  local b
  b="$(cf_bin)" || return 127
  if command -v timeout >/dev/null 2>&1; then
    timeout 20 "$b" --accept-tos --no-ansi "$@"
  else
    "$b" --accept-tos --no-ansi "$@"
  fi
}

# Current WARP operation mode (warp, doh, proxy, ...), empty if unknown.
cf_operation_mode() {
  local out mode="" flat
  out="$(_cf -j settings 2>/dev/null)" || out=""
  if [[ -n $out ]]; then
    flat="${out//$'\n'/ }"
    flat="${flat//$'\r'/ }"
    mode="$(sed -n 's/.*"operation_mode"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' <<<"$flat" | head -n 1)"
    if [[ -z $mode ]]; then
      mode="$(sed -n 's/.*"mode"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' <<<"$flat" | head -n 1)"
    fi
  fi
  if [[ -z $mode ]]; then
    out="$(_cf settings 2>/dev/null)" || out=""
    mode="$(sed -n -E 's/^[[:space:]]*([Oo]peration [Mm]ode|[Mm]ode):[[:space:]]*([^[:space:]]*).*/\2/p' <<<"$out" | head -n 1)"
  fi
  printf '%s' "${mode,,}"
}

# Current Cloudflare One Client proxy port (empty if unavailable/unknown).
cf_proxy_port() {
  local out port="" flat
  out="$(_cf -j settings 2>/dev/null)" || out=""
  if [[ -n $out ]]; then
    flat="${out//$'\n'/ }"
    flat="${flat//$'\r'/ }"
    port="$(awk 'match($0, /"(proxy_port|proxyPort)"[[:space:]]*:[[:space:]]*[0-9]+/) {
      s = substr($0, RSTART, RLENGTH); sub(/^.*:[[:space:]]*/, "", s); print s; exit
    }' <<<"$flat")"
  fi
  if [[ -z $port ]]; then
    out="$(_cf settings 2>/dev/null)" || out=""
    port="$(sed -n 's/^[[:space:]]*[Pp]roxy [Pp]ort:[[:space:]]*\([0-9][0-9]*\).*/\1/p' <<<"$out" | head -n 1)"
  fi
  printf '%s' "$port"
}

cf_connected() {
  local out
  out="$(_cf -j status 2>/dev/null)" || out=""
  if [[ -z $out ]]; then
    out="$(_cf status 2>/dev/null)" || out=""
  fi
  grep -Eqi '"status"[[:space:]]*:[[:space:]]*"Connected"|Status update:[[:space:]]*Connected|^[[:space:]]*Connected([[:space:]]|$)' <<<"$out"
}

cf_set_mode() {
  _cf mode "$1" >/dev/null 2>&1 || _cf set-mode "$1" >/dev/null 2>&1
}

cf_set_port() {
  _cf proxy port "$1" >/dev/null 2>&1 || _cf set-proxy-port "$1" >/dev/null 2>&1
}

cf_ensure_service() {
  command -v systemctl >/dev/null 2>&1 || return 0
  systemctl is-active --quiet warp-svc 2>/dev/null && return 0
  systemctl start warp-svc >/dev/null 2>&1 || true
  local i
  for ((i = 0; i < 20; i++)); do
    systemctl is-active --quiet warp-svc 2>/dev/null && return 0
    sleep 0.1
  done
  return 0
}

cf_state_get() {
  local key="$1" l v=""
  [[ -f $CF_STATE_FILE ]] || return 0
  while IFS= read -r l; do
    [[ $l == "$key="* ]] && v="${l#*=}"
  done < "$CF_STATE_FILE"
  printf '%s' "$v"
}

# Is the Cloudflare client up (connected, or already serving the local proxy)?
cf_client_up() {
  cf_available || return 1
  cf_connected && return 0
  proxy_alive
}

# Saved Cloudflare proxy spec (honors a custom port) or the default.
cf_preferred_spec() {
  if parse_url "$(conf_url)" 2>/dev/null && (( CLOUDFLARE )); then
    printf '%s' "$PROXY_SPEC"
    return 0
  fi
  if [[ -f $ACTIVE_FILE ]] && parse_url "$(<"$ACTIVE_FILE")" 2>/dev/null && (( CLOUDFLARE )); then
    printf '%s' "$PROXY_SPEC"
    return 0
  fi
  printf 'cloudflare://'
}

# Ensure Cloudflare One Client runs in SOCKS5 proxy mode on 127.0.0.1:$PORT.
# The previous mode and connection state are saved once, so off/repair can
# put the client back the way the user had it.
cf_prepare_proxy() {
  local port="${PORT:-$CF_DEFAULT_PORT}" prev_mode prev_conn cur_mode switched=0 i
  local port_before port_changed=0
  cf_available || {
    err "Cloudflare One Client not found (warp-cli)"
    log "install Cloudflare WARP / One Client and log in first"
    return 1
  }
  cf_ensure_service

  if [[ ! -f $CF_STATE_FILE ]]; then
    prev_mode="$(cf_operation_mode)"
    [[ -n $prev_mode ]] || prev_mode="warp"
    if cf_connected; then prev_conn=1; else prev_conn=0; fi
    local prev_port
    prev_port="$(cf_proxy_port)"
    mkdir -p "$(dirname "$CF_STATE_FILE")" || return 1
    local tmp="$CF_STATE_FILE.tmp.$$"
    if ! ( umask 077; printf 'mode=%s\nconnected=%s\nport=%s\nused_port=%s\n' \
        "$prev_mode" "$prev_conn" "$prev_port" "$port" > "$tmp" ); then
      rm -f "$tmp"
      return 1
    fi
    mv -f "$tmp" "$CF_STATE_FILE" || { rm -f "$tmp"; return 1; }
  fi

  port_before="$(cf_proxy_port)"
  cur_mode="$(cf_operation_mode)"
  if [[ $cur_mode != proxy ]]; then
    if ! cf_set_mode proxy; then
      err "Cloudflare One Client: could not switch to proxy mode"
      return 1
    fi
    switched=1
    log "Cloudflare One Client: switched to proxy mode"
  fi
  cf_set_port "$port" || warn "Cloudflare One Client: could not set proxy port $port"
  if [[ -n $port_before && $port_before != "$port" ]]; then
    port_changed=1
  fi

  if (( switched )) || ! cf_connected; then
    if ! _cf connect >/dev/null 2>&1 && ! cf_connected; then
      err "Cloudflare One Client: could not connect (is it registered? run warp-cli registration new)"
      return 1
    fi
    log "Cloudflare One Client: connecting"
  elif (( port_changed )); then
    _cf disconnect >/dev/null 2>&1 || true
    if ! _cf connect >/dev/null 2>&1 && ! cf_connected; then
      err "Cloudflare One Client: could not reconnect on proxy port $port"
      return 1
    fi
    log "Cloudflare One Client: reconnecting on proxy port $port"
  fi

  for ((i = 0; i < 100; i++)); do
    proxy_listening && return 0
    sleep 0.1
  done
  err "Cloudflare One Client: local SOCKS5 proxy did not start on 127.0.0.1:$port"
  return 1
}

# Restore the mode/connection state saved before the tunnel was enabled.
cf_release_proxy() {
  [[ -f $CF_STATE_FILE ]] || return 0
  local mode conn prev_port used_port
  mode="$(cf_state_get mode)"
  conn="$(cf_state_get connected)"
  prev_port="$(cf_state_get port)"
  used_port="$(cf_state_get used_port)"
  [[ -n $mode ]] || { rm -f "$CF_STATE_FILE"; return 0; }
  cf_available || return 0
  if [[ $mode == proxy ]]; then
    if [[ $conn == 0 ]]; then
      _cf disconnect >/dev/null 2>&1 || true
    elif ! cf_connected; then
      _cf connect >/dev/null 2>&1 || true
    fi
    if [[ -n $prev_port && $prev_port != "$used_port" ]]; then
      cf_set_port "$prev_port" || warn "Cloudflare One Client: could not restore proxy port $prev_port"
    fi
    rm -f "$CF_STATE_FILE"
    return 0
  fi
  if cf_set_mode "$mode"; then
    if [[ -n $prev_port && $prev_port != "$used_port" ]]; then
      cf_set_port "$prev_port" || warn "Cloudflare One Client: could not restore proxy port $prev_port"
    fi
    if [[ $conn == 1 ]]; then
      _cf connect >/dev/null 2>&1 || true
    else
      _cf disconnect >/dev/null 2>&1 || true
    fi
    rm -f "$CF_STATE_FILE"
    log "Cloudflare One Client: restored mode $mode"
  else
    warn "Cloudflare One Client: could not restore mode $mode"
    return 1
  fi
  return 0
}

cf_show_status() {
  if ! cf_available; then
    warn "Cloudflare One Client not found (warp-cli)"
    return 1
  fi
  local mode conn state listen="not listening" url
  mode="$(cf_operation_mode)"
  if cf_connected; then state="connected"; else state="disconnected"; fi
  if [[ -f $ACTIVE_FILE ]] && t2p_running; then
    url="$(<"$ACTIVE_FILE")"
  else
    url="$(conf_url)"
  fi
  if parse_url "$url" && (( CLOUDFLARE )); then
    if proxy_listening; then listen="listening on 127.0.0.1:$PORT"; else listen="not listening on 127.0.0.1:$PORT"; fi
  fi
  row "cloudflare" "${state}${mode:+, mode $mode}"
  row "proxy" "$listen"
  if t2p_running; then
    ok "tunnel enabled"
  else
    log "tunnel disabled"
  fi
}

cmd_cloudflare() {
  case "${1:-status}" in
    status|st)
      cf_show_status
      ;;
    use|set)
      lock
      parse_url "cloudflare://" || exit 1
      conf_put PROXY_URL "$PROXY_SPEC" || die "failed to save settings to $CONF_FILE"
      ok "saved: $(mask_url "$PROXY_SPEC")"
      if t2p_running; then
        log "the previous proxy is active now; switch with: incyTun2proxy on cloudflare"
      fi
      ;;
    on|start|up)
      lock
      local spec
      spec="$(cf_preferred_spec)"
      cmd_on "$spec"
      ;;
    off|stop|down)
      lock
      if [[ -f $ACTIVE_FILE ]] && parse_url "$(<"$ACTIVE_FILE")" && (( CLOUDFLARE )); then
        cmd_stop
      else
        cf_release_proxy
        ok "Cloudflare One Client proxy mode released"
      fi
      ;;
    *) die "incyTun2proxy cloudflare on|off|status|use" ;;
  esac
}
