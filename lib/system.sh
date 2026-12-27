#!/usr/bin/env bash
# Installation, autostart, daemon, diagnostics, usage and main.

# ---------- installation and autostart ----------

install_completions() {
  local cmds="on off toggle status set cloudflare restart repair log install uninstall autostart doctor update help"
  local t d pair
  mkdir -p "$SHARE_DIR/bash-completion/completions" \
           "$SHARE_DIR/fish/vendor_completions.d" \
           "$SHARE_DIR/zsh/site-functions"

  read -r -d '' t <<'EOF' || true
_incyTun2proxy() {
  local cur="${COMP_WORDS[COMP_CWORD]}"
  if (( COMP_CWORD == 1 )); then
    COMPREPLY=( $(compgen -W "__CMDS__" -- "$cur") )
  elif [[ ${COMP_WORDS[1]} == status ]]; then
    COMPREPLY=( $(compgen -W "--json" -- "$cur") )
  elif [[ ${COMP_WORDS[1]} == log ]]; then
    COMPREPLY=( $(compgen -W "-f --follow --clear" -- "$cur") )
  elif [[ ${COMP_WORDS[1]} == autostart ]]; then
    COMPREPLY=( $(compgen -W "on off status" -- "$cur") )
  elif [[ ${COMP_WORDS[1]} == cloudflare ]]; then
    COMPREPLY=( $(compgen -W "on off status use" -- "$cur") )
  elif [[ ${COMP_WORDS[1]} == update ]]; then
    COMPREPLY=( $(compgen -W "--check --rollback --force --allow-unverified --version= --libc=" -- "$cur") )
  fi
}
complete -F _incyTun2proxy incyTun2proxy
EOF
  printf '%s\n' "${t//__CMDS__/$cmds}" > "$SHARE_DIR/bash-completion/completions/incyTun2proxy"

  read -r -d '' t <<'EOF' || true
#compdef incyTun2proxy
if (( CURRENT == 2 )); then
  compadd __CMDS__
elif [[ $words[2] == status ]]; then
  compadd -- --json
elif [[ $words[2] == log ]]; then
  compadd -- -f --follow --clear
elif [[ $words[2] == autostart ]]; then
  compadd on off status
elif [[ $words[2] == cloudflare ]]; then
  compadd on off status use
elif [[ $words[2] == update ]]; then
  compadd -- --check --rollback --force --allow-unverified --version= --libc=
fi
EOF
  printf '%s\n' "${t//__CMDS__/$cmds}" > "$SHARE_DIR/zsh/site-functions/_incyTun2proxy"

  d="complete -c incyTun2proxy -f"$'\n'
  for pair in "on:enable tunnel" "off:disable tunnel" "toggle:toggle" \
              "status:state and checks" "set:save default proxy" \
              "cloudflare:Cloudflare One Client proxy mode" \
              "restart:restart tunnel" "repair:recover network after failure" "log:show log" \
              "install:install and enable autostart" "uninstall:remove" \
              "autostart:autostart control" "doctor:check environment" \
              "update:update tun2proxy" "help:help"; do
    d+="complete -c incyTun2proxy -n __fish_use_subcommand -a ${pair%%:*} -d '${pair#*:}'"$'\n'
  done
  d+="complete -c incyTun2proxy -n '__fish_seen_subcommand_from status' -a '--json'"$'\n'
  d+="complete -c incyTun2proxy -n '__fish_seen_subcommand_from log' -a '-f --follow --clear'"$'\n'
  d+="complete -c incyTun2proxy -n '__fish_seen_subcommand_from autostart' -a 'on off status'"$'\n'
  d+="complete -c incyTun2proxy -n '__fish_seen_subcommand_from cloudflare' -a 'on off status use'"$'\n'
  d+="complete -c incyTun2proxy -n '__fish_seen_subcommand_from update' -a '--check --rollback --force --allow-unverified --version= --libc='"$'\n'
  printf '%s' "$d" > "$SHARE_DIR/fish/vendor_completions.d/incyTun2proxy.fish"
}

remove_completions() {
  rm -f "$SHARE_DIR/bash-completion/completions/incyTun2proxy" \
        "$SHARE_DIR/zsh/site-functions/_incyTun2proxy" \
        "$SHARE_DIR/fish/vendor_completions.d/incyTun2proxy.fish"
}

write_unit() {
  mkdir -p "$(dirname "$UNIT_FILE")"
  cat > "$UNIT_FILE" <<EOF
[Unit]
Description=incyTun2proxy: system-wide tunnel that turns on automatically when the VPN is up
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$INSTALL_BIN daemon
ExecStopPost=$INSTALL_BIN _off
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
}

