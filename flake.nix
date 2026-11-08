{
  description = "Taskwarrior external task aggregators";

  inputs = {
    zig2nix.url = "github:Cloudef/zig2nix";
    # beads issue tracker (bd); same source as ~/code/nix/nix-flake-final.
    beads.url = "github:gastownhall/beads";
  };

  outputs = {
    self,
    zig2nix,
    beads,
    ...
  }: let
    version = self.shortRev or self.dirtyShortRev or "dev";
    flake-utils = zig2nix.inputs.flake-utils;
  in (
    flake-utils.lib.eachDefaultSystem (system: let
      env = zig2nix.outputs.zig-env.${system} {
        zig = zig2nix.packages.${system}."zig-0_17_0";
      };
      pkgs = env.pkgs;
      lib = pkgs.lib;

      # zig2nix exposes packages as flat names: zig-0_16_0, zls-0_16_0, etc.
      # zls = zig2nix.packages.${system}."zls-0_17_0";
      # zls = pkgs.zls;

      adapters = [
        "tw-gh"
        "tw-mstodo"
        "tw-outlook-cal"
        "tw-ninja"
        # "tw-reminders"
      ];
      zonLock =
        if builtins.readFile ./build.zig.zon2json-lock == ""
        then throw "build.zig.zon2json-lock is empty — regenerate it with `update-zon` inside `nix develop` and commit the result"
        else ./build.zig.zon2json-lock;
      buildSrc = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions [
          ./build.zig
          ./build.zig.zon
          ./build.zig.zon2json-lock
          ./lib
          ./adapters
          ./hooks
          ./nixpkgs
        ];
      };
      mkAdapter = name:
        env.package {
          pname = name;
          inherit version;
          src = buildSrc;
          zigBuildFlags = ["-Doptimize=ReleaseSafe"];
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
          zigBuildZonLock = zonLock;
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
          env.zig
          env.zls
          pkgs.taskwarrior3
          pkgs.jq
          pkgs.gh
          pkgs.nixpkgs-fmt
          beads.packages.${system}.default # bd: issue tracking (.beads/)
          (pkgs.writeShellApplication {
            name = "update-zon";
            text = ''
              ${env.zig2nix}/bin/zon2json build.zig.zon
              ${env.zig2nix}/bin/zon2lock build.zig.zon
              ${env.zig2nix}/bin/zon2nix build.zig.zon
            '';
          })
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
            value = mkAdapter n "Debug";
          })
          checkAdapters);
    })
  );
}
