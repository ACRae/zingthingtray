# AGENTS.md

Instructions for anyone (human or AI) working in this repository.

## Purpose

**zingthingtray** is a minimal Syncthing status icon for the system tray, written in pure Zig.
It replaces syncthingtray for one job: show the state of Syncthing and its shared folders in the
tray, and stay out of the way.

The North Star:

* **Simple**: one tray icon, a few states, no GUI. Left-click opens the Syncthing web UI.
* **Fast and light**: one small static binary, push-style updates (Syncthing events long-poll),
  no polling storms, no icon themes or asset files.
* **No C dependencies**: the D-Bus wire protocol, StatusNotifierItem and the icon renderer are
  plain Zig. `zig build` must work on any Linux box; `nix build` on NixOS.
* **Works out of the box on NixOS + sway**: swaybar's tray (StatusNotifierItem over D-Bus),
  Syncthing 2.x, address/API key discovered from Syncthing's config.

Non-goals for v1: tooltips, menus/windows, per-folder icons, pausing/resuming folders,
notifications, XEmbed/X11 tray protocol (`_NET_SYSTEM_TRAY_S0`). See `doc/plan.md` for the full
list and the decisions behind them.

## Read first

* `doc/plan.md` — goals, environment survey, decisions (D1–D12), architecture, icon states,
  config precedence, risks.
* `doc/milestones.md` — roadmap M0–M5, deliverables and acceptance checks. **Current state:
  v1 complete, M0–M5 done.**
* `doc/protocols.md` — swaybar tray behavior, the D-Bus/SNI subset, Syncthing REST endpoints
  and events.
* `doc/zig-0.17.md` — verified Zig 0.17 patterns, traps, build conventions, references.

## Repository layout

```
src/main.zig        entry point; default mode runs the tray; `--dbus-test` debug mode (M1)
src/dbus/           wire.zig (marshal/demarshal), conn.zig (auth, Hello, dispatch, names)
src/tray.zig        StatusNotifierItem properties, methods, signals, watcher registration
src/config.zig      flags/env + Syncthing config.xml discovery (address, apikey, tls, cert)
src/syncthing.zig   HTTP(S) client, bootstrap, /rest/events long-poll, backoff (poller thread)
src/state.zig       Shared snapshot: Api health + []Folder -> icon state (offline>api_error>sync>issues>ok)
src/icon.zig        procedural pixmap renderer (premultiplied ARGB32), state colors, spinner
build.zig(+.zon)    build; `zig build test` runs unit tests
flake.nix           packages.default (zigStdenv + zig.hook, ReleaseSafe), devShell, home-manager module
tools/zig_probe.zig hermetic Zig 0.17 API probe (`zig test tools/zig_probe.zig`)
doc/                plan, milestones, protocols, Zig 0.17 patterns
```

Keep the file layout in the plan; if a decision changes it, update `doc/plan.md` first.

## Commands

Requires Zig 0.17.1 (same as nixpkgs here).

```sh
zig build                          # Debug build -> zig-out/bin/zingthingtray (development loop)
zig build run                      # build and run
zig build test --summary all       # unit tests (prints cached/ran; use --summary all to see)
zig test tools/zig_probe.zig       # verify Zig 0.17 std APIs used by the project
zig fmt --check src build.zig tools # must pass before committing
```

Use `zig build` (Debug) for everything during development: it uses the self-hosted x86_64 backend
and rebuilds in ~0.3 s (warm cache hits ~20 ms). Do **not** run `nix build .` or release-mode
builds as part of the normal loop — `ReleaseSafe` and any release mode go through LLVM and take
seconds (an empty `main` in `ReleaseSafe` is ~15 s on this machine). `nix build .` is a release
checkpoint only: run it at the end of M5 / before tagging, or when Nix packaging itself changes
(`flake.nix`, `build.zig.zon` paths). Local release builds, when occasionally needed, are
`zig build -Doptimize=ReleaseSafe`.

Nix flakes build from the git tree, so `nix build .` only sees tracked files: `git add` new files
before running it, or you get `FileNotFound` for imports that exist in the working directory.

Git / GitHub:

```sh
git status -sb
git log --oneline
gh repo view ACRae/zingthingtray
git push
```

If plain `git push` fails with a stale nix-store `gh` credential helper, push for this command
only without editing the global config:

```sh
git -c credential.helper= -c 'credential.https://github.com.helper=!gh auth git-credential' push
```

## Zig 0.17 rules (important)

Zig 0.16/0.17 moved I/O into the `std.Io` interface and reshaped many APIs. Most Zig code online
predates that. **Do not write Zig from memory for I/O, allocation, containers, formatting,
threads, or `build.zig`.** Authority order when sources disagree:

1. the installed std source (`zig env` → `.std_dir`),
2. a probe compiled with `zig test`,
3. `doc/zig-0.17.md`,
4. release notes and the guides linked there,
5. memory.

