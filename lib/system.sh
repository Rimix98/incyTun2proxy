#!/usr/bin/env bash
# Installation, autostart, daemon, diagnostics, usage and main.

# ---------- installation and autostart ----------

install_completions() {
  local cmds="on off toggle status set restart repair log install uninstall autostart doctor update help"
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
  elif [[ ${COMP_WORDS[1]} == update ]]; then
    COMPREPLY=( $(compgen -W "--check --rollback --force --version= --libc=" -- "$cur") )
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
elif [[ $words[2] == update ]]; then
  compadd -- --check --rollback --force --version= --libc=
fi
EOF
  printf '%s\n' "${t//__CMDS__/$cmds}" > "$SHARE_DIR/zsh/site-functions/_incyTun2proxy"

  d="complete -c incyTun2proxy -f"$'\n'
  for pair in "on:enable tunnel" "off:disable tunnel" "toggle:toggle" \
              "status:state and checks" "set:save default proxy" \
              "restart:restart tunnel" "repair:recover network after failure" "log:show log" \
              "install:install and enable autostart" "uninstall:remove" \
              "autostart:autostart control" "doctor:check environment" \
              "update:update tun2proxy" "help:help"; do
    d+="complete -c incyTun2proxy -n __fish_use_subcommand -a ${pair%%:*} -d '${pair#*:}'"$'\n'
  done
  d+="complete -c incyTun2proxy -n '__fish_seen_subcommand_from status' -a '--json'"$'\n'
  d+="complete -c incyTun2proxy -n '__fish_seen_subcommand_from log' -a '-f --follow --clear'"$'\n'
  d+="complete -c incyTun2proxy -n '__fish_seen_subcommand_from autostart' -a 'on off status'"$'\n'
  d+="complete -c incyTun2proxy -n '__fish_seen_subcommand_from update' -a '--check --rollback --force --version= --libc='"$'\n'
  printf '%s' "$d" > "$SHARE_DIR/fish/vendor_completions.d/incyTun2proxy.fish"
}

remove_completions() {
  rm -f "$SHARE_DIR/bash-completion/completions/incyTun2proxy" \
        "$SHARE_DIR/zsh/site-functions/_incyTun2proxy" \
        "$SHARE_DIR/fish/vendor_completions.d/incyTun2proxy.fish"
}

remove_old_completions() {
  rm -f "$SHARE_DIR/bash-completion/completions/proxy-mode" \
        "$SHARE_DIR/zsh/site-functions/_proxy-mode" \
        "$SHARE_DIR/fish/vendor_completions.d/proxy-mode.fish"
}

legacy_install_present() {
  [[ -e $OLD_BIN || -L $OLD_BIN || -e $OLD_AUTO_BIN || -L $OLD_AUTO_BIN ||
     -f $OLD_UNIT_FILE || -f $OLD_CONF || -f $OLD_LOG || -f $OLD_LOG.1 ||
     -d $OLD_STATE_DIR || -d $OLD_LIB_DIR ||
     -f "$SHARE_DIR/bash-completion/completions/proxy-mode" ||
     -f "$SHARE_DIR/zsh/site-functions/_proxy-mode" ||
     -f "$SHARE_DIR/fish/vendor_completions.d/proxy-mode.fish" ]]
}

# Stop and remove the old proxy-mode service. Must run before deleting its binary:
# the unit runs `proxy-mode _off` on stop to clean up the tunnel.
stop_legacy_service() {
  [[ -f $OLD_UNIT_FILE ]] || return 0
  systemctl disable --now "$OLD_UNIT_NAME" >/dev/null 2>&1 || true
  rm -f "$OLD_UNIT_FILE"
  systemctl daemon-reload 2>/dev/null || true
}

