{
  description = "Taskwarrior external task aggregators";

  inputs = {
    nixpkgs.url     = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    zig2nix.url     = "github:Cloudef/zig2nix";
  };

  outputs = { self, nixpkgs, flake-utils, zig2nix, ... }:
    flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs   = import nixpkgs { inherit system; };

        # Try zig2nix first; fall back to pkgs.zig_0_16 if 0.16.0 is not yet exposed.
        zigEnv = zig2nix.outputs.zigEnv.${system};
        zig    = if (zigEnv.zig ? "0.16.0")
                 then zigEnv.zig."0.16.0"
                 else pkgs.zig_0_16;

        adapters = [ "tw-gh" "tw-mstodo" "tw-outlook-cal" "tw-reminders" "tw-ninja" ];

        mkAdapter = name: pkgs.stdenv.mkDerivation {
          pname   = name;
          version = "0.1.0";
          src     = ./.;
          nativeBuildInputs = [
            (if (zigEnv.zig ? "0.16.0") then zig.hook else pkgs.zig_0_16.hook)
            pkgs.git
          ];
          zigBuildFlags = [ "-Dtool=${name}" ];
          # Zig needs a writable global cache dir during the build
          preBuild = ''
            export ZIG_GLOBAL_CACHE_DIR=$(mktemp -d)
          '';
          doCheck = true;
          checkPhase = ''
            $out/bin/${name} --help > /dev/null
          '';
          meta = {
            description = "Taskwarrior adapter: ${name}";
            homepage    = "https://github.com/tsunaminoai/task-aggregator";
            license     = pkgs.lib.licenses.mit;
            maintainers = [ { github = "tsunaminoai"; name = "Ben Craton"; } ];
            platforms   = if name == "tw-reminders"
                          then pkgs.lib.platforms.darwin
                          else pkgs.lib.platforms.unix;
          };
        };
      in {
        packages = builtins.listToAttrs
          (map (n: { name = n; value = mkAdapter n; }) adapters)
          // {
            default = pkgs.symlinkJoin {
              name  = "tw-aggregators";
              paths = map mkAdapter adapters;
            };
          };

        devShells.default = pkgs.mkShell {
          packages = [
            zig
            pkgs.zls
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

        checks = builtins.listToAttrs
          (map (n: { name = n; value = mkAdapter n; }) adapters);
      });
}