Every std API used in new code is checked in the std source or with a probe first.
Full details and snippets: `doc/zig-0.17.md`. Highlights:

* Entry point: `pub fn main(init: std.process.Init) !void`; pass `init.io` around, use
  `init.gpa` (leak-checked in Debug/ReleaseSafe) for a long-running daemon, `init.arena` for
  one-shot allocations, `init.environ_map.get("NAME")` for the environment. There is no
  `std.posix.getenv`, `argsAlloc`, or `std.time.milliTimestamp`.
* Stdout: `std.Io.File.stdout().writerStreaming(io, &buf)`; take `&fw.interface`, never copy a
  writer/reader value, flush before exit.
* Sockets: `std.Io.net.UnixAddress.init(path).connect(io)` → `Stream`; use
  `stream.reader(io, &buf)` / `stream.writer(io, &buf)`, `stream.socket.handle` for
  `std.posix.poll`. `stream.read(io, &bufs)` takes `[][]u8`.
* Sync/time: `std.Io.Mutex` (`lockUncancelable(io)`, `unlock(io)`), `io.sleep`, `Io.Clock`.
  There is no `std.Thread.Mutex` or `std.Thread.sleep`.
* Processes: `std.process.spawn(io, .{ .argv = … })`, `child.wait(io)`; `Term.success()`.
* HTTP: `std.http.Client{ .allocator, .io }`, `client.fetch(.{ .location, .method,
  .extra_headers, .response_writer = &allocating.writer })`; body goes to a
  `std.Io.Writer.Allocating`; read with `body.written()` / `toOwnedSlice()`.
* TLS with Syncthing's self-signed cert: set `client.now` **before**
  `client.ca_bundle.addCertsFromFilePath(...)` — otherwise the first `https` request replaces the
  CA bundle with a system rescan and drops the custom cert. Hostname verification is enforced
  against the certificate's SAN/CN (Syncthing issues it for the machine hostname, e.g. `nixos`);
  to connect to `127.0.0.1` use `connectTcpOptions(.{ .host = .{.bytes = "127.0.0.1"}, .port,
  .protocol = .tls, .proxied_host = .{.bytes = cert_hostname} })` and pass the connection via
  `client.request(..., .{ .connection = conn })`. Verified against a live
  `openssl s_server` with the real `https-cert.pem`.
* JSON: `std.json.parseFromSlice(T, gpa, text, .{ .ignore_unknown_fields = true })` or
  `std.json.Value`; `Value.object.get(k)` returns `?Value`.
* Containers: `var list: std.ArrayList(T) = .empty;` and pass `gpa` per call; `list.last()` is
  `?T`; `gpa.print`, `std.mem.print`, `gpa.dupeSentinel` replace `allocPrint`, `bufPrint`,
  `dupeZ`.
* Language: `@splat` replaces `**` array repetition; `@backingInt`/`@fromBackingInt` replace
  `@intFromEnum`/`@enumFromInt`; no `errdefer |err|`; `void{}` → `{}`; `std.lang` replaces
  `std.builtin`; optimize tags are lowercase (`.debug`, `.safe`, `.fast`, `.small`);
  `@typeInfo(T).@"struct"` is struct-of-arrays (`field_names`, `field_types`, `field_attrs`).
* Build: `run_cmd.addPassthruArgs()` instead of `b.args`; `build()` runs in a cached configurer
  and only re-runs on `build.zig` or `-D` option changes.
* `zig build test` can replay cached results; a "success" without a test count ran nothing.
  `touch` does not trigger a rebuild (content-hash cache). Use `--summary all` or a fresh
  `--cache-dir` when it matters.
* An unbalanced parenthesis is reported as `error: expected ';' after statement` at the end of
  the line — re-read the expression.
* No image decoding in std (`std.Image` does not exist); icons are drawn procedurally.
* Use `zig fmt` on touched files; it rewrites `@intFromEnum`/`@enumFromInt`.

## Protocol and environment caveats

* Tray host is **swaybar 1.12** (no waybar/swaync). It implements the
  `org.kde.StatusNotifierItem` host side. It reads only `Status`, `IconName`, `IconPixmap`,
  `AttentionIconName`, `AttentionIconPixmap`, `ItemIsMenu`, `Menu`, `IconThemePath`; it
  **ignores `ToolTip`** and has no dbusmenu rendering. Do not rely on tooltips, menus, or
  `IconName` lookups (NixOS has no `/usr/share/icons`): ship `IconPixmap` values at several
  sizes. Details in `doc/protocols.md`.
* Tray watcher: prefer `org.kde.StatusNotifierWatcher`; fall back to
  `org.freedesktop.StatusNotifierWatcher` (freedesktop service name and
  `org.freedesktop.StatusNotifierItem` interface) when KDE is absent. Watcher ownership changes
  are debounced 200 ms and switching protocol releases the old service name (`ReleaseName`);
  signals such as `NewIcon` must be emitted on the active protocol's item interface.
