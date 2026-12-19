# Milestones

Each milestone ends with a visible check on the developer machine (NixOS + sway + Syncthing).
Status is updated as milestones complete.

Working rules: every std API is verified against the installed std source or a probe before it
is used; `doc/zig-0.17.md` records the verified patterns, `tools/zig_probe.zig` is runnable with
`zig test tools/zig_probe.zig`; `zig fmt --check` passes on touched files before a commit.
Development uses the fast Debug path (`zig build`, `zig build test`); `nix build .` and
release-mode builds are release checkpoints only (end of M5 / before tagging), not part of the
day-to-day loop.

| Milestone | Deliverable | Acceptance check | Status |
|---|---|---|---|
| M0 | Repository and build pipeline | `zig build test`, `zig build run`, `nix build .` succeed; repo on GitHub | **done** |
| M1 | D-Bus transport | Marshalling round-trip tests pass; a test program connects, authenticates, calls `Hello` and reads its unique name | **done** |
| M2 | Static tray icon | SNI registers and swaybar shows a green icon; left-click opens the web UI; icon survives `swaymsg reload` | **done** |
| M3 | Syncthing state | Icon turns gray when Syncthing is stopped and recovers when restarted; blue/red reflect syncing/errors | **done** |
| M4 | Icon rendering and animation | Crisp icons at several bar heights; animation runs only while syncing | **done** |
| M5 | Polish and packaging | Flags/env/logging complete; home-manager service runs under sway; README up to date | **done** |

## M0 — Repository and build pipeline (done)

* `git init`, GitHub repo `ACrae/zingthingtray` (public, MIT).
* `zig init` scaffold trimmed to a single executable with a test step.
* `flake.nix`: `packages.default` via `zigStdenv`, `devShells.default`, `homeManagerModules.default`
  (systemd user service).
* `doc/` with plan, milestones and protocol notes.
* `doc/zig-0.17.md` and `tools/zig_probe.zig`: verified Zig 0.17 API patterns, traps and a
  hermetic probe (all 8 probe tests pass on 0.17.1).

## M1 — D-Bus transport

Deliverables:

* `src/dbus/wire.zig`: message type/flags, header fields, alignment rules, marshal/demarshal for
  `y b n q i u x d s o g a ( ) v e {}` as used by SNI (`a{sv}`, `a(iiay)`, `(sa(iiay)sv)`, `v`).
* `src/dbus/conn.zig`: parse `unix:path=…` from `DBUS_SESSION_BUS_ADDRESS`, connect, SASL
  `EXTERNAL` with uid, `Hello`, send/receive with framing (poll for readability, read whole
  message), dispatch incoming method calls (`org.freedesktop.DBus.Ping`, `Properties.Get`/
  `GetAll`, `org.freedesktop.DBus.Peer.*`), read `NameOwnerChanged`.

Acceptance: `zig build test` passes wire round-trip tests; a debug invocation prints the
assigned unique name (e.g. `:1.123`); `busctl --user list | grep zingthingtray` shows the name.
Socket/poll/signal patterns come from `doc/zig-0.17.md` and `tools/zig_probe.zig`.

Status: done. `src/dbus/wire.zig` (encoder/decoder for y b n q i u x t d s o g, arrays, structs,
variants, dict entries; 11 tests) and `src/dbus/conn.zig` (address parsing, EXTERNAL auth, Hello,
framing, sync call, RequestName, AddMatch, return/error/signal senders, dispatch with automatic
Peer.Ping and Peer.GetMachineId; 3 tests). `zingthingtray --dbus-test` connects, owns
`org.zingthingtray.Debug`, prints its unique name and dispatches until SIGINT/SIGTERM; verified
live with `busctl --user list`, `busctl --user call … Peer Ping`, an unknown-method call and
SIGTERM (`bye`, exit 0).

## M2 — Static tray icon

Deliverables:

* `src/tray.zig`: own `org.kde.StatusNotifierItem-<pid>-1`, object path `/StatusNotifierItem`,
  register via `org.kde.StatusNotifierWatcher.RegisterStatusNotifierItem`; properties for v1
  (`Category=SystemServices`, `Id`, `Title`, `Status`, `IconName=""`, `IconPixmap`,
  `AttentionIconPixmap`, `ItemIsMenu=false`, `Menu="/NO_DBUSMENU"`); methods `Activate`,
  `SecondaryActivate`, `ContextMenu`, `Scroll`; signals `NewIcon`, `NewStatus`, `NewTitle`.