# Migrate settings, log, known proxy addresses and autostart from the old
# `proxy-mode` installation, then remove the old files.
migrate_legacy_install() {
  legacy_install_present || return 0
  log "migrating old proxy-mode installation..."
  stop_legacy_service

  if [[ -f $OLD_CONF ]]; then
    if [[ ! -f $CONF_FILE ]]; then
      install -Dm600 "$OLD_CONF" "$CONF_FILE"
      ok "settings migrated: $CONF_FILE"
    else
      warn "keeping existing $CONF_FILE; removing old $OLD_CONF"
    fi
    rm -f "$OLD_CONF"
  fi

  if [[ -f $OLD_STATE_DIR/known.addrs ]]; then
    mkdir -p "$STATE_DIR"
    if [[ ! -f $KNOWN_FILE ]]; then
      install -m0644 "$OLD_STATE_DIR/known.addrs" "$KNOWN_FILE"
    else
      local line
      while IFS= read -r line; do
        state_add_line "$KNOWN_FILE" "$line"
      done < "$OLD_STATE_DIR/known.addrs"
    fi
  fi

  if [[ -f $OLD_LOG ]]; then
    mkdir -p "$(dirname "$LOG_FILE")"
    if [[ ! -f $LOG_FILE ]]; then
      mv -f "$OLD_LOG" "$LOG_FILE"
    else
      cat "$OLD_LOG" >> "$LOG_FILE" || true
      rm -f "$OLD_LOG"
    fi
  fi
  if [[ -f $OLD_LOG.1 ]]; then
    if [[ ! -e $LOG_FILE.1 ]]; then
      mv -f "$OLD_LOG.1" "$LOG_FILE.1"
    else
      rm -f "$OLD_LOG.1"
    fi
  fi

  rm -rf "$OLD_STATE_DIR" "$OLD_LIB_DIR"
  rm -f "$OLD_BIN" "$OLD_AUTO_BIN"
  remove_old_completions
  ok "old proxy-mode installation removed"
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
  fi

  migrate_legacy_install

  if [[ -n $url ]]; then
    conf_put PROXY_URL "$PROXY_URL"
    ok "proxy saved: $(mask_url "$PROXY_URL")"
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
      mkdir -p "$INSTALL_LIB_DIR"
      install -m 0644 "$LIB_DIR"/*.sh "$INSTALL_LIB_DIR"/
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
  legacy_install_present && {
    stop_legacy_service
    if (( purge )); then
      rm -f "$OLD_CONF" "$OLD_LOG" "$OLD_LOG.1"
      rm -rf "$OLD_STATE_DIR"
    fi
    rm -f "$OLD_BIN" "$OLD_AUTO_BIN"
    rm -rf "$OLD_LIB_DIR"
    remove_old_completions
  }
  [[ -e $COMPAT_AUTO ]] && rm -f "$COMPAT_AUTO"
  if (( purge )); then
    rm -f "$CONF_FILE" "$LOG_FILE" "$LOG_FILE.1"
    rm -rf "$STATE_DIR"
    ok "settings, log and state removed"
  fi
  ok "autostart removed, tunnel disabled"
  rm -f "$INSTALL_BIN"
  local _f
  for _f in common config net routes zapret tunnel update commands system; do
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
  rm -f "$MANUAL_FILE"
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
  for c in curl ss ip flock awk getent systemctl; do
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
  if [[ -c /dev/net/tun ]]; then ok "/dev/net/tun"; else err "/dev/net/tun missing (tun module)"; bad=1; fi
  if parse_url "$(conf_url)"; then
    log "proxy in settings: $(mask_url "$PROXY_URL")"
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
EOF
}

cmd_default() {
  if t2p_running; then
    ok "tunnel enabled ($(mask_url "$(<"$ACTIVE_FILE")"))"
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

  case "${1:-}" in
    "")                cmd_default ;;
    on|start|up)       lock; cmd_on "${2:-}" ;;
    off|stop|down)     lock; cmd_stop ;;
    _off)              lock; cmd_off ;;
    toggle)            cmd_toggle ;;
    restart)           lock; cmd_restart ;;
    repair|fix)        lock; cmd_repair ;;
    set)               lock; cmd_set "${2:-}" ;;
    status|st)         cmd_status "${2:-}" ;;
    log|logs)          cmd_log "${2:-}" ;;
    install)           cmd_install "${@:2}" ;;
    uninstall)         cmd_uninstall "${2:-}" ;;
    autostart)         cmd_autostart "${@:2}" ;;
    daemon)            cmd_daemon ;;
    doctor)            cmd_doctor ;;
    update|upgrade)    lock; cmd_update "${@:2}" ;;
    is-on)             t2p_running ;;
    vpn-up)            parse_url "$(conf_url)" && vpn_up ;;
    *)                 err "unknown command: $1"; usage >&2; exit 1 ;;
  esac
}
