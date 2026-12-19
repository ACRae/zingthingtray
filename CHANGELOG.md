# Changelog

## 0.2.1 — 2026-12-19

### Changed

* Left-click now opens the Syncthing web UI through the XDG desktop portal
  (`org.freedesktop.portal.OpenURI.OpenURI`), using the existing D-Bus connection. The portal
  runs in the full desktop session environment and resolves the default browser itself, which
  is the NixOS-recommended way for services with an unusual (minimal) `PATH`. `xdg-open`
  remains as a fallback (resolved from `PATH`, then `/run/current-system/sw/bin/xdg-open`), and
  the hand-built desktop `PATH` augmentation was removed.

## 0.2.0 — 2026-12-19

### Added

* New yellow **folder issues** icon state: a yellow disc with a white `(!)` badge in the same
  bottom-right bubble position used by the syncing spinner. It is shown when any folder is out of
  sync (`needBytes > 0` or `needTotalItems > 0`) or reports an error (folder state `error`,
  `errors > 0`, `pullErrors > 0`, `watchError`, error text).

### Changed

* Red is now reserved for Syncthing-level API errors: the API is reachable but authentication,
  an HTTP status, the health check or a malformed response fails. Unreachable stays gray.
* Icon priority is now offline (gray) > API error (red) > syncing (blue spinner) > folder issues
  (yellow `(!)`) > ok (green), so syncing wins over folder issues while a sync is running.
* The poller now also reads `needTotalItems` from `/rest/db/status` and classifies API failures
  separately from transport failures.

## 0.1.2 — 2026-12-19

### Fixed

* Left-click now opens the default browser when running as a systemd user service.
  `xdg-open` and the browser command from the default `.desktop` entry (`Exec=firefox …`) both
  look up executables through `PATH`; the service's minimal `PATH` lacks the NixOS system and
  user profiles, so `xdg-open` gave up with "no method available". The tray now builds a normal
  desktop `PATH` (`/run/wrappers/bin`, Nix/flatpak profile dirs, `/run/current-system/sw/bin`,
  then the inherited `PATH`) and passes it to the `xdg-open` child, and resolves `xdg-open`
  before spawning instead of trying a missing candidate first (which left a zombie child per
  click because `std.process.spawn` does not reap a failed exec).

## 0.1.1 — 2026-12-19

### Fixed

* Left-click (`Activate`) now works when zingthingtray runs as a systemd user service on NixOS:
  systemd's service `PATH` does not include `/run/current-system/sw/bin`, so if `xdg-open` is
  not found on `PATH`, the tray falls back to `/run/current-system/sw/bin/xdg-open`.

## 0.1.0 — 2026-12-19

First release.

### Added

* Minimal Syncthing tray icon for StatusNotifierItem hosts (swaybar/waybar): a procedural
  Syncthing-style mark with green (in sync), blue with spinner (syncing), red with exclamation
  badge (error) and gray (Syncthing unreachable) states; no image assets, no C dependencies.
* KDE tray protocol preferred (`org.kde.StatusNotifierWatcher`) with a
  `org.freedesktop.StatusNotifierWatcher` fallback, debounced watcher ownership changes and
  service-name migration.
* Syncthing REST client: `config.xml` discovery (address, API key, TLS, certificate),
  health check, folder/status/connection bootstrap, `/rest/events` long-poll with exponential
  backoff, HTTPS support trusting Syncthing's own `https-cert.pem`.
* Shared state model deriving the icon state as offline > error > syncing > ok.
* Left-click opens the Syncthing web UI via `xdg-open`.
* CLI: `--help`, `--version`, `--config`, `--address`, `--api-key`, `--timeout`,
  `--log-level`; environment variables (`ZINGTHINGTRAY_*`, `SYNCTHING_HOME`); runtime log
  filter (default `warn`).
* Nix flake with the package (`zigStdenv`), dev shell and a home-manager module for a systemd
  user service.
* Documentation: plan, milestones, protocol notes, verified Zig 0.17 patterns, AGENTS.md;
  hermetic Zig probe under `tools/`.
* 37 unit tests.
