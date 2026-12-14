# Home-manager module for task-aggregator.
#
# Consumer flake:
#   imports = [ inputs.task-aggregator.homeModules.default ];
#   programs.task-aggregator = {
#     enable = true;
#     github.tokenFile = config.sops.secrets."github/token".path;
#     ninja.tokenFile = config.sops.secrets."ninja/token".path;
#     mstodo.clientId = "<azure app registration id>";
#   };
#
# Secrets: this module has no sops dependency. Each *TokenFile option takes an
# absolute path (a string, not a Nix path literal, so nothing is copied into the
# store). The adapter wrapper reads that file when the adapter runs and exports
# the value only into that one process. Use sops-nix, agenix, or any file you
# manage yourself.
self: { config
      , lib
      , pkgs
      , ...
      }:
let
  cfg = config.programs.task-aggregator;
  isLinux = pkgs.stdenv.hostPlatform.isLinux;
  isDarwin = pkgs.stdenv.hostPlatform.isDarwin;

  pathOpt = description:
    lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/run/secrets/ninja-token";
      inherit description;
    };

  strOpt = description:
    lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      inherit description;
    };

  # Per adapter: `files` maps env var -> file whose contents are the value (secrets);
  # `plain` maps env var -> literal value (non-secret config, or a path the adapter reads itself).
  mstodoEnv = {
    files = { };
    plain = {
      MSTODO_CLIENT_ID = cfg.mstodo.clientId;
      MSTODO_TENANT_ID = cfg.mstodo.tenantId;
      MSTODO_TOKEN_FILE = cfg.mstodo.tokenFile;
    };
  };
  adapterEnv = {
    tw-gh = {
      files = { GH_TOKEN = cfg.github.tokenFile; };
      plain = { GH_API_URL = cfg.github.apiUrl; };
    };
    tw-ninja = {
      files = {
        NINJA_TOKEN = cfg.ninja.tokenFile;
        NINJA_URL = cfg.ninja.urlFile;
      };
      plain = {
        NINJA_URL = cfg.ninja.url;
        NINJA_DONE_STATUS_ID = cfg.ninja.doneStatusId;
      };
    };
    tw-mstodo = mstodoEnv;
    tw-outlook-cal = mstodoEnv;
    tw-reminders = {
      files = { };
      plain = { };
    };
  };

  # Wrapper with the same name as the adapter. --help and --version bypass token
  # loading so they work without secrets.
  mkWrapper = name:
    let
      env = adapterEnv.${name};
      files = lib.filterAttrs (_: v: v != null) env.files;
      plain = lib.filterAttrs (_: v: v != null) env.plain;
      fileExports = lib.concatStrings (lib.mapAttrsToList
        (var: file: ''
          export ${var}="$(cat ${lib.escapeShellArg file})"
        '')
        files);
      plainExports = lib.concatStrings (lib.mapAttrsToList
        (var: value: ''
          export ${var}=${lib.escapeShellArg value}
        '')
        plain);
    in
    pkgs.writeShellScriptBin name ''
      set -eu
      case "''${1:-}" in
        --help|--version) exec ${cfg.package}/bin/${name} "$@" ;;
      esac
      ${fileExports}${plainExports}exec ${cfg.package}/bin/${name} "$@"
    '';

  wrappers = map mkWrapper cfg.adapters;

  taskPackage =
    if config.programs.taskwarrior.enable
    then config.programs.taskwarrior.package
    else pkgs.taskwarrior3;

  # Completion writeback from the importing host. See scripts/tw-writeback.
  writeback = pkgs.writeShellApplication {
    name = "tw-writeback";
    runtimeInputs = [ pkgs.jq taskPackage ];
    text = builtins.readFile ../scripts/tw-writeback;
  };

  # One sync run: pull other hosts' changes, write completions back, import each
  # source, push. A failed first `task sync` aborts: importing into a stale
  # database risks reopening work finished elsewhere. Any later failure is
  # reported in the exit status without stopping the other sources.
  syncScript = pkgs.writeShellApplication {
    name = "task-aggregator-sync";
    runtimeInputs = [ taskPackage pkgs.jq writeback ] ++ wrappers;
    text = ''
      status=0
      ${lib.optionalString cfg.sync.taskSync "task sync"}
      tw-writeback || status=1
      ${lib.concatMapStrings (cmd: ''
        echo "task-aggregator-sync: "${lib.escapeShellArg cmd} >&2
        if ! { ${cmd}; } | task import; then
          echo "task-aggregator-sync: failed: "${lib.escapeShellArg cmd} >&2
          status=1
        fi
      '') cfg.sync.commands}
      ${lib.optionalString cfg.sync.taskSync "task sync || status=1"}
      exit "$status"
    '';
  };
