# Protocol and API notes

Facts gathered while planning, kept here so they do not have to be rediscovered. Sources:
sway 1.12 `swaybar/tray/item.c`, Syncthing 2.2.0 on this machine, Zig 0.17.1 std.

## swaybar tray behavior (sway 1.12)

* Implements the `org.kde.StatusNotifierWatcher` host side; items register by passing their bus
  name (optionally `name/path`) to `RegisterStatusNotifierItem`. Items registered without a path
  get interface `org.freedesktop.StatusNotifierItem`, path `/StatusNotifierItem`; with a path
  they get interface `org.kde.StatusNotifierItem`.
* On registration it calls `org.freedesktop.DBus.Properties.Get` for each of: `Status` (`s`),
  `IconName` (`s`), `IconPixmap` (pixmap), `AttentionIconName` (`s`), `AttentionIconPixmap`
  (pixmap), `ItemIsMenu` (`b`), `Menu` (`o`), and for `org.kde.StatusNotifierItem` also
  `IconThemePath` (`s`). `IconThemePath` may be missing (logged at debug level only).
* Ignored: `Category`, `Id`, `Title`, `WindowId`, `OverlayIconName`, `OverlayIconPixmap`,
  `AttentionMovieName`, `ToolTip`. There is no tooltip rendering and no dbusmenu client.
* Pixmap properties have type `a(iiay)`: array of `(width, height, bytes)`. Only square entries
  are kept; pixels are ARGB32 in **network byte order** (big-endian u32), converted to host order
  by swaybar. swaybar chooses the entry whose size is closest to `bar height − 2·tray_padding`
  and scales with cairo.
* `IconName` is looked up in icon theme directories (XDG data dirs, `~/.icons`,
  `/usr/share/icons`, `/usr/share/pixmaps`) plus `IconThemePath`; NixOS has no `/usr/share`.
* `Status`: `Passive` hides the icon; `NeedsAttention` switches to the attention icon/name.
* Subscribes to signals `NewIcon`, `NewAttentionIcon`, `NewStatus` on the item; `NewIcon`
  triggers re-fetching `IconName`, `IconPixmap` (and `IconThemePath`).
