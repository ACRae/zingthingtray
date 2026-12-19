# Project plan

## Vision

A minimal [Syncthing](https://syncthing.net) status icon for the system tray, written in pure Zig
with no C dependencies: a simpler, faster replacement for
[syncthingtray](https://github.com/Martch/syncthingtray). It does one thing — show the state of
Syncthing and its shared folders in the tray — and otherwise stays out of the way.

## Goals

1. See at a glance whether Syncthing is healthy, syncing, in error or unreachable.
2. Left-click opens the Syncthing web UI (the full UI lives there; we do not duplicate it).
3. Fast and light: one small static binary, push-style updates, no polling storms, no icon
   themes or asset files.
4. Zero dependencies: D-Bus wire protocol, StatusNotifierItem and the icon renderer are all
   plain Zig. `zig build` must work on any Linux box; `nix build` on NixOS.
5. Works out of the box on the developer machine: NixOS + sway (swaybar tray), Syncthing 2.x,
   with address/API key discovered from Syncthing's own config.

## Non-goals (v1)

* No tooltips, menus or windows. swaybar renders neither tooltips nor dbusmenu, so the only UI
  surface is icon pixels, status and click events.
* No per-folder icons, no pausing/resuming folders, no notifications, no transfer-rate graphs.
  The state model is designed so per-folder icons can be added later without rework.
* No support for ancient X11 system tray protocol (`_NET_SYSTEM_TRAY_S0`); StatusNotifierItem only.

## Environment survey (2026-12-19)

| Surface | Finding | Consequence |
|---|---|---|
| Tray host | swaybar 1.12 (no waybar/swaync). Tray shown on all outputs by default. Session bus `unix:path=/run/user/1000/bus`. | Target the `org.kde.StatusNotifierItem` (SNI) D-Bus protocol. |
| swaybar tray | Reads only `Status`, `IconName`, `IconPixmap`, `AttentionIconName`, `AttentionIconPixmap`, `ItemIsMenu`, `Menu`, `IconThemePath` via `Properties.Get`; **ignores `ToolTip`**; dbusmenu rendering is `// TODO` in `swaybar/tray/item.c`. Clicks call `Activate`/`SecondaryActivate`/`ContextMenu`/`Scroll`. | No tooltips or menus. UI = icon + status + click events. |
| Icons | swaybar looks up `IconName` in icon-theme dirs, which do not exist on NixOS (`/usr/share/icons` is absent). `IconPixmap` is `a(iiay)`: square, ARGB32, big-endian; swaybar picks the size closest to bar height and scales with cairo. | Ship raw pixmaps at several sizes. Draw them procedurally; Zig 0.17 std has no image decoder, so PNG assets would add a decoder for no benefit. |
| Syncthing | v2.2.0, `http://127.0.0.1:8384`, `tls="false"`, API key in `<gui>` of `~/.config/syncthing/config.xml`. 11 folders, 6 devices. `/rest/db/status?folder=` has `state`, `errors`, `pullErrors`, `watchError`, `needBytes`. `/rest/events?since=N&timeout=S` long-polls; the filter parameter that works is `types=` (`events=` returns an empty body). | Discover address/key from the XML; bootstrap from `/rest/config/*` + `/rest/db/status`; then long-poll events. |
| Zig | 0.17.1 (same version in nixpkgs). std moved onto the `std.Io` interface: `std.net` is gone (`std.Io.net.UnixAddress.init(p).connect(io)`), `std.Io.File.stdout()`, `main(init: std.process.Init)`. `std.http.Client.fetch` and `std.json.parseFromSlice`/`Value` exist; `std.posix.poll` exists. | Write against the new `std.Io` APIs; verify each API in the std source or with `tools/zig_probe.zig` before use (see [zig-0.17.md](zig-0.17.md)). |
| Tooling | `gh` authenticated; `fuzzel`, `notify-send`, `xdg-open` installed. nixpkgs provides `zigStdenv` and `zig.hook`. | Repo init is one command; the flake is trivial while we stay pure Zig. |

## Decisions

| # | Decision | Alternatives considered | Rationale |
|---|---|---|---|
| D1 | Implement the D-Bus wire protocol directly in Zig. | Link sd-bus or libdbus via C. | ~600–800 lines for the subset we need (EXTERNAL auth, `Hello`, name watching, marshal/demarshal, method dispatch). Keeps the build dependency-free and avoids pkg-config/header drift. |
| D2 | One icon for v1; state model is a list of folders plus API health so per-folder icons can be added later. | Main icon + dynamic per-folder icons (appear only while syncing/error/out-of-sync); one icon per folder always; single icon + external `fuzzel` menu. | Minimal first; verify the whole pipeline (D-Bus → swaybar → Syncthing → icon) before adding surface area. |
| D3 | Data source: bootstrap + `/rest/events` long-poll. | Poll `/rest/db/status` every N seconds; events with polling fallback. | Long-poll is push-style: immediate updates, no periodic load. Bootstrap covers the initial snapshot; a failed/overflowed `since` re-bootstraps. |
| D4 | Two threads: D-Bus loop and Syncthing poller, sharing a mutex-protected state. | Single thread with poll on both sockets. | swaybar's `Properties.Get` must be answered within the D-Bus timeout even while we block on the HTTP long-poll; `std.http` is blocking, so two threads is simplest. |
| D5 | Icons are drawn procedurally (anti-aliased signed-distance shapes) at 16/22/24/32/48/64 px and tinted by state. The mark follows the Syncthing logo's structure (disc, inner ring, four nodes, three spokes) drawn from scratch in code, with a state emblem bubble (rotating spinner while syncing, exclamation on error). | Embed PNGs (needs a decoder); icon-name lookup (needs icon themes, absent on NixOS); copy icons from syncthingtray. | No assets, crisp at any scale, color is a parameter, animation is a frame parameter. syncthingtray's icons are GPL-2.0 and generated as SVG at runtime (itself based on the MPL-2.0 Syncthing logo); copying them is incompatible with this project's MIT license. The procedural glyph is our own rendering with the same visual language, not a copy. |
| D6 | Left-click opens the Syncthing web UI; other buttons are no-ops in v1. | Rescan/pause actions, external menus. | The web UI already offers every action; keep the tray passive. |
| D7 | Syncthing connection settings auto-discovered from its config XML; overridable by flags/env. | Require configuration. | Works with zero setup on a standard install; a tiny XML scan suffices (we only need `<address>`, `<apikey>`, `<tls>` in `<gui>`). |
| D8 | HTTPS support by loading Syncthing's own `https-cert.pem` into the CA bundle when `tls="true"`. | Skip HTTPS; disable certificate checks. | Syncthing's default GUI is HTTPS with a self-signed cert; trusting exactly that cert is correct and cheap. |
| D9 | Animated icon while syncing (frame index advanced on a timer, `NewIcon` signal per frame). | Static icon. | Chosen for v1; swaybar re-fetches three properties per `NewIcon`, so the frame rate is kept low (~2–3 fps). |
| D10 | Nix: flake with the package, a dev shell and a home-manager module declaring a systemd user service. | Package only; no Nix files. | Standard flake outputs (`packages`, `devShells`, `homeManagerModules`); the service snippet makes it one line to enable under sway. |
| D11 | Public GitHub repository, MIT license. | Other licenses; private. | Per owner decision. |
| D12 | Zig 0.17 discipline: before using a std API, check the installed std source or compile a probe; keep the verified patterns in `doc/zig-0.17.md` and `tools/zig_probe.zig`. | Relying on remembered/pre-0.16 Zig idioms. | 0.16/0.17 moved I/O, allocators, sync primitives and the build system; most online examples no longer compile. |

## Architecture

```
src/main.zig        flags/env, wiring, owns the shared State
src/config.zig      CLI + env + Syncthing config.xml discovery (tiny XML scan)
src/state.zig        Syncthing model: API health, devices, folders (state/needBytes/errors) → icon state
src/syncthing.zig    std.http.Client: bootstrap + /rest/events long-poll loop, backoff on failure
src/dbus/wire.zig    D-Bus wire format: message header/body marshal + demarshal, basic types, variants
src/dbus/conn.zig    Connection: connect to $DBUS_SESSION_BUS_ADDRESS, EXTERNAL auth, Hello,
                    name acquisition/monitoring, poll + dispatch of incoming method calls
src/tray.zig         org.kde.StatusNotifierItem: properties, Activate/SecondaryActivate/
                    ContextMenu/Scroll, NewIcon/NewStatus signals, re-registration on sway restart
src/icon.zig         procedural renderer → a(iiay) pixmaps, color from state, animation frame
build.zig(+.zon)     build; `zig build test` runs unit tests
flake.nix            package, dev shell, home-manager module (systemd user service)
doc/                 this documentation
```

### Threading and data flow

```
Syncthing  ──HTTP long-poll──▶  syncthing.zig (thread B)  ──update──▶  State (mutex)
                                                                      │ change
swaybar  ◀──D-Bus signals/props──  tray.zig (thread A, D-Bus loop)  ◀──read───┘
   │ Activate
   └─▶ xdg-open <gui url>
```

* Thread A polls the D-Bus socket and must respond to `Properties.Get` immediately. While the
  state is syncing it wakes every `sync_frame_interval_ms` (400 ms) to advance the spinner and
  emit `NewIcon`; otherwise it uses a relaxed 250 ms tick to pick up state changes.
* Thread B blocks on `/rest/events?since=…&timeout=60`; on state change it updates `State` and
  emits `NewIcon` (and `NewStatus` when the SNI status changes). Writes to the D-Bus socket are
  serialized with a mutex.

### Icon states (v1)

| Icon | State | Derived from |
|---|---|---|
| green | ok | API reachable, no folder syncing or with issues |
| yellow, `(!)` badge in the spinner corner | issues | API reachable, any folder out of sync (`needBytes > 0` or `needTotalItems > 0`) or with a folder error (`state == error`, `errors > 0`, `pullErrors > 0`, `watchError` or `error` text) |
| blue, animated spinner | syncing | any folder `state` in {`scanning`, `scan-waiting`, `sync-preparing`, `syncing`, `sync-waiting`} |
| red, `(!)` badge in the spinner corner | error | API reachable but the REST API fails (401/403 bad key, non-2xx HTTP status, health failure, malformed JSON) |
| gray | offline | API unreachable (connection refused, timeout, connection reset/closed) |

Priority: offline > API error > syncing > folder issues > ok: syncing (blue) wins over folder
issues (yellow) while a sync runs. Both yellow and red use the same bottom-right dark bubble
position as the syncing spinner, with an exclamation mark instead of the rotating arc. The
animation timer runs only while syncing.

### Configuration

Precedence: command-line flags > environment variables > discovered values > defaults.

| Setting | Flag | Env | Discovered | Default |
|---|---|---|---|---|
| Syncthing config | `--config PATH` | `ZINGTHINGTRAY_CONFIG` | first existing of `$SYNCTHING_HOME/config.xml`, `~/.config/syncthing/config.xml`, `~/.local/state/syncthing/config.xml` | — |
| REST address | `--address URL` | `ZINGTHINGTRAY_ADDRESS` | `<gui><address>` (scheme and port added if missing; `tls` decides scheme) | `http://127.0.0.1:8384` |
| API key | `--api-key KEY` | `ZINGTHINGTRAY_API_KEY` | `<gui><apikey>` | — |
| TLS cert | — | — | `https-cert.pem` next to the config | — |
| Long-poll timeout | `--timeout S` | `ZINGTHINGTRAY_TIMEOUT` | — | 60 s |
| Log level | `--log-level LEVEL` | `ZINGTHINGTRAY_LOG` | — | warn |

### Robustness

* API down: icon gray, reconnect with exponential backoff capped at 30 s; a 410/overflow on
  `since` triggers a re-bootstrap.
* swaybar/sway restart: monitor `NameOwnerChanged` for both
  `org.kde.StatusNotifierWatcher` and `org.freedesktop.StatusNotifierWatcher`, debounce the
  change (200 ms), then register with the preferred available watcher (KDE, else freedesktop)
  and re-send the current icon; switching protocol releases the old service name.
* Syncthing restart: events buffer restarts; treat like bootstrap.
* Malformed messages from the bus are logged and dropped, never fatal.

### Shutdown

The poller thread may be blocked in a long-poll HTTP request (up to `event_timeout_s`, default
60 s) or in a backoff sleep. On SIGINT/SIGTERM the D-Bus loop exits, logs "shutting down" and
calls `std.process.exit(0)`; the OS reclaims the thread and its memory. There is no persistent
state to flush. Unit tests still run under `std.testing.allocator`, so leaks are caught there.

## Risks and mitigations

| Risk | Mitigation |
|---|---|
| D-Bus marshalling bugs (alignment, variants, signatures) | Unit tests for round-trips of every type we emit/consume; verify with `busctl --user monitor` and `gdbus` against a live swaybar. |
| Zig 0.17 std API churn | Each API verified in the std source on this machine before use; `minimum_zig_version` pinned in `build.zig.zon`. |
| Long-poll blocks thread B for up to the timeout; shutdown latency | Use a 60 s timeout and accept up to 60 s shutdown delay in v1, or close the connection on shutdown via the shared state flag. |
| HTTPS with Syncthing's self-signed cert under `std.http` | Covered by a milestone task; fallback is to report `unsupported` clearly in logs. |
| swaybar version differences | Documented behaviors are from swaybar 1.12; `doc/protocols.md` records the exact properties/signals used. |