in
{
  options.programs.task-aggregator = {
    enable = lib.mkEnableOption "task-aggregator Taskwarrior adapters";

    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
      defaultText = lib.literalExpression "task-aggregator.packages.<system>.default";
      description = "Package providing the adapter binaries.";
    };

    adapters = lib.mkOption {
      type = lib.types.listOf (lib.types.enum [ "tw-gh" "tw-mstodo" "tw-outlook-cal" "tw-ninja" "tw-reminders" ]);
      default = [ "tw-gh" "tw-mstodo" "tw-outlook-cal" "tw-ninja" ] ++ lib.optional isDarwin "tw-reminders";
      description = "Adapter binaries to install. tw-reminders is macOS only.";
    };

    github = {
      tokenFile = pathOpt "File containing a GitHub PAT (repo and read:org scopes). Read by tw-gh.";
      apiUrl = strOpt "GitHub API base URL for GitHub Enterprise Server (GH_API_URL). Default: https://api.github.com.";
    };

    ninja = {
      tokenFile = pathOpt "File containing the Invoice Ninja API token. Read by tw-ninja.";
      url = strOpt "Invoice Ninja base URL, without trailing slash (NINJA_URL). Default: https://invoicing.co.";
      urlFile = pathOpt "File containing the Invoice Ninja base URL, for when the endpoint is itself a secret. Exclusive with url.";
      doneStatusId = strOpt "Encoded id of the Invoice Ninja task status that means done (NINJA_DONE_STATUS_ID). Needed by `tw-ninja --complete` (writeback).";
    };

    mstodo = {
      clientId = strOpt "Azure app registration client ID (MSTODO_CLIENT_ID). Used by tw-mstodo and tw-outlook-cal.";
      tenantId = strOpt "Azure tenant (MSTODO_TENANT_ID). Default: consumers.";
      tokenFile = strOpt "Where the OAuth token is stored (MSTODO_TOKEN_FILE). Default: ~/.config/tw-mstodo/token.json. Written by `tw-mstodo --auth`.";
    };

    sync = {
      enable = lib.mkEnableOption ''
        a scheduled import (systemd user service and timer, Linux only).
        Enable it on ONE host: adapters dedupe against the local database only,
        so two hosts importing between syncs create duplicate tasks'';

      commands = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "tw-gh --org myorg" "tw-mstodo --all-lists" ];
        description = "Adapter invocations, each piped into `task import`. Shell syntax.";
      };

      onCalendar = lib.mkOption {
        type = lib.types.str;
        default = "*:0/30";
        description = "systemd OnCalendar expression for the timer.";
      };

      taskSync = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Run `task sync` before and after the import (taskchampion).";
      };

      after = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "sops-nix.service" ];
        description = "User units the sync service waits for, such as the one that writes the token files.";
      };
    };

    taskchampion = {
      enable = lib.mkEnableOption "a taskchampion sync server as a user service (Linux only)";

      package = lib.mkOption {
        type = lib.types.package;
        default = pkgs.taskchampion-sync-server;
        defaultText = lib.literalExpression "pkgs.taskchampion-sync-server";
        description = "taskchampion-sync-server package.";
      };

      listen = lib.mkOption {
        type = lib.types.str;
        default = "127.0.0.1:10222";
        description = "Address to listen on (--listen).";
      };

      dataDir = lib.mkOption {
        type = lib.types.str;
        default = "${config.xdg.dataHome}/taskchampion-sync-server";
        defaultText = lib.literalExpression ''"''${config.xdg.dataHome}/taskchampion-sync-server"'';
        description = "Directory for the sync database (--data-dir).";
      };

      allowClientIds = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Client IDs allowed to sync (--allow-client-id). Empty allows all clients.";
      };
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      assertions = [
        {
          assertion = !(lib.elem "tw-reminders" cfg.adapters) || isDarwin;
          message = "programs.task-aggregator: tw-reminders is only supported on macOS.";
        }
        {
          assertion = !cfg.taskchampion.enable || isLinux;
          message = "programs.task-aggregator.taskchampion: the sync server service is only configured on Linux.";
        }
        {
          assertion = !cfg.sync.enable || isLinux;
          message = "programs.task-aggregator.sync: the scheduled import is only configured on Linux.";
        }
        {
          assertion = cfg.ninja.url == null || cfg.ninja.urlFile == null;
          message = "programs.task-aggregator.ninja: set url or urlFile, not both.";
        }
      ];

      home.packages = wrappers ++ [ writeback ];
    }

    (lib.mkIf (cfg.sync.enable && isLinux) {
      home.packages = [ syncScript ];

      systemd.user.services.task-aggregator-sync = {
        Unit = {
          Description = "Import external tasks into Taskwarrior (task-aggregator)";
          After = cfg.sync.after;
          Wants = cfg.sync.after;
        };
        Service = {
          Type = "oneshot";
          ExecStart = "${syncScript}/bin/task-aggregator-sync";
        };
      };

      systemd.user.timers.task-aggregator-sync = {
        Unit.Description = "Scheduled task-aggregator import";
        Timer = {
          OnCalendar = cfg.sync.onCalendar;
          Persistent = true;
          RandomizedDelaySec = "2m";
        };
        Install.WantedBy = [ "timers.target" ];
      };
    })

    (lib.mkIf (cfg.taskchampion.enable && isLinux) {
      systemd.user.services.taskchampion-sync-server = {
        Unit.Description = "TaskChampion sync server";
        Service = {
          ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p ${lib.escapeShellArg cfg.taskchampion.dataDir}";
          ExecStart = lib.escapeShellArgs (
            [
              "${cfg.taskchampion.package}/bin/taskchampion-sync-server"
              "--listen"
              cfg.taskchampion.listen
              "--data-dir"
              cfg.taskchampion.dataDir
            ]
            ++ lib.concatMap (id: [ "--allow-client-id" id ]) cfg.taskchampion.allowClientIds
          );
          Restart = "on-failure";
        };
        Install.WantedBy = [ "default.target" ];
      };
    })
  ]);
}
