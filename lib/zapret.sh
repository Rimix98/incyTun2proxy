#!/usr/bin/env bash
# Control zapret services while the tunnel is running.

# ---------- zapret ----------

active_zapret_units() {
  systemctl list-units --type=service --state=active --no-legend --plain 'zapret*' 2>/dev/null \
    | awk '{print $1}'
}

stop_zapret() {
  # Keep units that were already stopped for this tunnel (e.g. when called
  # again before start_zapret ran), otherwise they would never be restarted.
  local u
  while read -r u; do
    [[ -n $u ]] || continue
    log "stopping $u"
    state_add_line "$ZAPRET_FILE" "$u"
    systemctl stop "$u" || warn "could not stop $u"
  done < <(active_zapret_units)
}

start_zapret() {
  [[ -s $ZAPRET_FILE ]] || return 0
  local u failed=()
  while read -r u; do
    [[ -n $u ]] || continue
    log "starting $u"
    if systemctl start "$u"; then
      continue
    fi
    warn "could not start $u (will retry on next disable)"
    failed+=("$u")
  done < "$ZAPRET_FILE"
  if (( ${#failed[@]} )); then
    printf '%s\n' "${failed[@]}" > "$ZAPRET_FILE"
  else
    rm -f "$ZAPRET_FILE"
  fi
}
