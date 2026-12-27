#!/usr/bin/env bash
# Update and roll back the tun2proxy binary.

# ---------- tun2proxy update ----------

# Latest GitHub release. The /releases/latest redirect does not use the API limit.
latest_t2p_tag() {
  local url
  url="$(curl -fsSL --max-time 20 --proto '=https' --proto-redir '=https' \
    -o /dev/null -w '%{url_effective}' \
    https://github.com/tun2proxy/tun2proxy/releases/latest 2>/dev/null)" || return 1
  url="${url##*/}"
  [[ $url == v[0-9]* ]] || return 1
  printf '%s' "$url"
}

# Release platform: x86_64/aarch64/armv7/i686 + libc (musl by default — static).
t2p_target() {
  local arch libc="${T2P_LIBC:-musl}"
  case "$(uname -m)" in
    x86_64|amd64)        arch=x86_64 ;;
    aarch64|arm64)       arch=aarch64 ;;
    armv7l|armv7*)       arch=armv7 ;;
    i386|i486|i586|i686) arch=i686; libc=musl ;;
    *) return 1 ;;
  esac
  if [[ $arch == armv7 ]]; then
    if [[ -e /lib/ld-linux-armhf.so.3 ]]; then
      [[ $libc == musl ]] && libc=musleabihf || libc=gnueabihf
    else
      [[ $libc == musl ]] && libc=musleabi || libc=gnueabi
    fi
  fi
  printf '%s-unknown-linux-%s' "$arch" "$libc"
}