* Click bindings (defaults, overridable by the user's bar config `tray_bindings`): button 1 →
  `Activate`, 2 → `SecondaryActivate`, 3 → `ContextMenu`, 4/5 → `ScrollUp`/`ScrollDown`,
  others no-op. If `ItemIsMenu` is true, `Activate` is turned into `ContextMenu`. Methods are
  called with `ii` (x, y); `Scroll` with `is` (delta, orientation).
* An item is drawn only once `Status` and a matching icon are available.

## D-Bus subset we implement

* Transport: unix socket from `DBUS_SESSION_BUS_ADDRESS` (`unix:path=…`, possibly
  `unix:abstract=…` or with `,guid=…`). Authentication: send `\0` then `AUTH EXTERNAL <hex uid>`
  framing; on `OK <guid>` send `BEGIN`. Messages are little-endian with a 16-byte header:
  endianness, type, flags, version, body length, serial, header fields array
  (`a(yv)`: PATH=1, INTERFACE=2, MEMBER=3, ERROR_NAME=4, REPLY_SERIAL=5, DESTINATION=6,
  SENDER=7, SIGNATURE=8, UNIX_FDS=9), 8-byte alignment for the body.
* Types used: primitives `y b n q i u x d s o g`, arrays `a`, structs `()`, variant `v`,
  dict entries `{}`, dictionary `a{sv}` (signature `a{sv}`). Strings are NUL-terminated, arrays of
  fixed-size elements require 4-byte length alignment; `a(y)` has 1-byte element alignment.
* Bus operations: `Hello` → unique name; `RequestName`; `AddMatch`; monitor
  `org.freedesktop.DBus.NameOwnerChanged` (args `sss`) for the watcher; reply errors with
  `org.freedesktop.DBus.Error.UnknownMethod/UnknownProperty/InvalidArgs`.
* Items must answer `org.freedesktop.DBus.Peer.Ping`/`GetMachineId` and `Properties.GetAll`
  reasonably; swaybar only uses `Get`.
* `org.freedesktop.DBus` at `/org/freedesktop/DBus` is the reserved bus-driver name fixed by the
  D-Bus specification (dbus-daemon, dbus-broker and sd-bus all use it); there is no alternative
  name to detect. A socket that is not a message bus fails Hello, and the connection's SASL
  handshake is bounded by a 5 s timeout so a silent socket cannot hang startup.
* The tray host protocol namespace varies. `src/tray.zig` prefers
  `org.kde.StatusNotifierWatcher` and falls back to `org.freedesktop.StatusNotifierWatcher` when
  the KDE watcher is absent: the fallback owns `org.freedesktop.StatusNotifierItem-<pid>-1`,
  registers with the freedesktop watcher, answers `org.freedesktop.StatusNotifierItem`
  properties/methods (both interface names are accepted on the object) and emits `NewIcon` on
  the active item interface. Watcher `NameOwnerChanged` signals are debounced by 200 ms so a host
  that publishes both watchers (swaybar creates the freedesktop one first) is not registered
  twice; migrating to the other protocol releases the old service name with `ReleaseName` so
  the old watcher unregisters the item. Verified on a private bus with fake watchers (fallback
  only, both appearing together, KDE watcher disappearing) and against swaybar.

## StatusNotifierItem surface we expose

* Bus name `org.kde.StatusNotifierItem-<pid>-<id>`, object path `/StatusNotifierItem`, interface
  `org.kde.StatusNotifierItem`.
* Properties: `Category` (`s`, `SystemServices`), `Id`, `Title`, `Status`
  (`Active`/`Passive`/`NeedsAttention`), `IconName` (`s`, empty), `IconPixmap` (`a(iiay)`),
  `AttentionIconName` (`s`, empty), `AttentionIconPixmap` (`a(iiay)`), `OverlayIconName`,
  `OverlayIconPixmap`, `ItemIsMenu` (`b`), `Menu` (`o`, `/NO_DBUSMENU`), `IconThemePath` (`s`),
  `ToolTip` (`(sa(iiay)sv)`), `WindowId` (`i`, 0).
* Methods: `Activate(ii)`, `SecondaryActivate(ii)`, `ContextMenu(ii)`, `Scroll(is)`.
* Signals: `NewIcon`, `NewAttentionIcon`, `NewOverlayIcon`, `NewToolTip`, `NewTitle`,
  `NewIconThemePath`, `NewStatus(s)`.

## Syncthing REST API (v2.2.0)

All `/rest/…` endpoints require the header `X-API-Key`. GUI at `<gui><address>`, TLS per
`<gui tls="true|false">`; the HTTPS certificate is `https-cert.pem` in the config directory.

* `GET /rest/noauth/health` → `{}` when up (no key needed).
* `GET /rest/system/status` → `myID`, `uptime`, `discoveryEnabled`, `connectionServiceStatus`, …
* `GET /rest/system/connections` → `connections{<deviceID>: {connected, paused, address, type,
  isLocal, clientVersion, startedAt, inBytesTotal, outBytesTotal}}`.
* `GET /rest/config/folders` → array of `{id, label, path, type, paused, devices, …}`.
* `GET /rest/config/devices` → array of `{deviceID, name, …}`.
* `GET /rest/db/status?folder=<id>` → `{state, stateChanged, errors, pullErrors, watchError,
  error, invalid, globalBytes, localBytes, needBytes, needItems, needDeletes, globalFiles,
  localFiles, inSyncFiles, receiveOnlyChangedBytes, …}`. Folder states: `idle`, `starting`,
  `scanning`, `scan-waiting`, `sync-preparing`, `syncing`, `sync-waiting`, `error`, `paused`,
  `unshared`, `unknown`.
* `GET /rest/events?since=<id>&limit=<n>&timeout=<s>&types=<Type,…>` long-polls. Returns events
  with `id` (per-process), `globalID`, `time`, `type`, `data`. The filter parameter is `types`;
  `events=` returns an empty body on 2.2.0. Event ids restart with the Syncthing process.
* `since` beyond the newest buffered event id returns `[]` with HTTP 200 (not an error), and ids
  restart with the Syncthing process; a failed long-poll (Syncthing restart) therefore triggers a
  full re-bootstrap that re-reads the latest id. Taking the max id from
  `/rest/events?since=0&timeout=0&types=...` before bootstrapping avoids replaying old events.
* Events of interest: `Starting`, `StartupComplete{myID}`, `ConfigSaved{version, folders,
  devices}`, `StateChanged{folder, from, to}`, `FolderSummary{folder, summary}`,
  `FolderErrors{folder, errors}`, `FolderCompletion{device, folder, completion, needBytes…}`,
  `DeviceConnected{device, clientName, clientVersion}`, `DeviceDisconnected{device}`,
  `LocalIndexUpdated`, `DownloadProgress`.

## Zig 0.17.1 notes

See [zig-0.17.md](zig-0.17.md) for the verified API patterns and traps; the short version:

* Entry point: `pub fn main(init: std.process.Init) !void`; `init.io`, `init.gpa`, `init.arena`,
  `init.minimal.args`, `init.environ_map`.
* `std.net` is removed; use `std.Io.net` (`UnixAddress.init(path).connect(io)` → `Stream`,
  `stream.reader(io, &buf)` / `stream.writer(io, &buf)`, `stream.socket.handle` for `poll`).
* Files are `std.Io.File` (`Io.File.stdout().writerStreaming(io, &buf).interface`).
* `std.http.Client{ .allocator, .io }` + `client.fetch(.{ .location = .{ .url = … }, .method,
  .extra_headers, .response_writer = &allocating.writer })`.
* `std.json.parseFromSlice` (typed structs or `std.json.Value`) in `std/json/static.zig` and
  `std/json/dynamic.zig`.
* `std.posix.poll`, `std.posix.sigaction` exist; `getuid`/`getpid` are in `std.os.linux`;
  environment comes from `init.environ_map`, not `std.posix.getenv`.
* Time and sync primitives live on `std.Io` (`Io.Clock`, `io.sleep`, `Io.Mutex`), not `std.time`
  or `std.Thread`.
* No image decoding in std (`std.Image` does not exist).
* Build: `b.addExecutable(.{ .name, .root_module = b.createModule(.{ .root_source_file,
  .target, .optimize }) })`, `b.addTest(.{ .root_module = … })`; optimize tags are lowercase.
