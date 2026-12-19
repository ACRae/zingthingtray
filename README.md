# zingthingtray

A minimal [Syncthing](https://syncthing.net) status icon for the system tray, written in pure
Zig with no C dependencies. A simpler, faster replacement for
[syncthingtray](https://github.com/Martch/syncthingtray): it does one thing — show the state of
Syncthing and its shared folders in your tray.

It targets the `org.kde.StatusNotifierItem` D-Bus protocol, which swaybar, waybar and most
modern trays support. It is developed and tested on NixOS + sway.

## Features (planned for v1)

* One tray icon: green = in sync, blue (animated) = syncing, red = error, gray = Syncthing
  unreachable.
* Left-click opens the Syncthing web UI.
* Push-style updates via Syncthing's events long-poll; no polling.
* Zero configuration: address and API key are discovered from Syncthing's own config
  (`~/.config/syncthing/config.xml` or `~/.local/state/syncthing/config.xml`); flags and
  environment variables override.
* HTTPS GUIs supported by trusting Syncthing's own certificate.
* Static binary, no icon themes, no asset files — icons are drawn procedurally.

## Status

Early development — see [doc/milestones.md](doc/milestones.md) for the roadmap and progress,
[doc/plan.md](doc/plan.md) for goals and design decisions, and
[doc/protocols.md](doc/protocols.md) for the protocol notes this project is built on.

## Build

Requires Zig 0.17.1.

```sh
zig build -Doptimize=ReleaseSafe
zig-out/bin/zingthingtray
zig build test                     # unit tests
zig test tools/zig_probe.zig      # Zig 0.17 API probe
```

Or with Nix:

```sh
nix build .        # or: nix run .
```

## Development

Zig 0.17 moved I/O, allocators, sync primitives and the build system; most online Zig examples
predate that. Before using a std API, check the installed std source (`zig env`) or a probe.
[doc/zig-0.17.md](doc/zig-0.17.md) lists the verified patterns and traps for this project.

## License

MIT — see [LICENSE](LICENSE).