# Extract the sha256 digest of an asset from a GitHub release JSON document.
# Works with pretty-printed and compact JSON.
parse_github_asset_digest() {
  local json="$1" asset="$2"
  awk -v asset="$asset" '
    {
      s = $0
      gsub(/[[:space:]]/, "", s)
      needle = "\"name\":\"" asset "\""
      pos = index(s, needle)
      if (!pos) exit
      s = substr(s, pos + length(needle))
      # Stay inside the asset object: stop before the next asset name.
      next_asset = index(s, "\"name\":")
      if (next_asset) s = substr(s, 1, next_asset - 1)
      if (match(s, /"digest":"sha256:[0-9a-fA-F]+/)) {
        d = substr(s, RSTART, RLENGTH)
        sub(/^.*sha256:/, "", d)
        print tolower(d)
      }
    }' <<<"$(printf '%s' "$json" | tr -d '\n\r')"
}

# Extract the sha256 digest of an asset row from the expanded_assets HTML page.
parse_html_asset_digest() {
  local html="$1" asset="$2"
  awk -v a="$asset" '
    {
      if (!seen) {
        if (index($0, "/" a "\"") || index($0, ">" a "<")) { seen = 1 }
      } else if ($0 ~ /^[[:space:]]*<a[[:space:]][^>]*href=/) {
        exit
      }
      if (seen && match($0, /sha256:[0-9a-f]+/)) {
        print substr($0, RSTART + 7, RLENGTH - 7); exit
      }
    }' <<<"$html"
}

# Asset checksum from the release page or the GitHub API (when available).
asset_sha256() {
  local tag="$1" asset="$2" html json digest
  local -a hdr=(-H 'Accept: application/vnd.github+json')
  local copt=(--max-time 20 --proto '=https' --proto-redir '=https')
  html="$(curl -fsSL "${copt[@]}" \
    "https://github.com/tun2proxy/tun2proxy/releases/expanded_assets/$tag" 2>/dev/null)" || html=""
  if [[ -n $html ]]; then
    digest="$(parse_html_asset_digest "$html" "$asset")"
    [[ -n $digest ]] && { printf '%s' "$digest"; return 0; }
  fi
  [[ -n ${GITHUB_TOKEN:-} ]] && hdr+=(-H "Authorization: Bearer $GITHUB_TOKEN")
  json="$(curl -fsSL "${copt[@]}" "${hdr[@]}" \
    "https://api.github.com/repos/tun2proxy/tun2proxy/releases/tags/$tag" 2>/dev/null)" || return 0
  [[ -n $json ]] || return 0
  parse_github_asset_digest "$json" "$asset"
}

extract_zip() {
  if command -v unzip &>/dev/null; then
    unzip -q -o "$1" -d "$2"
  elif command -v bsdtar &>/dev/null; then
    bsdtar -xf "$1" -C "$2"
  elif command -v python3 &>/dev/null; then
    python3 -m zipfile -e "$1" "$2"
  else
    return 1
  fi
}

# $1 is newer than $2 (version comparison, not string comparison).
ver_gt() {
  [[ $1 != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]
}

backup_t2p() {
  mkdir -p "$(dirname "$T2P_BACKUP")" || return 1
  cp -f "$1" "$T2P_BACKUP" || return 1
  printf '%s\n' "$2" > "$T2P_BACKUP.version"
}

# Replace the binary via a temporary file: a running process does not block replacement.
install_t2p_bin() {
  local stage="$T2P_TARGET.new.$$"
  mkdir -p "$(dirname "$T2P_TARGET")" || return 1
  install -m 0755 "$1" "$stage" || return 1
  mv -f "$stage" "$T2P_TARGET" || { rm -f "$stage"; return 1; }
}

cmd_update_rollback() {
  local cur_bin="$1" cur_ver="$2" was=0
  [[ -x $T2P_BACKUP ]] || die "no backup: $T2P_BACKUP"
  local backup_ver=""
  { read -r backup_ver < "$T2P_BACKUP.version"; } 2>/dev/null || backup_ver=""
  t2p_running && was=1
  if ! install_t2p_bin "$T2P_BACKUP"; then
    die "failed to restore $T2P_TARGET from backup"
  fi
  conf_put T2P_BIN "$T2P_TARGET"
  conf_put T2P_VERSION "${backup_ver:-unknown}"
  conf_put T2P_UPDATED "$(date +%s)"
  ok "tun2proxy rolled back: $cur_ver -> ${backup_ver:-previous version} ($T2P_TARGET)"
  if (( was )); then
    cmd_restart
    if t2p_running; then
      ok "tunnel restarted"
    else
      warn "tunnel did not start, enable it: incyTun2proxy on"
    fi
  fi
}

# Update tun2proxy and migrate settings: downloads a GitHub release, verifies
# the checksum, saves a backup, replaces the binary and restarts the tunnel.
# Launch options are re-detected from `--help`, so CLI changes between versions
# are handled automatically.
cmd_update() {
  local check=0 force=0 rollback=0 allow_unverified=0 tag=""
  while (( $# )); do
    case "$1" in
      --check)      check=1 ;;
      --force)      force=1 ;;
      --rollback)   rollback=1 ;;
      --allow-unverified) allow_unverified=1 ;;
      --version=*)  tag="${1#*=}" ;;
      --version)    shift; (( $# )) || die "--version: version required"; tag="$1" ;;
      --libc=*)     T2P_LIBC="${1#*=}" ;;
      --libc)       shift; (( $# )) || die "--libc: gnu or musl required"; T2P_LIBC="$1" ;;
      -h|--help)
        cat >&2 <<EOF
incyTun2proxy update [--check] [--rollback] [--force] [--version vX.Y.Z] [--libc gnu|musl]

  --check             only check whether a new version exists
  --version vX.Y.Z    install a specific version (default: latest)
  --libc gnu|musl     which build to download (default: musl)
  --force             reinstall even if the version is already latest
  --rollback          restore the previous version from backup
  --allow-unverified  install even if the release checksum cannot be verified
EOF
        return 0 ;;
      *) die "unknown update argument: $1" ;;
    esac
    shift
  done
  case "${T2P_LIBC:-musl}" in
    gnu|musl) ;;
    *) die "--libc: expected gnu or musl" ;;
  esac

  local cur_bin cur_ver
  cur_bin="$(find_t2p)" || cur_bin=""
  cur_ver=""
  [[ -n $cur_bin ]] && cur_ver="$(t2p_version "$cur_bin")"
  if [[ -n $cur_bin && -z $cur_ver ]]; then
    die "could not determine version of $cur_bin"
  fi

  if (( rollback )); then
    cmd_update_rollback "${cur_bin:-tun2proxy}" "${cur_ver:-not installed}"
    return
  fi

  if [[ -z $tag ]]; then
    log "checking the latest tun2proxy version on GitHub"
    tag="$(latest_t2p_tag)" || die "could not get the latest version (no network or GitHub unavailable)"
  else
    [[ $tag == v* ]] || tag="v$tag"
  fi
  local new_ver="${tag#v}"
  [[ $new_ver =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] || die "invalid version: $tag"

  if (( check )); then
    if [[ -z $cur_ver ]]; then
      log "tun2proxy is not installed; you can install $new_ver (incyTun2proxy update)"
    elif [[ $cur_ver == "$new_ver" ]]; then
      ok "tun2proxy is already the latest version ($cur_ver)"
    elif ver_gt "$cur_ver" "$new_ver"; then
      log "installed version is $cur_ver, latest on GitHub is $new_ver"
    else
      log "tun2proxy update available: $cur_ver -> $new_ver (incyTun2proxy update)"
    fi
    return 0
  fi

  if [[ -n $cur_ver ]] && (( !force )) && [[ $cur_ver == "$new_ver" ]]; then
    ok "tun2proxy is already the latest version ($cur_ver); reinstall: --force"
    return 0
  fi
  if [[ -n $cur_ver ]] && (( !force )) && ver_gt "$cur_ver" "$new_ver"; then
    warn "installed version $cur_ver is newer than $new_ver; skipping (--force to roll back)"
    return 0
  fi

  local target asset url tmp newbin new_ver_real
  target="$(t2p_target)" || die "architecture $(uname -m) is not supported by tun2proxy releases"
  asset="tun2proxy-$target.zip"
  url="https://github.com/tun2proxy/tun2proxy/releases/download/$tag/$asset"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/incyTun2proxy-update.XXXXXX")" || die "failed to create temporary directory"

  log "downloading $asset ($new_ver)"
  if ! curl -fL --proto '=https' --proto-redir '=https' --retry 3 --connect-timeout 10 \
      -o "$tmp/$asset" "$url" 2>/dev/null; then
    rm -rf "$tmp"
    die "failed to download $url"
  fi

  local want got
  want="$(asset_sha256 "$tag" "$asset")"
  if [[ -n $want ]]; then
    if command -v sha256sum &>/dev/null; then
      got="$(sha256sum "$tmp/$asset" | awk '{print $1}')"
      if [[ $got != "$want" ]]; then
        rm -rf "$tmp"
        die "checksum mismatch (expected $want, got $got)"
      fi
      ok "checksum matched"
    elif (( allow_unverified )); then
      warn "sha256sum not found, checksum not verified"
    else
      rm -rf "$tmp"
      die "sha256sum not found: cannot verify checksum (use --allow-unverified to skip)"
    fi
  elif (( allow_unverified )); then
    warn "checksum for $asset not found, skipping verification"
  else
    rm -rf "$tmp"
    die "checksum for $asset not found; refusing to install unverified binary (use --allow-unverified to skip)"
  fi

  mkdir -p "$tmp/x"
  if ! extract_zip "$tmp/$asset" "$tmp/x"; then
    rm -rf "$tmp"
    die "cannot extract zip (need unzip, bsdtar or python3)"
  fi
  newbin="$(find "$tmp/x" -maxdepth 2 -type f \( -name tun2proxy -o -name tun2proxy-bin \) -print -quit)"
  if [[ -z $newbin ]]; then
    newbin="$(find "$tmp/x" -maxdepth 2 -type f -perm -u+x -print -quit)"
  fi
  if [[ -z $newbin ]]; then
    rm -rf "$tmp"
    die "tun2proxy binary not found in the archive"
  fi
  chmod +x "$newbin"
  new_ver_real="$(t2p_version "$newbin")"
  if [[ -z $new_ver_real ]]; then
    rm -rf "$tmp"
    die "downloaded binary does not run (version cannot be determined)"
  fi

  # Migration: the new version must support everything the script needs to start the tunnel.
  local help missing=() opt
  help="$("$newbin" --help 2>&1)" || true
  for opt in --proxy --setup --bypass; do
    grep -q -- "$opt" <<<"$help" || missing+=("$opt")
  done
  if (( ${#missing[@]} )); then
    rm -rf "$tmp"
    die "$new_ver_real lacks required options: ${missing[*]}; update cancelled, staying on $cur_ver"
  fi
  if [[ $new_ver_real != "$new_ver" ]]; then
    warn "in release $tag the binary reports version $new_ver_real"
  fi

  # CLI changes — shows whether parameter migration worked.
  local old_help="" added=() removed=()
  if [[ -n $cur_bin ]]; then
    old_help="$("$cur_bin" --help 2>&1)" || true
  fi
  for opt in --max-sessions --exit-on-fatal-error --tun --dns --verbosity --mtu --ipv6-enabled; do
    local o=0 n=0
    grep -q -- "$opt" <<<"$old_help" && o=1
    grep -q -- "$opt" <<<"$help" && n=1
    (( o && !n )) && removed+=("$opt")
    (( !o && n )) && added+=("$opt")
  done

  local was=0 active_url
  t2p_running && was=1
  active_url=""
  [[ -f $ACTIVE_FILE ]] && active_url="$(<"$ACTIVE_FILE")"
  [[ -n $active_url ]] || active_url="$(conf_url)"
  parse_url "$active_url" || true

  if [[ -n $cur_bin ]]; then
    log "saving backup of $cur_ver"
    if ! backup_t2p "$cur_bin" "$cur_ver"; then
      rm -rf "$tmp"
      die "failed to save backup to $T2P_BACKUP"
    fi
  fi
  if ! install_t2p_bin "$newbin"; then
    rm -rf "$tmp"
    die "failed to install $T2P_TARGET"
  fi
  rm -rf "$tmp"

  conf_put T2P_BIN "$T2P_TARGET"
  conf_put T2P_VERSION "$new_ver_real"
  conf_put T2P_UPDATED "$(date +%s)"
  if [[ -n $cur_ver ]]; then
    ok "tun2proxy updated: $cur_ver -> $new_ver_real ($T2P_TARGET)"
  else
    ok "tun2proxy installed: $new_ver_real ($T2P_TARGET)"
  fi
  log "settings migrated: T2P_BIN, version and launch options"
  (( ${#added[@]} ))   && log "new options: ${added[*]}"
  (( ${#removed[@]} )) && warn "removed options: ${removed[*]} (will be skipped)"

  if (( was )); then
    log "restarting tunnel on the new version"
    cmd_restart
    if ! t2p_running; then
      if proxy_alive; then
        warn "new version did not start the tunnel, rolling back to $cur_ver"
        if ! install_t2p_bin "$T2P_BACKUP"; then
          die "update failed and restoring the backup from $T2P_BACKUP also failed"
        fi
        conf_put T2P_BIN "$T2P_TARGET"
        conf_put T2P_VERSION "$cur_ver"
        stop_zapret
        cmd_restart
        if t2p_running; then
          die "update cancelled, running $cur_ver"
        fi
        die "update cancelled, but the tunnel did not start; enable it: incyTun2proxy on"
      fi
      warn "proxy is currently unavailable, tunnel did not start; version updated, autostart will enable it later"
    else
      ok "tunnel restarted on $new_ver_real"
    fi
  fi
  log "roll back if problems occur: incyTun2proxy update --rollback"
}