* Syncthing is v2.2.0 at `http://127.0.0.1:8384`, `tls="false"` on this machine, API key in
  `<gui><apikey>` of `~/.config/syncthing/config.xml` (or `~/.local/state/syncthing/config.xml`).
  **Never log or print the API key**; redact it in diagnostics.
* Use `/rest/events?since=<id>&timeout=<s>&types=...` for long-poll. The filter parameter is
  `types`; `events=` returns an empty body on 2.2.0. Event ids restart with the Syncthing
  process. Bootstrap with `/rest/config/folders`, `/rest/db/status?folder=`,
  `/rest/system/connections`.
* Icon state priority: offline (gray, transport unreachable) > API error (red, auth/HTTP/parse/
  health failures) > syncing (blue spinner) > folder issues (yellow `(!)`: out of sync
  `needBytes`/`needTotalItems > 0`, or folder error conditions) > ok (green). Yellow and red
  reuse the spinner's bottom-right bubble position with an exclamation mark. Derive from `Api`
  health + `[]Folder` so per-folder icons can be added later.
* Icons are procedural (`src/icon.zig`), MIT-clean and asset-free. Do not copy icons from
  syncthingtray (GPL-2.0, generated SVG) or the Syncthing logo (MPL-2.0, trademark); see D5 in
  `doc/plan.md`.
* Left-click (`Activate`) opens the Syncthing web UI through the XDG desktop portal
  (`org.freedesktop.portal.OpenURI.OpenURI`, called on our own D-Bus connection), falling back to
  `xdg-open` (resolved from PATH, then `/run/current-system/sw/bin/xdg-open`) when no portal is
  available. The portal runs with the full desktop session environment and resolves the default
  browser itself, avoiding the minimal PATH of systemd user services. Other buttons are no-ops
  in v1. Resolve fallback executables before spawning (failed `std.process.spawn` leaves a
  zombie).

## Working conventions

* Scope: keep v1 small. Do not add features, dependencies, flags or abstractions beyond the
  current milestone without updating `doc/plan.md` and `doc/milestones.md`. No third-party Zig
  dependencies and no C interop unless the plan changes.
* Platform: Linux only (NixOS + sway is the reference). No cross-platform stubs.
* Tests: unit-test pure logic (wire marshalling, state derivation, renderer, config parsing).
  Tests must be hermetic: use `std.testing.io` and `std.testing.allocator`; do not connect to
  the real D-Bus bus, Syncthing, or network in unit tests. `tools/zig_probe.zig` is the place
  for std API probes.
* Security/robustness: never crash on malformed D-Bus messages or bad Syncthing responses; log
  and drop. Treat `since` overflow, Syncthing restarts, and swaybar reloads as normal
  re-bootstrap/re-register paths. Keep the API key out of logs and command-line defaults where
  possible.
* Shutdown: the Syncthing poller runs on a detached thread that may be blocked in a 60 s
  long-poll or a backoff sleep. `runTray` logs "shutting down" and calls `std.process.exit(0)`:
  the tray has no persistent state to flush, and joining the thread would stall exit (and leak
  reports from in-flight HTTP buffers in Debug). Do not turn this into a join without making the
  poller cancellable first.
* Docs: `doc/` is the source of truth. When a decision or behavior changes, update the relevant
  doc in the same change. Write docs in the present tense (describe how things work now; no
  "now/previously" history). Keep README accurate for the current code.
* Version: keep `build.zig.zon`, `flake.nix` (the `version` attr; nixpkgs has no ZON parser),
  and `src/main.zig` `version` in sync.
* Commits: small, themed, imperative subject; each commit builds and passes tests; run
  `zig fmt --check` on touched files before committing; no commented-out code; no reformatting
  of untouched code.
* Definition of done for a change: `zig build`, `zig build test --summary all`, and
  `zig fmt --check` pass; `zig test tools/zig_probe.zig` passes when std APIs were touched;
  docs updated. `nix build .` is not part of day-to-day done — it is checked at release
  checkpoints (end of M5 / before tagging) and when `flake.nix` changes.

## Current status and next step

v1 is complete: M0 (repo/build/docs/probe), M1 (D-Bus transport), M2 (tray icon + procedural
Syncthing-style mark + watcher fallback), M3 (Syncthing state via config/state/poller), M4
(syncing spinner animation) and M5 (help/version, runtime log level, home-manager/systemd
verification, README, release `nix build`) are all done. See `doc/milestones.md` for the
per-milestone evidence. Remaining optional work is releasing (tagging a version) and the
deliberate post-v1 features listed in `doc/plan.md` non-goals. `nix build .` remains a release
checkpoint, not part of the day-to-day Debug loop.
