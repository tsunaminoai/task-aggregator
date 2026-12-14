{
  description = "Taskwarrior external task aggregators";

  inputs = {
    zig2nix.url = "github:Cloudef/zig2nix";
    # beads issue tracker (bd); same source as ~/code/nix/nix-flake-final.
    beads.url = "github:gastownhall/beads";
    # Only used by the hm-module check (evaluates homeModules.default).
    home-manager.url = "github:nix-community/home-manager";
  };

  outputs = {
    self,
    zig2nix,
    beads,
    home-manager,
    ...
  }: let
    version = self.shortRev or self.dirtyShortRev or "dev";
    flake-utils = zig2nix.inputs.flake-utils;
  in
    (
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
            # Point zig2nix at the in-tree zon, not "${src}/build.zig.zon": it
            # calls pathExists on it at eval time, and `nix flake check --no-build`
            # never adds buildSrc to the store, so on an empty store (CI) that
            # read fails with "path '...-source' is not valid".
            zigBuildZon = ./build.zig.zon;
            zigBuildZonLock = zonLock;
          };
      in {
        packages =
          builtins.listToAttrs
          (map
            (n: {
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
            if pkgs.stdenv.hostPlatform.isDarwin
            then adapters
            else builtins.filter (n: n != "tw-reminders") adapters;

          adapterChecks = builtins.listToAttrs (map
            (n: {
              name = n;
              value = mkAdapter n;
            })
            checkAdapters);

          # Unit tests for twsync and each adapter (`zig build test-<name>`).
          # Needs `task` because the ninja emit test looks up existing tasks.
          unitTests = pkgs.stdenv.mkDerivation {
            pname = "task-aggregator-unit-tests";
            inherit version;
            src = buildSrc;
            nativeBuildInputs = [env.zig pkgs.taskwarrior3];
            dontConfigure = true;
            buildPhase = ''
              export HOME=$TMPDIR/home TASKDATA=$TMPDIR/tw-data TASKRC=$TMPDIR/taskrc
              mkdir -p $HOME $TASKDATA
              : > $TASKRC
              export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-global
              zig build test test-tw-gh test-tw-mstodo test-tw-outlook-cal test-tw-ninja test-tw-reminders
            '';
            installPhase = "touch $out";
          };

          # End-to-end Taskwarrior behaviour the adapters depend on, run against a
          # sandbox database with the UDAs from taskrc-snippet.conf. Fixtures match
          # what tw-ninja emits.
          e2eTaskwarriorImport =
            pkgs.runCommand "task-aggregator-e2e-taskwarrior-import"
            {
              nativeBuildInputs = [pkgs.taskwarrior3 pkgs.jq];
            } ''
              export HOME=$TMPDIR/home TASKDATA=$TMPDIR/tw-data TASKRC=$TMPDIR/taskrc
              mkdir -p $HOME $TASKDATA
              cat > $TASKRC <<EOF
              data.location=$TASKDATA
              confirmation=no
              verbose=nothing
              uda.source.type=string
              uda.source_id.type=string
              uda.source_url.type=string
              uda.gh_repo.type=string
              uda.ninja_secs.type=numeric
              uda.client.type=string
              EOF

              fail() { echo "FAIL: $*" >&2; exit 1; }
              get() { task rc.json.array=off source_id:ninja-42 export | jq -rs "$1"; }
              count() { task rc.json.array=off source_id:ninja-42 export | jq -s 'length'; }

              # 1. Create: new task gets a uuid, UDAs and the block annotation.
              echo '{"description":"invoice work","status":"pending","source":"ninja","source_id":"ninja-42","client":"Acme","ninja_secs":3600,"annotations":[{"entry":"20231114T221320Z","description":"ninja: 2023-11-14 22:13 to 2023-11-14 23:13 (1.00h) review"}]}' | task import >/dev/null
              [ "$(count)" = 1 ] || fail "create: expected one task"
              uuid=$(get '.[0].uuid')
              [ -n "$uuid" ] || fail "create: no uuid"
              # Taskwarrior exports numeric UDAs as 3600.000000, so compare floored.
              [ "$(get '.[0].ninja_secs | floor')" = 3600 ] || fail "ninja_secs is not numeric 3600"
              [ "$(get '.[0].client')" = Acme ] || fail "client UDA not set"
              [ "$(get '.[0].annotations | length')" = 1 ] || fail "create: expected one annotation"

              # 2. Re-sync with the user's own note kept alongside the block (merge output).
              echo "{\"uuid\":\"$uuid\",\"description\":\"invoice work\",\"status\":\"pending\",\"source\":\"ninja\",\"source_id\":\"ninja-42\",\"client\":\"Acme\",\"ninja_secs\":3600,\"annotations\":[{\"entry\":\"20230101T000000Z\",\"description\":\"my own note\"},{\"entry\":\"20231114T221320Z\",\"description\":\"ninja: 2023-11-14 22:13 to 2023-11-14 23:13 (1.00h) review\"}]}" | task import >/dev/null
              [ "$(count)" = 1 ] || fail "re-sync created a duplicate task"
              [ "$(get '.[0].annotations | length')" = 2 ] || fail "re-sync: expected user note and block"
              [ "$(get '[.[0].annotations[].description] | index("my own note") != null')" = true ] || fail "user note lost"

              # 3. Same block key with edited text replaces in place, no duplicate annotation.
              echo "{\"uuid\":\"$uuid\",\"description\":\"invoice work\",\"status\":\"pending\",\"source\":\"ninja\",\"source_id\":\"ninja-42\",\"annotations\":[{\"entry\":\"20230101T000000Z\",\"description\":\"my own note\"},{\"entry\":\"20231114T221320Z\",\"description\":\"ninja: edited block\"}]}" | task import >/dev/null
              [ "$(get '.[0].annotations | length')" = 2 ] || fail "edited block duplicated"
              [ "$(get '[.[0].annotations[].description] | index("ninja: edited block") != null')" = true ] || fail "edited block not updated"

              # 3b. Import replaces the WHOLE task: a field the import omits is dropped.
              # importer.emitOver exists because of this (user tags would be wiped).
              task "$uuid" modify +mytag >/dev/null
              echo "{\"uuid\":\"$uuid\",\"description\":\"invoice work\",\"status\":\"pending\",\"source\":\"ninja\",\"source_id\":\"ninja-42\",\"annotations\":[{\"entry\":\"20230101T000000Z\",\"description\":\"my own note\"},{\"entry\":\"20231114T221320Z\",\"description\":\"ninja: edited block\"}]}" | task import >/dev/null
              [ "$(get '(.[0].tags // []) | index("mytag") == null')" = true ] || fail "import kept an omitted field; emitOver may be unnecessary"

              # 3c. source_id lookup finds completed tasks, and importing one with
              # status pending reopens it. Adapters must skip closed matches.
              task "$uuid" done >/dev/null
              [ "$(count)" = 1 ] || fail "completed task not found by source_id"
              [ "$(get '.[0].status')" = completed ] || fail "expected completed"
              echo "{\"uuid\":\"$uuid\",\"description\":\"invoice work\",\"status\":\"pending\",\"source\":\"ninja\",\"source_id\":\"ninja-42\"}" | task import >/dev/null
              [ "$(get '.[0].status')" = pending ] || fail "pending import did not reopen; the closed-skip may be unnecessary"

              # 4. Import replaces the whole set: an empty array clears annotations.
              echo "{\"uuid\":\"$uuid\",\"description\":\"invoice work\",\"status\":\"pending\",\"source\":\"ninja\",\"source_id\":\"ninja-42\",\"annotations\":[]}" | task import >/dev/null
              [ "$(get '(.[0].annotations // []) | length')" = 0 ] || fail "empty array did not clear annotations"

              touch $out
            '';

          # Home-manager evaluation of homeModules.default, checking the
          # wrappers and the taskchampion user service.
          hmEval = home-manager.lib.homeManagerConfiguration {
            inherit pkgs;
            modules = [
              self.homeModules.default
              {
                home = {
                  username = "ci";
                  homeDirectory = "/home/ci";
                  stateVersion = "25.11";
                };
                programs.task-aggregator = {
                  enable = true;
                  github.tokenFile = "/run/ci/gh-token";
                  # A real file, so the wrapper's token read can be told apart from a
                  # missing-token failure. NINJA_URL is closed, so the run fails at connect.
                  ninja = {
                    tokenFile = "${pkgs.writeText "ninja-token" "not-a-secret"}";
                    url = "http://127.0.0.1:9";
                    doneStatusId = "ci-done-status";
                  };
                  mstodo.clientId = "ci-client";
                  taskchampion.enable = pkgs.stdenv.hostPlatform.isLinux;
                  sync = {
                    enable = pkgs.stdenv.hostPlatform.isLinux;
                    commands = [ "tw-gh --repo a/b" ];
                    after = [ "sops-nix.service" ];
                  };
                };
              }
            ];
          };

          hmModuleCheck = pkgs.runCommand "task-aggregator-hm-module" {} ''
            bin=${hmEval.config.home.path}/bin
            test -x $bin/tw-ninja || { echo "tw-ninja wrapper missing" >&2; exit 1; }
            $bin/tw-ninja --version | grep -qx "0.1.0"
            $bin/tw-gh --help >/dev/null
            # The gh token file does not exist, so tw-gh must fail on a data command.
            if $bin/tw-gh --repo a/b 2>/dev/null; then echo "tw-gh ran without its token file" >&2; exit 1; fi
            test -x $bin/tw-writeback || { echo "tw-writeback missing" >&2; exit 1; }
            grep -q "NINJA_DONE_STATUS_ID=ci-done-status" $(readlink -f $bin/tw-ninja) || { echo "tw-ninja wrapper does not export NINJA_DONE_STATUS_ID" >&2; exit 1; }
            # ninja's token file exists: the wrapper must read it, so the failure is
            # the connection, not "NINJA_TOKEN ... required".
            if $bin/tw-ninja 2>err; then echo "tw-ninja unexpectedly succeeded" >&2; exit 1; fi
            if grep -q "NINJA_TOKEN environment variable is required" err; then echo "wrapper did not export NINJA_TOKEN" >&2; exit 1; fi
            ${lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
              grep -q -- "--listen" ${pkgs.writeText "exec-start" (lib.concatStringsSep " " (lib.toList hmEval.config.systemd.user.services.taskchampion-sync-server.Service.ExecStart))}
              # Scheduled import: timer present, service runs the sync script, which
              # imports the configured command and runs writeback.
              test "${hmEval.config.systemd.user.timers.task-aggregator-sync.Timer.OnCalendar}" = "*:0/30"
              sync=${lib.head (lib.toList hmEval.config.systemd.user.services.task-aggregator-sync.Service.ExecStart)}
              grep -q "tw-gh --repo a/b" $sync
              grep -q "tw-writeback" $sync
              test -x $bin/task-aggregator-sync
            ''}
            touch $out
          '';
        in
          adapterChecks
          // {
            twsync-unit-tests = unitTests;
            e2e-taskwarrior-import = e2eTaskwarriorImport;
            hm-module = hmModuleCheck;
          };
      })
    )
    // {
      homeModules.default = import ./nix/home-manager.nix self;

      # omnix CI (`om ci run`). Runs on each system the flake supports.
      om.ci.default.root = {
        dir = ".";
        steps = {
          build.enable = true; # every flake output, including checks
          lockfile.enable = true; # flake.lock is up to date
          flake-check.enable = true; # nix flake check
          custom = {
            # zig build test, inside the dev shell (zig 0.17.0 from zig2nix)
            unit-tests = {
              type = "devshell";
              command = ["zig" "build" "test"];
            };
            # Formatting of the Nix sources
            nix-format = {
              type = "devshell";
              command = ["nixpkgs-fmt" "--check" "flake.nix" "nix/home-manager.nix"];
            };
          };
        };
      };
    };
}
