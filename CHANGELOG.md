# Changelog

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
