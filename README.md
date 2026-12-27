# incyTun2proxy

`incyTun2proxy` turns a local or remote proxy (SOCKS5/SOCKS4/HTTP) into a system-wide
TUN tunnel using `tun2proxy`, with automatic startup when a VPN client appears.

## Architecture

The project is split into a thin entrypoint and focused shell modules under `lib/`.
All modules share the same shell process and globals from `lib/common.sh`.

```
incyTun2proxy             Entrypoint: locates lib/, sources modules, calls main()
lib/
  common.sh                Configuration defaults, paths, globals, output, locking
  config.sh                Proxy URL parsing, config file read/write, tun2proxy discovery
  net.sh                   Connectivity checks, local-proxy peer discovery, leak detection
  cloudflare.sh            Cloudflare One Client (WARP) proxy-mode lifecycle
  routes.sh                Physical gateway detection, bypass routes, route learning/refresh
  zapret.sh                Stop/start zapret services around the tunnel
  tunnel.sh                tun2proxy lifecycle, network cleanup, guard/health watchers
  update.sh                tun2proxy download, checksum verification, update and rollback
  commands.sh              User commands: on/off helpers, on, restart, toggle, set, log, status
  system.sh                Install/uninstall, autostart, daemon, doctor, usage, main()
tests/run.sh               Lightweight regression tests with mocked ip/tun2proxy
Makefile                   check, test, install targets
```

Module loading order is defined in `incyTun2proxy`:

`common -> config -> net -> cloudflare -> routes -> zapret -> tunnel -> update -> commands -> system`

Runtime data lives in `/run/incyTun2proxy` (override with `INCYTUN2PROXY_STATE_DIR`):

- `tun2proxy.pid`, `watchers.pid`, `guard.pid`, `health.pid` — running processes and watchdog PIDs
- `active.url` — current proxy URL with credentials (mode 0600)
- `bypass.routes` — active bypass routes for the current tunnel session
- `known.addrs` — discovered proxy server addresses persisted across restarts
- `leak.baseline`, `restarts`, `wedge`, `manual-off`, `zapret.units` — watchdog state
- `cloudflare.state` — Cloudflare One Client mode/connection to restore on `off`

## Configuration (`/etc/incyTun2proxy.conf`)

Stored as plain `KEY=VALUE` lines:

```ini
PROXY_URL=socks5://127.0.0.1:10808
VERBOSITY=warn          # tun2proxy log level (default: warn)
DNS_MODE=virtual        # optional: direct | virtual | over-tcp
MTU=1400                # optional: tun MTU
T2P_EXTRA_ARGS=--tcp-mss 1360   # optional extra tun2proxy flags
```

## Cloudflare One Client (WARP)

Cloudflare One Client (WARP) can expose a local SOCKS5 proxy; `incyTun2proxy`
can manage it automatically and turn it into a system-wide TUN tunnel:

```bash
sudo incyTun2proxy cloudflare use   # save Cloudflare as the default proxy
sudo incyTun2proxy cloudflare on    # switch WARP to proxy mode, connect, enable tunnel
incyTun2proxy cloudflare status     # WARP state and local proxy listener
sudo incyTun2proxy cloudflare off   # disable tunnel and restore WARP's previous mode
```

The same works with proxy shortcuts `cloudflare`, `warp` or `cf`, and custom
ports with `cloudflare://40001`. When starting the tunnel, `incyTun2proxy`
requests `warp-cli` to switch to proxy mode (default port `40000`), connects
WARP, waits for the local SOCKS5 listener and bypasses WARP's upstream
endpoints (TCP and UDP). When the tunnel is turned off or repaired, the
previous WARP mode, connection state and proxy port are restored. `warp-cli` must be
installed, registered and able to accept the Terms of Service.

Useful commands:

```bash
incyTun2proxy status
incyTun2proxy status --json # machine-readable state for scripts/trays
incyTun2proxy repair        # recover networking after a crash or stale tunnel
incyTun2proxy log -f
incyTun2proxy log --clear   # truncate the current log and remove .1
```

Release archives for `update` are checksum-verified against the release page or
GitHub API; `--allow-unverified` explicitly opts out when no digest is available.

## Installation layout

`incyTun2proxy install` deploys:

- `/usr/local/bin/incyTun2proxy` — entrypoint
- `/usr/local/lib/incyTun2proxy/*.sh` — modules
- `/etc/systemd/system/incyTun2proxy-auto.service` — autostart service

The entrypoint searches for modules in this order:
`$INCYTUN2PROXY_LIB`, `<script dir>/lib`, `<script dir>/../lib/incyTun2proxy`,
`/usr/local/lib/incyTun2proxy`.

## Development

Run syntax checks and regression tests without root:

```bash
make check
make test
```

Install or update the system copy (requires an interactive terminal for sudo):

```bash
sudo ./incyTun2proxy install
```
