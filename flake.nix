{
  description = "zingthingtray — minimal Syncthing status icon for the system tray, in Zig";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      # Keep in sync with build.zig.zon (nixpkgs has no ZON parser).
      version = "0.1.2";

      packages = forAllSystems (pkgs: rec {
        zingthingtray = pkgs.zigStdenv.mkDerivation {
          pname = "zingthingtray";
          inherit (self) version;
          src = self;

          nativeBuildInputs = [ pkgs.zig.hook ];
          zigBuildFlags = [ "-Doptimize=ReleaseSafe" ];
          zigCheckFlags = [ "-Doptimize=ReleaseSafe" ];

          meta = {
            description = "Minimal Syncthing status icon for the system tray";
            license = pkgs.lib.licenses.mit;
            platforms = pkgs.lib.platforms.linux;
            mainProgram = "zingthingtray";
          };
        };
        default = zingthingtray;
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell { packages = [ pkgs.zig ]; };
      });

      # home-manager module: `imports = [ zingthingtray.homeManagerModules.default ];`
      # then enable with `services.zingthingtray.enable = true;` (user service,
      # started with the graphical session, e.g. by sway).
      homeManagerModules.default = { config, lib, pkgs, ... }:
        let
          cfg = config.services.zingthingtray;
        in
        {
          options.services.zingthingtray = {
            enable = lib.mkEnableOption "zingthingtray, a Syncthing tray icon";
            package = lib.mkOption {
              type = lib.types.package;
              default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
              description = "Package to use.";
            };
            extraArgs = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = "Extra command-line arguments.";
            };
          };
          config = lib.mkIf cfg.enable {
            systemd.user.services.zingthingtray = {
              Unit = {
                Description = "Syncthing tray icon";
                After = [ "graphical-session.target" ];
                PartOf = [ "graphical-session.target" ];
              };
              Service = {
                ExecStart = lib.concatStringsSep " " ([ "${cfg.package}/bin/zingthingtray" ] ++ cfg.extraArgs);
                Restart = "on-failure";
                RestartSec = 3;
              };
              Install.WantedBy = [ "graphical-session.target" ];
            };
          };
        };
    };
}
