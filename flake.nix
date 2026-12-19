{
  description = "i3status-zig — minimal i3bar status generator for swaybar";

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
        i3status-zig = pkgs.zigStdenv.mkDerivation {
          pname = "i3status-zig";
          inherit (self) version;
          src = self;

          nativeBuildInputs = [ pkgs.zig.hook pkgs.pkg-config ];
          buildInputs = [ pkgs.pango pkgs.cairo pkgs.glib pkgs.libxkbcommon ];
          zigBuildFlags = [ "-Doptimize=ReleaseSafe" ];
          zigCheckFlags = [ "-Doptimize=ReleaseSafe" ];

          meta = {
            description = "Minimal i3bar status generator for swaybar";
            license = pkgs.lib.licenses.mit;
            platforms = pkgs.lib.platforms.linux;
            mainProgram = "i3status-zig";
          };
        };
        default = i3status-zig;
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell { packages = [ pkgs.zig pkgs.pkg-config pkgs.pango pkgs.cairo pkgs.glib pkgs.libxkbcommon ]; };
      });
    };
}
