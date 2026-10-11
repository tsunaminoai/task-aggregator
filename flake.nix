{
  description = "Taskwarrior external task aggregators";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    zig2nix.url = "github:Cloudef/zig2nix";
  };

  outputs = {
    self,
    nixpkgs,
    flake-utils,
    zig2nix,
    ...
  }:
    flake-utils.lib.eachDefaultSystem (system: let
      pkgs = import nixpkgs {inherit system;};

      # zig2nix exposes packages as flat names: zig-0_16_0, zls-0_16_0, etc.
      zig = zig2nix.packages.${system}."zig-0_16_0";
      zls = zig2nix.packages.${system}."zls-0_16_0";

      adapters = [
        "tw-gh"
        "tw-mstodo"
        "tw-outlook-cal"
        "tw-ninja"
        # "tw-reminders"
      ];

      mkAdapter = name:
        pkgs.stdenv.mkDerivation {
          pname = name;
          version = "0.1.0";
          src = ./.;
          nativeBuildInputs = [zig.hook pkgs.git];
          zigBuildFlags = ["-Dtool=${name}"];
          # Zig needs a writable global cache dir during the Nix sandbox build
          preBuild = ''
            export ZIG_GLOBAL_CACHE_DIR=$(mktemp -d)
          '';
          doCheck = true;
          installPhase = ''
            cp -r zig-out/* $out/
          '';
          checkPhase = ''
            $out/bin/${name} --help > /dev/null
          '';
          meta = {
            description = "Taskwarrior adapter: ${name}";
            homepage = "https://github.com/tsunaminoai/task-aggregator";
            license = pkgs.lib.licenses.mit;
            maintainers = [
              {
                github = "tsunaminoai";
                name = "Ben Craton";
              }
            ];
            platforms =
              if name == "tw-reminders"
              then pkgs.lib.platforms.darwin
              else pkgs.lib.platforms.unix;
          };
        };
    in {
      packages =
        builtins.listToAttrs
        (map (n: {
            name = n;
            value = mkAdapter n;
          })
          adapters)
        // {
          default = pkgs.symlinkJoin {
            name = "tw-aggregators";
            paths = map mkAdapter adapters;
          };
        };

      devShells.default = pkgs.mkShell {
        packages = [
          zig
          zls
          pkgs.taskwarrior3
          pkgs.jq
          pkgs.gh
          pkgs.nixpkgs-fmt
        ];
        shellHook = ''
          echo "task-aggregator dev shell (zig $(zig version))"
          echo "Run: zig build -Dtool=tw-gh && ./zig-out/bin/tw-gh --help"
        '';
      };

      checks = let
        # tw-reminders is Darwin-only; exclude it from checks on Linux to
        # prevent `nix flake check` from refusing to evaluate it.
        checkAdapters =
          if pkgs.stdenv.isDarwin
          then adapters
          else builtins.filter (n: n != "tw-reminders") adapters;
      in
        builtins.listToAttrs
        (map (n: {
            name = n;
            value = mkAdapter n;
          })
          checkAdapters);
    });
}