* Re-registration on `NameOwnerChanged` of the watcher.
* `src/icon.zig` placeholder: a solid circle pixmap in one color, several sizes.
* Click handling: `Activate` → `xdg-open <gui url>`.

Acceptance: icon visible in swaybar; left-click opens `http://127.0.0.1:8384` in the browser;
after `swaymsg bar mode toggle`/`swaymsg reload` the icon reappears.

Status: done. `src/icon.zig` renders an anti-aliased premultiplied ARGB32 Syncthing-style mark
(48% radius disc, inner ring, four nodes, three spokes, subtle vertical gradient) at
16/22/24/32/48/64 px for the four state colors, with a spinner bubble for syncing and an
exclamation bubble for error (rendered at frame 0 for now). `src/tray.zig` owns
`org.kde.StatusNotifierItem-<pid>-1`, answers
`Properties.Get`/`GetAll` for the SNI properties (Category, Id, Title, Status, IconName,
IconPixmap, AttentionIconName, AttentionIconPixmap, OverlayIconName, IconThemePath, ItemIsMenu,
Menu, WindowId), handles `Activate`/`SecondaryActivate`/`ContextMenu`/`Scroll`, registers with
`org.kde.StatusNotifierWatcher`, and re-registers on `NameOwnerChanged` when the watcher appears
again. Prefers the KDE watcher; when it is absent, falls back to the freedesktop protocol
(`org.freedesktop.StatusNotifierWatcher`, service name `org.freedesktop.StatusNotifierItem-<pid>-1`,
`org.freedesktop.StatusNotifierItem` interface for properties and `NewIcon`); watcher ownership
changes are debounced (200 ms) so a host publishing both watchers (swaybar creates the
freedesktop one first) is registered only once, and switching protocol releases the old service
name. Verified live: swaybar made the 8 property `Get` calls and subscribed to NewIcon/
NewAttentionIcon/NewStatus; a screenshot of the top bar showed the green icon; `Activate`
launched `xdg-open http://127.0.0.1:8384`; `swaymsg reload` restarted swaybar and the tray
re-registered automatically.

## M3 — Syncthing state

Deliverables:

* `src/config.zig`: flags/env/discovery of address, API key, tls and cert.
* `src/syncthing.zig`: HTTP client with `X-API-Key`, `GET /rest/noauth/health` (reachability),
  bootstrap: `/rest/config/folders` (id, label, path, paused, type), `/rest/db/status?folder=`
  (state, needBytes, errors, pullErrors, watchError), `/rest/system/connections` (connected
  devices); then `GET /rest/events?since=<id>&timeout=<t>&types=…` long-poll handling
  `StateChanged`, `FolderSummary`, `FolderErrors`, `ConfigSaved`, `StartupComplete`,
  `DeviceConnected`, `DeviceDisconnected`. Backoff on failure.
* `src/state.zig`: `Api` health + `[]Folder` → aggregated icon state per the priority in
  `plan.md`; `State` is the single shared structure both threads use.
* HTTPS: add `https-cert.pem` to the CA bundle when the GUI uses TLS. Probe-verified recipe:
  set `client.now` before adding the cert (otherwise the first TLS request replaces the CA
  bundle with a system rescan), verify the hostname against the certificate's SAN (use
  `connectTcpOptions(.{ .proxied_host = cert_hostname })` when the GUI address is `127.0.0.1`
  but the cert is issued for the machine hostname). Details in `doc/zig-0.17.md`.

Acceptance: `systemctl --user stop syncthing` (or kill) turns the icon gray within the timeout;
restarting turns it back; adding a file in a shared folder turns it blue during sync and back
afterwards; a folder with a scan/pull error turns it red.

