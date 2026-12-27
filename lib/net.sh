#!/usr/bin/env bash
# Connectivity checks, local proxy peer discovery and leak detection.

# ---------- checks ----------

proxy_listening() { [[ -n "$(ss -tlnH "sport = :$PORT" 2>/dev/null)" ]]; }

proxy_works() {
  curl -s -m 5 --connect-timeout 3 -o /dev/null -x "$CURL_PROXY" "$TEST_URL" 2>/dev/null
}

# A local proxy must be listening; any proxy must actually pass traffic.
proxy_alive() {
  if (( LOCAL )); then
    proxy_listening || return 1
  fi
  proxy_works
}

# External IP from the trace page. $1: timeout, followed by extra curl options.
trace_ip() {
  local t="$1" l
  shift
  while IFS= read -r l; do
    if [[ $l == ip=* ]]; then
      printf '%s' "${l#ip=}"
      return 0
    fi
  done < <(curl -s -m "$t" --connect-timeout 5 "$@" "$TRACE_URL" 2>/dev/null)
  return 0
}

# VPN is considered up when the proxy is alive and the external IP through it
# differs from the direct one. Comparison only makes sense with the tunnel off.
# Both IPs are fetched in parallel; if the direct one fails, the proxy response
# decides, and if neither is available, fall back to proxy_works.
vpn_up() {
  if (( CLOUDFLARE )); then
    cf_client_up
    return
  fi
  if (( LOCAL )); then
    proxy_listening || return 1
  fi
  local f="$STATE_DIR/vpn.$$" direct via p1 p2
  trace_ip 3 > "$f.d" & p1=$!
  trace_ip 4 -x "$CURL_PROXY" > "$f.v" & p2=$!
  wait "$p1" "$p2"
  direct="$(<"$f.d")"
  via="$(<"$f.v")"
  rm -f "$f.d" "$f.v"
  if [[ -n $via ]]; then
    [[ -z $direct || $direct != "$via" ]]
    return
  fi
  proxy_works
}

# With the tunnel on, direct traffic goes through it: this checks the tunnel itself.
tunnel_ok() {
  curl -s -m 4 --connect-timeout 2 -o /dev/null "$TEST_URL" 2>/dev/null && return 0
  sleep 0.2
  curl -s -m 4 --connect-timeout 2 -o /dev/null "$TEST_URL" 2>/dev/null
}

# Wait for internet to come up by polling often instead of sleeping a fixed time.
wait_net() {
  local end=$((SECONDS + ${1:-15}))
  while (( SECONDS < end )); do
    curl -s -m 4 --connect-timeout 2 -o /dev/null "$TEST_URL" 2>/dev/null && return 0
    # While the tunnel is starting, watchers are not running yet: pick up new
    # proxy server addresses ourselves, otherwise client connections loop in the tunnel.
    (( LOCAL )) && learn_bypass
    sleep 0.15
  done
  return 1
}

t2p_running() {
  local pid="" start=""
  { IFS= read -r pid; IFS= read -r start; } < "$PID_FILE" 2>/dev/null || true
  pid_running "$pid" "$start"
}

# ---------- local proxy server address discovery ----------

# Name of the process listening on the local proxy port.
proxy_proc() {
  local l re='users:\(\("([^"]*)"'
  while IFS= read -r l; do
    if [[ $l =~ $re ]]; then
      printf '%s' "${BASH_REMATCH[1]}"
      return 0
    fi
  done < <(ss -tlnpH "sport = :$PORT" 2>/dev/null)
  return 0
}

# stdin: `ss -tnpH` output; $1: process name.
# Prints "remote_IP local_IP" (unique pairs) for public IPv4 connections.
filter_peers() {
  awk -v n="$1" 'index($0, "(\"" n "\",") {
    split($5, p, ":"); split($4, l, ":")
    ip = p[1]
    if (ip !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) next
    if (ip ~ /^(0\.|10\.|127\.|169\.254\.|192\.168\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.|172\.(1[6-9]|2[0-9]|3[01])\.|22[4-9]\.|23[0-9]\.|24[0-9]\.|25[0-5]\.)/) next
    if (!seen[ip " " l[1]]++) print ip, l[1]
  }'
}

proxy_peers() {
  local name="${PROXY_NAME:-$(proxy_proc)}"
  [[ -n $name ]] || return 0
  ss -tnpH 2>/dev/null | filter_peers "$name"
}

# Public IPv4 peers of a local proxy over UDP (Cloudflare One Client tunnels
# its upstream traffic over UDP, so these endpoints must be bypassed too).
proxy_udp_peers() {
  local name="${PROXY_NAME:-$(proxy_proc)}"
  [[ -n $name ]] || return 0
  ss -unpH 2>/dev/null | filter_peers "$name"
}

proxy_all_peers() {
  proxy_peers
  (( CLOUDFLARE )) && proxy_udp_peers
  return 0
}

# Proxy process sockets bound to the tun interface address: a tunnel leak.
# Both TCP and UDP are checked (WARP carries upstream traffic over UDP).
leak_sockets() {
  local name="${PROXY_NAME:-$(proxy_proc)}"
  [[ -n $name ]] || return 0
  { ss -tnpH src "$TUN_IP" 2>/dev/null; ss -unpH src "$TUN_IP" 2>/dev/null; } \
    | grep -F "(\"$name\"," | awk '{print $4, $5}' | sort -u
}

# Sockets that existed before the tunnel started are left over from previous
# attempts (the proxy keeps them open), so remember and subtract them.
leak_new() {
  if [[ -s $BASELINE_FILE ]]; then
    comm -13 "$BASELINE_FILE" <(leak_sockets)
  else
    leak_sockets
  fi
}

leak_count() { leak_new | wc -l; }

# Approximate number of open tun2proxy TCP sockets (active sessions).
t2p_session_count() {
  local pid=""
  { read -r pid < "$PID_FILE"; } 2>/dev/null
  [[ -n $pid ]] || { printf '0'; return 0; }
  t2p_running || { printf '0'; return 0; }
  ss -tnpH 2>/dev/null | grep -c "pid=$pid," || true
}
