#!/usr/bin/env bash
# Proxy parsing, config handling and tun2proxy discovery.

# ---------- proxy and settings ----------

# Port numbers 1..65535 (leading zeros allowed); guards against overflow.
valid_port() {
  local p="$1"
  p="${p#"${p%%[!0]*}"}"
  [[ -n $p && ${#p} -le 5 ]] && (( 10#$p >= 1 && 10#$p <= 65535 ))
}

parse_url() {
  local url="$1"
  SCHEME="" HOST="" PORT="" LOCAL=0 PROXY_URL="" CURL_PROXY=""
  PROXY_PROVIDER="" PROXY_SPEC="" CLOUDFLARE=0
  # Cloudflare One Client (WARP) proxy mode: "cloudflare", "warp",
  # "cloudflare://[127.0.0.1:]port". incyTun2proxy switches WARP into proxy
  # mode and connects it automatically when the tunnel starts.
  case "${url,,}" in
    cloudflare|warp|cf) url="cloudflare://" ;;
  esac
  if [[ $url =~ ^(cloudflare|warp)://((127\.0\.0\.1):)?([0-9]*)/?$ ]]; then
    port="${BASH_REMATCH[4]:-40000}"
    if ! valid_port "$port"; then
      err "cannot parse proxy: invalid Cloudflare proxy port: $port"
      return 1
    fi
    SCHEME="socks5"
    HOST="127.0.0.1"
    PORT="$((10#$port))"
    PROXY_PROVIDER="cloudflare"
    CLOUDFLARE=1
    PROXY_SPEC="cloudflare://$PORT"
    PROXY_URL="socks5://127.0.0.1:$PORT"
    CURL_PROXY="socks5h://127.0.0.1:$PORT"
    LOCAL=1
    return 0
  fi
  # Short forms: 10808 and host:port
  if [[ $url =~ ^[0-9]{2,5}$ ]]; then
    url="socks5://127.0.0.1:$url"
  elif [[ $url != *://* ]]; then
    url="socks5://$url"
  fi
  local re='^(socks5|socks4|http)://(([^@/]+)@)?([^:/@[:space:]]+):([0-9]+)/?$'
  if [[ ! $url =~ $re ]]; then
    err "cannot parse proxy: $(mask_url "$url")"
    log "format: 10808, host:port, socks5://[user:pass@]host:port, socks4://host:port, http://host:port or cloudflare://[port] (IPv6 is not supported)"
    return 1
  fi
  SCHEME="${BASH_REMATCH[1]}"
  HOST="${BASH_REMATCH[4]}"
  PORT="${BASH_REMATCH[5]}"
  if ! valid_port "$PORT"; then
    err "cannot parse proxy: invalid port: $PORT"
    return 1
  fi
  PORT=$((10#${PORT#"${PORT%%[!0]*}"}))
  PROXY_URL="$url"
  PROXY_SPEC="$url"
  case "$SCHEME" in
    socks5) CURL_PROXY="${url/socks5:/socks5h:}" ;;
    socks4) CURL_PROXY="${url/socks4:/socks4a:}" ;;
    *)      CURL_PROXY="$url" ;;
  esac
  case "$HOST" in
    127.*|localhost) LOCAL=1 ;;
    *)               LOCAL=0 ;;
  esac
  return 0
}

# Settings are KEY=VALUE; the file is read line by line, never executed.
conf_get() {
  local k="$1" l v=""
  [[ -f $CONF_FILE ]] || return 0
  while IFS= read -r l; do
    l="${l%$'\r'}"
    l="${l#"${l%%[![:space:]]*}"}"
    [[ $l == "$k="* ]] || continue
    v="${l#*=}"
    while [[ $v == [[:space:]]* ]]; do v="${v#?}"; done
    while [[ $v == *[[:space:]] ]]; do v="${v%?}"; done
    if [[ $v =~ ^(.*[^[:space:]])[[:space:]]+#.*$ ]]; then
      v="${BASH_REMATCH[1]}"
    elif [[ $v =~ ^#.*$ ]]; then
      v=""
    fi
  done < "$CONF_FILE"
  printf '%s' "$v"
}

conf_put() {
  local k="$1" v="$2" l tl tmp="$CONF_FILE.tmp.$$"
  mkdir -p "$(dirname "$CONF_FILE")" || return 1
  if ! (
    umask 077
    {
      if [[ -f $CONF_FILE ]]; then
        while IFS= read -r l; do
          l="${l%$'\r'}"
          tl="${l#"${l%%[![:space:]]*}"}"
          [[ $tl == "$k="* ]] || printf '%s\n' "$l"
        done < "$CONF_FILE"
      fi
      printf '%s=%s\n' "$k" "$v"
    } > "$tmp"
  ); then
    rm -f "$tmp"
    return 1
  fi
  mv -f "$tmp" "$CONF_FILE" || { rm -f "$tmp"; return 1; }
}

conf_url() {
  local u
  u="$(conf_get PROXY_URL)"
  printf '%s' "${u:-$DEFAULT_URL}"
}

find_t2p() {
  local c h homes=()
  c="$(conf_get T2P_BIN)"
  if [[ -n $c && -x $c ]]; then
    echo "$c"
    return 0
  fi
  for c in tun2proxy-bin tun2proxy; do
    command -v "$c" && return 0
  done
  if [[ -n ${SUDO_USER:-} ]]; then
    h="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
    [[ -n $h ]] && homes+=("$h")
  fi
  homes+=("${HOME:-/root}" /root)
  for h in "${homes[@]}"; do
    for c in tun2proxy-bin tun2proxy; do
      [[ -x $h/.cargo/bin/$c ]] && { echo "$h/.cargo/bin/$c"; return 0; }
    done
  done
  [[ -x /usr/local/bin/tun2proxy-bin ]] && { echo /usr/local/bin/tun2proxy-bin; return 0; }
  return 1
}

# tun2proxy version (second field of the first `--version` line).
t2p_version() {
  "$1" --version 2>/dev/null | awk 'NR == 1 { print $2; exit }'
}

# Prints one argument per line: only options supported by this tun2proxy version.
t2p_extra_args() {
  local help verb dns mtu extra arg
  local -a _t2p_extra=()
  help="$("$1" --help 2>&1)"
  if grep -q -- '--max-sessions' <<<"$help"; then
    printf '%s\n' --max-sessions "$MAX_SESSIONS"
  fi
  if grep -q -- '--exit-on-fatal-error' <<<"$help"; then
    printf '%s\n' --exit-on-fatal-error
  fi
  if grep -q -- '--tun <' <<<"$help"; then
    printf '%s\n' --tun "$TUN_NAME"
  fi
  verb="$(conf_get VERBOSITY)"; verb="${verb:-$T2P_VERBOSITY}"
  dns="$(conf_get DNS_MODE)"; dns="${dns:-$T2P_DNS}"
  mtu="$(conf_get MTU)"; mtu="${mtu:-$T2P_MTU}"
  if [[ -n $verb ]] && grep -q -- '--verbosity' <<<"$help"; then
    printf '%s\n' --verbosity "$verb"
  fi
  if [[ -n $dns ]] && grep -q -- '--dns' <<<"$help"; then
    printf '%s\n' --dns "$dns"
  fi
  if [[ -n $mtu ]] && grep -q -- '--mtu' <<<"$help"; then
    printf '%s\n' --mtu "$mtu"
  fi
  extra="$(conf_get T2P_EXTRA_ARGS)"; extra="${extra:-$T2P_EXTRA_ARGS}"
  if [[ -n $extra ]]; then
    read -ra _t2p_extra <<<"$extra"
    for arg in "${_t2p_extra[@]}"; do printf '%s\n' "$arg"; done
  fi
  return 0
}