Status: done. `src/config.zig` implements flag/env/discovery precedence for `--config`,
`--address`, `--api-key`, `--timeout` and `ZINGTHINGTRAY_*`/`SYNCTHING_HOME`/`HOME`, with a
minimal `<gui>` scan of Syncthing's config.xml (address, apikey, tls attribute; wildcard bind
addresses mapped to 127.0.0.1; `https-cert.pem` located next to the config). `src/state.zig`
holds `ApiState`, `FolderSyncState`, `Folder`, `State.iconState()` (offline > error > syncing >
ok) and the mutex-guarded `Shared` snapshot used by both threads. `src/syncthing.zig` runs on a
detached poller thread: health check, latest event id, bootstrap of folders/db-status/connections,
then `/rest/events` long-poll (types filter), refetching and publishing the snapshot on events and
on config/startup/device events; failures publish offline and retry with 1 s → 30 s backoff.
HTTPS uses `client.now` + addCertsFromFilePath + `connectTcpOptions(.proxied_host = cert CN)`.
`src/main.zig` loads config, starts the poller and applies `shared.readIconState()` to the tray on
its 250 ms poll tick (D-Bus writes stay single-threaded).
Verified live: real Syncthing gives `syncthing state: ok` and a green icon; stopping it logs
offline/ConnectionRefused and the icon turns gray; a fake REST server drove ok → syncing → error →
ok → offline → ok with matching green/blue/red/gray icon pixels and reconnect with backoff.
Tests: 35/35 (config, state, syncthing parsing, plus earlier suites).

## M4 — Icon rendering and animation

Deliverables:

* `src/icon.zig`: anti-aliased renderer (ring, nodes, spokes glyph with state emblems),
  sizes 16/22/24/32/48/64, state colors. (Drawn in M2; previewed at 48 px and in the bar.)
* Animation: frame index advanced by a timer on the D-Bus thread only while state is syncing;
  each frame re-renders the syncing spinner (`frame` parameter of `icon.renderIcon`) and emits
  `NewIcon`; rate ~2–3 fps.

Acceptance: icon is crisp at 1× and 2× outputs; animation starts when a folder starts syncing
and stops at idle; CPU usage idle (<1 %) and while animating stays negligible.

Status: done. `src/tray.zig` keeps a spinner `frame` (0..11), resets it on state changes and
advances it only while `state == .syncing`; each advance emits `NewIcon` when registered.
`src/main.zig` schedules the D-Bus poll tick around `tray.sync_frame_interval_ms` (400 ms,
≈2.5 fps) while syncing and uses a relaxed 250 ms tick otherwise, so the animation timer lives
on the D-Bus thread and stops at idle. The wire encoder gained a raw `.bytes` value (`ay`) so
pixmap data is encoded without one `Value` per pixel. Verified live with the fake REST server in
syncing state: two screenshots 220 ms apart differ only in the spinner region, `NewIcon` signals
arrive at ~2.5–3/s (6 in 2 s), and in idle state two screenshots are pixel-identical with zero
`NewIcon` signals. CPU: 0 ticks over 5 s against real Syncthing idle; ~1.5% of one core in
Debug while animating. Tests: 36/36.

## M5 — Polish and packaging

Deliverables:

* Flags/env/logging as specified in `plan.md`; `--help`, `--version`.
* Graceful shutdown on SIGTERM/SIGINT (used by the systemd user service).
* home-manager module verified; README documents NixOS, home-manager and plain systemd usage.
* GitHub Actions workflow: `zig build test` and `nix build` (optional).

Acceptance: `nix build` clean; `systemctl --user start zingthingtray` shows the icon; README
matches actual flags.

Status: done. `--help`/`-h` and `--version` print usage/version and exit 0; configuration errors
print a single `error: configuration error: ... (try --help)` line and exit 2. `--log-level` /
`ZINGTHINGTRAY_LOG` (err, warn, info, debug; default warn) sets a runtime filter through
`std_options.logFn` and an atomic level variable. SIGINT/SIGTERM handlers are installed before
configuration/connection and the tray logs "shutting down" and exits 0. The home-manager module
evaluates with `lib.evalModules` to the expected `systemd.user.services.zingthingtray` unit
(`ExecStart` includes `extraArgs`, `Restart=on-failure`, `WantedBy=graphical-session.target`);
fixed `pkgs.system` to `pkgs.stdenv.hostPlatform.system`. The release checkpoint `nix build .`
succeeded and the packaged binary ran as a transient systemd user service (`systemd-run --user`):
active, registered with `org.kde.StatusNotifierWatcher`, info logs in the journal, green icon in
the swaybar, and `systemctl --user stop` reported `Result=success` / status 0 with no process
left. README rewritten for the real flags, environment variables, Nix/home-manager/plain
systemd usage and build instructions. GitHub Actions CI was optional and not added (it was not
part of the chosen scope).

## Deferred work / TODO

(none currently. The freedesktop watcher fallback is implemented in `src/tray.zig`: KDE watcher
preferred, `org.freedesktop.StatusNotifierWatcher` fallback, 200 ms debounce on watcher ownership
changes, release of the old service name when switching protocol.)
