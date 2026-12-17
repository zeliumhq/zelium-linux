{
  description = "Zelium, a native sidebar-first browser on Helium: its Linux releases for Nix and NixOS";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      # The systems nix/sources.json has a release for: x86_64-linux, and aarch64-linux once a
      # release has arm64 tarballs.
      systems = builtins.attrNames (lib.importJSON ./nix/sources.json).sources;
      forAllSystems = f: lib.genAttrs systems (system: f system nixpkgs.legacyPackages.${system});
    in
    {
      overlays.default = final: prev: {
        zelium = final.callPackage ./nix/package.nix { };
      };

      packages = forAllSystems (
        system: pkgs: {
          zelium = pkgs.callPackage ./nix/package.nix { };
          default = self.packages.${system}.zelium;
        }
      );

      apps = forAllSystems (
        system: pkgs: {
          zelium = {
            type = "app";
            program = lib.getExe self.packages.${system}.zelium;
            meta.description = "Run Zelium";
          };
          default = self.apps.${system}.zelium;
        }
      );

      # scripts/update-flake.sh, which writes nix/sources.json, against hashes that Nix converts.
      checks = forAllSystems (
        system: pkgs: {
          update-flake = pkgs.callPackage ./nix/test-update-flake.nix { };
        }
      );
    };
}
