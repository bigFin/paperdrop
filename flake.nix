# SPDX-License-Identifier: GPL-3.0-only
{
  description = "Standalone MilkDrop visualizer for Wayland";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    zig2nix = {
      url = "github:Cloudef/zig2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    alejandra = {
      url = "github:kamadorueda/alejandra/4.0.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = {
    zig2nix,
    alejandra,
    ...
  }: let
    flake-utils = zig2nix.inputs.flake-utils;
  in
    flake-utils.lib.eachSystem ["x86_64-linux" "aarch64-linux"] (system: let
      env = zig2nix.outputs.zig-env.${system} {
        zig = zig2nix.outputs.packages.${system}.zig-0_15_2;
      };
      pkgs = env.pkgs;

      projectm = pkgs.libprojectm.overrideAttrs (old: {
        patches = (old.patches or []) ++ [./patches/projectm-4.1.8-time-scale.patch];
      });

      # Deps that need to be present when we run 'zig build'
      zigBuildDeps = with env.pkgs; [
        pkg-config
        pipewire.dev
        wayland-protocols
        wayland-scanner
      ];

      runtimeDeps = with pkgs; [
        wayland
        libglvnd
        libpng
        projectm
      ];
      appDeps = zigBuildDeps ++ runtimeDeps;
    in
      with env.pkgs.lib; rec {
        # Produces clean binaries meant to be ship'd outside of nix
        # nix build .#foreign
        packages.foreign = env.package {
          src = cleanSource ./.;

          # Packages required for compiling
          nativeBuildInputs = zigBuildDeps;

          # Packages required for linking
          buildInputs = runtimeDeps;
          disallowedRequisites = [pkgs.pipewire pkgs.pipewire.dev];

          # We're linking against stuff like libwayland-client.so so we need the system
          # libc
          zigPreferMusl = false;
          doCheck = true;
          checkPhase = ''
            runHook preCheck
            export LD_LIBRARY_PATH=${makeLibraryPath runtimeDeps}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
            zig build test --summary all -Dtarget=${system}-gnu \
              -Ddynamic-linker=${pkgs.stdenv.cc.bintools.dynamicLinker} || exit 1
            runHook postCheck
          '';
          meta.license = licenses.gpl3Only;
          postInstall = ''
            install -Dm644 -t "$out/share/paperdrop/presets" presets/*.milk
            install -Dm644 ${./LICENSE} "$out/share/licenses/paperdrop/LICENSE"
          '';
        };

        # nix build .
        packages.default = packages.foreign.override (attrs: {
          nativeBuildInputs = attrs.nativeBuildInputs;

          # Libraries required for runtime
          # These packages will be added to the LD_LIBRARY_PATH
          zigWrapperLibs = attrs.buildInputs or [];
        });

        # Use the same pinned Nix dependencies even with an empty user Zig cache.
        apps.build = env.app appDeps ''
          export ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-cache/global-${builtins.substring 0 12 (builtins.hashString "sha256" packages.default.postConfigure)}"
          mkdir -p "$ZIG_GLOBAL_CACHE_DIR"
          if [ ! -e "$ZIG_GLOBAL_CACHE_DIR/p" ]; then
            ${packages.default.postConfigure}
          fi
          zig build "$@"
        '';

        # nix run .#zig2nix
        apps.zig2nix = env.app zigBuildDeps "zig2nix \"$@\"";

        # nix run .#format
        apps.format =
          env.app [
            alejandra.defaultPackage.${system}
          ] ''
            alejandra ./flake.nix
            zig fmt .
          '';

        # nix develop
        devShells.default = env.mkShell {
          # Packages required for compiling, linking and running
          # Libraries added here will be automatically added to the LD_LIBRARY_PATH and PKG_CONFIG_PATH
          nativeBuildInputs =
            []
            ++ packages.default.nativeBuildInputs
            ++ packages.default.buildInputs
            ++ packages.default.zigWrapperLibs;
        };

        checks.unit-tests = packages.default;
        checks.nix-format =
          pkgs.runCommand "nix-format" {
            nativeBuildInputs = [
              alejandra.defaultPackage.${system}
            ];
          } ''
            mkdir -p $out
            ${pkgs.lib.getExe alejandra.defaultPackage.${system}} --check ${./flake.nix}
          '';
        checks.zig-format =
          pkgs.runCommand "zig-format" {
            nativeBuildInputs = [
              env.zig
            ];
          } ''
            mkdir -p $out
            ${pkgs.lib.getExe env.zig} fmt --check ${./.}
          '';
      });
}
