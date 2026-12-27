#!/usr/bin/env bash
# Tunnel bypass routes and their automatic maintenance.

# ---------- bypass routes ----------

# Default route via the physical interface (skip the tunnel's own routes).
detect_gw() {
  local line fields i
  GW="" DEV=""
  while IFS= read -r line; do
    [[ " $line " == *" dev $TUN_NAME "* ]] && continue
    read -ra fields <<<"$line"
    for ((i = 0; i < ${#fields[@]} - 1; i++)); do
      case "${fields[i]}" in
        via) GW="${fields[i+1]}" ;;
        dev) DEV="${fields[i+1]}" ;;
      esac
    done
    break
  done < <(ip -4 route show default 2>/dev/null)
  return 0
}

apply_route() {
  local net="$1"
  if [[ -n $GW ]]; then
    ip route replace "$net" via "$GW" dev "$DEV" 2>/dev/null
  else
    ip route replace "$net" dev "$DEV" 2>/dev/null
  fi
}

# Remember the proxy server address so it survives tunnel restarts.
remember_addr() {
  local net="$1"
  [[ -n $net ]] || return 0
  [[ -n ${KNOWN[$net]+x} ]] && return 0
  KNOWN["$net"]=1
  state_add_line "$KNOWN_FILE" "$net"
}

add_bypass() {
  local rc=0
  apply_route "$1" || { rc=$?; warn "could not add bypass route $1"; }
  state_add_line "$ROUTES_FILE" "$1"
  remember_addr "$1"
  return "$rc"
}

# Kill only proxy-process sockets that leaked into the tunnel to this address.
# Do not touch other applications' connections to the same IP.
kill_proxy_loops() {
  local ip="$1" name="${PROXY_NAME:-$(proxy_proc)}" sport dport
  [[ -n $name ]] || return 0
  while read -r sport dport; do
    [[ -n $sport && -n $dport ]] || continue
    ss -t -K src "$TUN_IP" dst "$ip" sport = ":$sport" dport = ":$dport" &>/dev/null || true
    ss -u -K src "$TUN_IP" dst "$ip" sport = ":$sport" dport = ":$dport" &>/dev/null || true
  done < <({ ss -tnpH 2>/dev/null; ss -unpH 2>/dev/null; } | awk -v n="$name" -v tip="$TUN_IP" -v dst="$ip" '
    index($0, "(\"" n "\",") {
      split($4, l, ":"); split($5, p, ":");
      if (l[1] == tip && p[1] == dst) print l[length(l)], p[length(p)]
    }' | sort -u)
  return 0
}

load_known() {
  local n f
  KNOWN=()
  for f in "$KNOWN_FILE" "$ROUTES_FILE"; do
    [[ -f $f ]] || continue
    while read -r n; do
      [[ -n $n ]] && KNOWN["$n"]=1
    done < "$f"
  done
  return 0
}

# If the gateway or interface changed, or a bypass route disappeared (e.g.
# NetworkManager reconnected the network), restore all routes.
# The routing table is read with one ip call instead of one per address.
refresh_routes() {
  local og="$GW" od="$DEV" net missing=0 dst
  local -A have=()
  detect_gw
  if [[ -z $DEV ]]; then
    GW="$og"
    DEV="$od"
    return 0
  fi
  if [[ $GW != "$og" || $DEV != "$od" ]]; then
    missing=1
  else
    while read -r dst _; do
      have[$dst]=1
    done < <(ip -4 route show 2>/dev/null)
    for net in "${!KNOWN[@]}"; do
      if [[ -z ${have[${net%/32}]+x} ]]; then
        missing=1
        break
      fi
    done
  fi
  if (( missing )); then
    log "bypass routes restored (gateway: ${GW:-none}, interface: $DEV)"
    for net in "${!KNOWN[@]}"; do
      apply_route "$net"
    done
  fi
  return 0
}

# Add new addresses the proxy process connects to as bypass routes.
# Two calls (ss and awk) instead of a dozen; the process name is cached.
learn_bypass() {
  local ip
  [[ -n $PROXY_NAME ]] || PROXY_NAME="$(proxy_proc)"
  [[ -n $PROXY_NAME ]] || return 0
  while read -r ip _; do
    [[ -n $ip ]] || continue
    [[ -n ${KNOWN[$ip/32]+x} ]] && continue
    add_bypass "$ip/32" || true
    log "new proxy server address: $ip, added as a tunnel bypass"
    # The old connection went into the tunnel and got stuck: kill it so the proxy reconnects.
    kill_proxy_loops "$ip"
  done < <(proxy_all_peers)
  return 0
}