# One command: script into the system, proxy into settings, tun2proxy into settings,
# service into autostart, shell completion.
cmd_install() {
  local url="" start=1 arg bin
  for arg in "$@"; do
    case "$arg" in
      --no-start) start=0 ;;
      *)          url="$arg" ;;
    esac
  done
  command -v systemctl &>/dev/null || die "systemd is required (systemctl not found)"

  if [[ -n $url ]]; then
    parse_url "$url" || exit 1
    conf_put PROXY_URL "$PROXY_SPEC" || die "failed to save settings to $CONF_FILE"
    ok "proxy saved: $(mask_url "$PROXY_SPEC")"
  fi

  if [[ $SELF != "$(readlink -f "$INSTALL_BIN" 2>/dev/null || true)" ]]; then
    install -Dm755 "$SELF" "$INSTALL_BIN"
  fi
  ok "script installed: $INSTALL_BIN"

  # Modules live next to the script in the repository or in /usr/local/lib/incyTun2proxy.
  if [[ -n ${LIB_DIR:-} && -d $LIB_DIR ]]; then
    local _src_lib _dst_lib
    _src_lib="$(readlink -f "$LIB_DIR")"
    _dst_lib="$(readlink -m "$INSTALL_LIB_DIR")"
    if [[ $_src_lib != "$_dst_lib" ]]; then
      mkdir -p "$INSTALL_LIB_DIR" || die "failed to create $INSTALL_LIB_DIR"
      install -m 0644 "$LIB_DIR"/*.sh "$INSTALL_LIB_DIR"/ || die "failed to install modules"
      ok "modules installed: $INSTALL_LIB_DIR"
    fi
  fi

  # The service runs as root without ~/.cargo/bin in PATH, so remember the path now.
  if bin="$(find_t2p)"; then
    conf_put T2P_BIN "$bin"
    conf_put T2P_VERSION "$(t2p_version "$bin")"
    ok "tun2proxy: $bin"
  else
    warn "tun2proxy not found: install it (cargo install tun2proxy) and run install again"
  fi

  # If the old separate compatibility wrapper exists, point it at the new command.
  if [[ -e $COMPAT_AUTO ]]; then
    printf '#!/usr/bin/env bash\nexec %s daemon "$@"\n' "$INSTALL_BIN" > "$COMPAT_AUTO"
    chmod 755 "$COMPAT_AUTO"
  fi

  write_unit
  install_completions
  # An explicit (re)install resumes autostart even after a manual `off`.
  rm -f "$MANUAL_FILE"
  systemctl daemon-reload
  if (( start )); then
    systemctl enable --now "$UNIT_NAME" >/dev/null 2>&1 || die "failed to enable service: systemctl status $UNIT_NAME"
    ok "autostart enabled and running"
    log "the tunnel will come up automatically when the VPN is up (checked every 2 s)"
  else
    systemctl enable "$UNIT_NAME" >/dev/null 2>&1 || die "failed to enable service"
    ok "autostart enabled (will start at boot)"
  fi
  log "next: incyTun2proxy status | off | on | log. Shell completion will work in a new terminal"
}

cmd_uninstall() {
  local purge=0
  [[ ${1:-} == --purge ]] && purge=1
  systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
  "$SELF" _off 2>/dev/null || true
  rm -f "$UNIT_FILE"
  systemctl daemon-reload 2>/dev/null || true
  remove_completions
  if [[ -e $COMPAT_AUTO || -L $COMPAT_AUTO ]]; then
    rm -f "$COMPAT_AUTO"
  fi
  if (( purge )); then
    local saved_bin
    saved_bin="$(conf_get T2P_BIN)"
    if [[ -n $saved_bin && $saved_bin == "$T2P_TARGET" ]]; then
      rm -f "$T2P_TARGET"
    fi
    rm -f "$T2P_BACKUP" "$T2P_BACKUP.version"
    rm -f "$CONF_FILE" "$LOG_FILE" "$LOG_FILE.1"
    rm -rf "$STATE_DIR"
    ok "settings, log and state removed"
  fi
  ok "autostart removed, tunnel disabled"
  rm -f "$INSTALL_BIN"
  local _f
  for _f in common config net cloudflare routes zapret tunnel update commands system; do
    rm -f "$INSTALL_LIB_DIR/$_f.sh"
  done
  rmdir "$INSTALL_LIB_DIR" 2>/dev/null || true
  ok "script removed: $INSTALL_BIN"
}

cmd_autostart() {
  case "${1:-status}" in
    on|enable)
      shift
      cmd_install "$@"
      ;;
    off|disable)
      if [[ ! -f $UNIT_FILE ]]; then
        log "autostart is not installed"
        return 0
      fi
      systemctl disable --now "$UNIT_NAME" >/dev/null 2>&1 || true
      ok "autostart disabled (tunnel is off too; bring it back: incyTun2proxy autostart on)"
      ;;
    status)
      if systemctl is-active --quiet "$UNIT_NAME" 2>/dev/null; then
        ok "autostart is running"
      elif systemctl is-enabled --quiet "$UNIT_NAME" 2>/dev/null; then
        warn "autostart is enabled, but the service is not running: systemctl status $UNIT_NAME"
      elif [[ -f $UNIT_FILE ]]; then
        log "autostart is disabled: incyTun2proxy autostart on"
      else
        log "autostart is not installed: sudo incyTun2proxy install"
      fi
      ;;
    *) die "incyTun2proxy autostart on|off|status" ;;
  esac
}

# Autostart loop (formerly the separate incyTun2proxy-auto): waits until the VPN
# client turns the VPN on, then enables the tunnel. The tunnel is turned off by
# the internal watchdog (when the proxy stays gone or restarts do not help), or
# by stopping the service. Checks run in this same process, without starting a new bash.
cmd_daemon() {
  local STABLE=2 MAX_FAILS=3
  local INTERVAL="${INCYTUN2PROXY_AUTO_INTERVAL:-2}"
  local COOLDOWN="${INCYTUN2PROXY_AUTO_COOLDOWN:-30}"
  local n=0 fails=0 was_on=0 bad_url=0
  log "autostart: watching for VPN"
  while true; do
    if ! parse_url "$(conf_url)"; then
      (( bad_url )) || err "invalid proxy in $CONF_FILE, waiting for a fix"
      bad_url=1
      sleep 30
      continue
    fi
    bad_url=0
    if t2p_running; then
      was_on=1
      n=0
      fails=0
    elif (( was_on )); then
      # The tunnel was on and disappeared (rolled back itself or is restarting):
      # don't rush to enable it again to avoid network flapping.
      log "tunnel went off, waiting ${COOLDOWN} s"
      was_on=0
      n=0
      sleep "$COOLDOWN"
      continue
    elif vpn_up; then
      if [[ -e $MANUAL_FILE ]]; then
        n=0   # turned off manually: wait until the VPN reconnects
      else
        n=$((n + 1))
        if (( n >= STABLE && fails < MAX_FAILS )); then
          log "VPN is up, enabling the tunnel"
          if "$SELF" on; then
            fails=0
            was_on=1
          else
            fails=$((fails + 1))
            warn "enable failed ($fails of $MAX_FAILS)"
          fi
          n=0
          sleep "$INTERVAL"
        fi
      fi
    else
      n=0
      fails=0
      rm -f "$MANUAL_FILE"
    fi
    sleep "$INTERVAL"
  done
}

cmd_doctor() {
  local bad=0 c bin
  for c in curl ss ip flock awk getent systemctl stat; do
    if command -v "$c" &>/dev/null; then
      ok "$c"
    else
      err "$c not found"
      bad=1
    fi
  done
  if bin="$(find_t2p)"; then
    local ver
    ver="$(t2p_version "$bin")"
    ok "tun2proxy: $bin${ver:+ (version $ver)}"
    log "update: incyTun2proxy update (check: incyTun2proxy update --check)"
  else
    err "tun2proxy not found: cargo install tun2proxy (binary tun2proxy-bin) or download a release"
    bad=1
  fi
  if command -v unzip &>/dev/null || command -v bsdtar &>/dev/null || command -v python3 &>/dev/null; then
    ok "zip extraction"
  else
    warn "no unzip/bsdtar/python3: incyTun2proxy update will not be able to extract the release"
  fi
  if command -v sha256sum &>/dev/null; then
    ok "sha256sum"
  else
    warn "sha256sum not found: incyTun2proxy update cannot verify checksums"
  fi
  if [[ -c /dev/net/tun ]]; then ok "/dev/net/tun"; else err "/dev/net/tun missing (tun module)"; bad=1; fi
  if parse_url "$(conf_url)"; then
    log "proxy in settings: $(mask_url "$PROXY_SPEC")"
    if (( CLOUDFLARE )); then
      if cf_available; then
        local cf_mode cf_state
        cf_mode="$(cf_operation_mode)"
        if cf_connected; then cf_state="connected"; else cf_state="disconnected"; fi
        ok "Cloudflare One Client: $(cf_bin) ($cf_state${cf_mode:+, mode $cf_mode})"
      else
        err "Cloudflare One Client not found (warp-cli)"
        bad=1
      fi
    fi
    if proxy_alive; then ok "proxy responds"; else warn "proxy is not responding right now (VPN off?)"; fi
  else
    bad=1
  fi
  if [[ -f $UNIT_FILE ]]; then ok "autostart installed ($UNIT_FILE)"; else log "autostart not installed: sudo incyTun2proxy install"; fi
  if (( bad )); then
    err "there are problems, see above"
    return 1
  fi
  ok "everything is in place"
}

usage() {
  cat <<EOF
incyTun2proxy $VERSION: system-wide tunnel through any proxy (tun2proxy)

Main:
  incyTun2proxy on [proxy]     enable (without an argument: proxy from settings)
  incyTun2proxy off            disable
  incyTun2proxy toggle         toggle
  incyTun2proxy status [--json] state and checks (--json: for scripts)
  incyTun2proxy set [proxy]    save the default proxy
  incyTun2proxy cloudflare on|off|status|use
                               use Cloudflare One Client (WARP) proxy mode
  incyTun2proxy restart        restart the tunnel
  incyTun2proxy repair         recover networking after a failure (remove tun, routes, stuck watchdogs)
  incyTun2proxy log [-f|--clear] log (-f: follow, --clear: clear)
  incyTun2proxy doctor         check that everything is installed
  incyTun2proxy update         update tun2proxy and migrate settings
                            (--check: check, --rollback: roll back)

Autostart (the tunnel comes up automatically when the VPN is up):
  sudo incyTun2proxy install [proxy]    install system-wide and enable, in one command
  incyTun2proxy autostart on|off|status
  incyTun2proxy uninstall [--purge]

Proxy short forms:
  10808              socks5://127.0.0.1:10808
  host:port          socks5://host:port
  http://host:3128   and any full URL (socks5, socks4, http)
  cloudflare         Cloudflare One Client proxy mode (SOCKS5 on 127.0.0.1:40000)
  cloudflare://40001 Cloudflare One Client proxy mode on a custom port
EOF
}

cmd_default() {
  if t2p_running; then
    local active=""
    if [[ -f $ACTIVE_FILE ]]; then active="$(<"$ACTIVE_FILE")"; fi
    if [[ -n $active ]]; then
      ok "tunnel enabled ($(mask_url "$active"))"
    else
      ok "tunnel enabled"
    fi
  else
    log "tunnel disabled"
  fi
  echo
  usage
}

main() {
  case "${1:-}" in
    help|-h|--help) usage; exit 0 ;;
    version|-V|--version) echo "incyTun2proxy $VERSION"; exit 0 ;;
  esac
  if [[ $EUID -ne 0 && -z ${INCYTUN2PROXY_TEST:-} ]]; then
    exec sudo "$SELF" "$@"
  fi
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR" 2>/dev/null || true

  case "${1:-}" in
    "")                cmd_default ;;
    on|start|up)       lock; cmd_on "${2:-}" ;;
    off|stop|down)     lock; cmd_stop ;;
    _off)
      lock
      if [[ -n ${INCYTUN2PROXY_WATCHDOG:-} && ( -e $WATCH_STOP_FILE || -e $MANUAL_FILE ) ]]; then
        return 0
      fi
      cmd_off ;;
    toggle)            cmd_toggle ;;
    restart)
      lock
      if [[ -n ${INCYTUN2PROXY_WATCHDOG:-} && ( -e $WATCH_STOP_FILE || -e $MANUAL_FILE ) ]]; then
        log "watchdog restart skipped: tunnel is stopped"
        return 0
      fi
      cmd_restart ;;
    repair|fix)        lock; cmd_repair ;;
    set)               lock; cmd_set "${2:-}" ;;
    cloudflare|warp|cf) cmd_cloudflare "${@:2}" ;;
    status|st)         cmd_status "${2:-}" ;;
    log|logs)          cmd_log "${2:-}" ;;
    install)           lock; cmd_install "${@:2}" ;;
    uninstall)         cmd_uninstall "${2:-}" ;;
    autostart)
      case "${2:-status}" in on|enable) lock ;; esac
      cmd_autostart "${@:2}" ;;
    daemon)            cmd_daemon ;;
    doctor)            cmd_doctor ;;
    update|upgrade)    lock; cmd_update "${@:2}" ;;
    is-on)             t2p_running ;;
    vpn-up)            parse_url "$(conf_url)" && vpn_up ;;
    *)                 err "unknown command: $1"; usage >&2; exit 1 ;;
  esac
}
