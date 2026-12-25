#!/usr/bin/env bash
# Control zapret services while the tunnel is running.

# ---------- zapret ----------

active_zapret_units() {
  systemctl list-units --type=service --state=active --no-legend --plain 'zapret*' 2>/dev/null \
    | awk '{print $1}'
}

stop_zapret() {
  : > "$ZAPRET_FILE"
  local u
  while read -r u; do
    [[ -n $u ]] || continue
    log "stopping $u"
    echo "$u" >> "$ZAPRET_FILE"
    systemctl stop "$u"
  done < <(active_zapret_units)
}

start_zapret() {
  [[ -s $ZAPRET_FILE ]] || return 0
  local u
  while read -r u; do
    [[ -n $u ]] || continue
    log "starting $u"
    systemctl start "$u"
  done < "$ZAPRET_FILE"
  rm -f "$ZAPRET_FILE"
}
