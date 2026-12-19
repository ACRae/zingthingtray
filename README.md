# zingthingtray

A minimal [Syncthing](https://syncthing.net) status icon for the system tray, written in pure
Zig with no C dependencies. A simpler, faster replacement for
[syncthingtray](https://github.com/Martch/syncthingtray): it does one thing — show the state of
Syncthing and its shared folders in your tray.

It targets the `StatusNotifierItem` D-Bus protocol (`org.kde.StatusNotifierWatcher`, with a
fallback to `org.freedesktop.StatusNotifierWatcher`), which swaybar, waybar and most modern
trays support. It is developed and tested on NixOS + sway.

## Features

* One tray icon with the Syncthing mark, tinted by state:
  * **green** — in sync;
  * **blue, with a rotating spinner** — at least one folder is scanning or syncing;
  * **yellow, with a `(!)` badge** — at least one folder has issues (out of sync or reporting
    errors), shown in the same corner badge position as the spinner;
  * **red, with an exclamation badge** — Syncthing's REST API is reachable but returns an error
    (rejected key, HTTP error, malformed response);
  * **gray** — Syncthing's REST API is unreachable.

  Priority: gray (offline) > red (API error) > blue (syncing) > yellow (folder issues) > green
  (ok). Syncing therefore wins over folder issues while a sync is running.
* Left-click (`Activate`) opens the Syncthing web UI through the XDG desktop portal
  (`org.freedesktop.portal.OpenURI.OpenURI`), falling back to `xdg-open` when no portal is
  available; other buttons are no-ops.
* Push-style updates through Syncthing's `/rest/events` long-poll; no periodic polling.
* Zero configuration: the REST address, API key and TLS certificate are discovered from
  Syncthing's `config.xml`; flags and environment variables override.
* HTTPS GUIs are supported by trusting Syncthing's own `https-cert.pem`.
* Static binary, no icon themes, no asset files: icons are drawn procedurally.

## Usage

```sh
zingthingtray                 # run the tray icon (logs warnings/errors only)
zingthingtray --log-level info
zingthingtray --help
zingthingtray --version
```

Configuration precedence is flags > environment > discovered values > defaults.

| Flag | Environment | Discovered | Default |
|---|---|---|---|
| `--config PATH` | `ZINGTHINGTRAY_CONFIG` | `$SYNCTHING_HOME/config.xml`, `~/.config/syncthing/config.xml`, `~/.local/state/syncthing/config.xml` | — |
| `--address URL` | `ZINGTHINGTRAY_ADDRESS` | `<gui><address>` (+ `tls` scheme, wildcard bind mapped to 127.0.0.1) | `http://127.0.0.1:8384` |
| `--api-key KEY` | `ZINGTHINGTRAY_API_KEY` | `<gui><apikey>` | — |
| `--timeout SEC` | `ZINGTHINGTRAY_TIMEOUT` | — | `60` (1..3600) |
| `--log-level LEVEL` | `ZINGTHINGTRAY_LOG` | — | `warn` (`err`, `warn`, `info`, `debug`) |

For HTTPS addresses the TLS certificate is `https-cert.pem` next to the config file.

## Installation

### Nix / flake

```sh
nix build .            # result/bin/zingthingtray
nix run .
```

As a home-manager module (runs as a systemd user service with the graphical session):

```nix
{
  inputs.zingthingtray.url = "github:ACRae/zingthingtray";

  # in your home configuration:
  imports = [ inputs.zingthingtray.homeManagerModules.default ];
  services.zingthingtray.enable = true;
  # optional: services.zingthingtray.extraArgs = [ "--log-level" "info" ];
}
```

### Plain systemd user service

```ini
# ~/.config/systemd/user/zingthingtray.service
[Unit]
Description=Syncthing tray icon
After=graphical-session.target
PartOf=graphical-session.target

[Service]
ExecStart=%h/.nix-profile/bin/zingthingtray --log-level info
Restart=on-failure
RestartSec=3

[Install]
WantedBy=graphical-session.target
```

```sh
systemctl --user daemon-reload
systemctl --user enable --now zingthingtray.service
```

If your sway setup starts the user manager before `graphical-session.target` is reached, start
the unit after sway is up (for example `exec systemctl --user start zingthingtray.service` in the
sway config) or launch `zingthingtray` directly from the sway config.

### From source

Requires Zig 0.17.1.

```sh
zig build                          # Debug build (fast development loop)
zig build -Doptimize=ReleaseSafe   # release build
zig-out/bin/zingthingtray
zig build test --summary all       # unit tests
zig test tools/zig_probe.zig       # Zig 0.17 std API probe
```

## Development

`doc/` is the source of truth: [doc/plan.md](doc/plan.md) (goals, decisions, architecture),
[doc/milestones.md](doc/milestones.md) (roadmap and status), [doc/protocols.md](doc/protocols.md)
(swaybar, D-Bus/SNI and Syncthing REST notes) and [doc/zig-0.17.md](doc/zig-0.17.md) (verified
Zig 0.17 patterns and traps). [AGENTS.md](AGENTS.md) has the working rules and commands.

## License

MIT — see [LICENSE](LICENSE). The icon is drawn procedurally and is not copied from
syncthingtray (GPL-2.0) or the Syncthing logo (MPL-2.0).
