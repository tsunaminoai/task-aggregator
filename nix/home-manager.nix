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
      files = { NINJA_TOKEN = cfg.ninja.tokenFile; };
      plain = { NINJA_URL = cfg.ninja.url; };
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
    };

    mstodo = {
      clientId = strOpt "Azure app registration client ID (MSTODO_CLIENT_ID). Used by tw-mstodo and tw-outlook-cal.";
      tenantId = strOpt "Azure tenant (MSTODO_TENANT_ID). Default: consumers.";
      tokenFile = strOpt "Where the OAuth token is stored (MSTODO_TOKEN_FILE). Default: ~/.config/tw-mstodo/token.json. Written by `tw-mstodo --auth`.";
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
      ];

      home.packages = map mkWrapper cfg.adapters;
    }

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
