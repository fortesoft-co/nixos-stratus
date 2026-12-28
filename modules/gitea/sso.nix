# Gitea sign-in through an OIDC provider, declared in config; firn's
# Authentik by default, with the client registered there and its secret
# made on the host when services.stratus.secrets.generate is on.
#
# Keeps one Gitea login source equal to config: sync-login-source.py runs in
# gitea.service's preStart (after nixpkgs' `gitea migrate`, so before Gitea
# is up) and writes the source into Gitea's database, because
# `gitea admin auth add-oauth` only takes the client secret on its command
# line. The secret reaches gitea.service as a systemd credential, so only
# Gitea's own unit can read it.
#
# App access (appAccess = true): Gitea's adapter for services.firn.appAccess,
# which then blocks people who may no longer use Gitea (Gitea's prohibit
# login: web, SSH keys, tokens) and publishes the names Gitea holds. This
# module gives the adapter (SQL against Gitea's database) and the unit's
# user and ordering; the rest of the policy (dryRun, maxBlocksPerRun) is
# set on services.firn.appAccess.gitea.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.stratus.gitea.sso;
  firn = config.services.firn;
  gitea = config.services.gitea;
  stratus = config.services.stratus;
  shipped = import ../../lib/shipped.nix;

  # The groups Gitea uses that stratus ships.
  ownGroups = filter (g: g != null && shipped.groups ? ${g}) [
    cfg.requiredGroup
    cfg.adminGroup
    cfg.restrictedGroup
  ];

  rootUrl =
    let
      u = gitea.settings.server.ROOT_URL or "";
    in
    if hasSuffix "/" u then u else "${u}/";

  db = gitea.database;
  dbConfig =
    if db.type == "sqlite3" then
      {
        type = "sqlite3";
        inherit (db) path;
      }
    else
      {
        type = "postgres";
        psql = "${config.services.postgresql.package}/bin/psql";
        host = if db.socket != null then db.socket else db.host;
        inherit (db) port user name;
      };

  orEmpty = v: if v != null then v else "";

  # The scripts next to the database module they share (a store path, so
  # the script directory on sys.path can't be written to). -E -s: no
  # PYTHON* environment, no user site; unlike -I, keeps the script's
  # directory on sys.path for gitea_db.py.
  scripts = pkgs.runCommand "stratus-gitea-scripts" { } ''
    mkdir $out
    cp ${./gitea_db.py} $out/gitea_db.py
    cp ${./sync-login-source.py} $out/sync-login-source.py
  '';
  python = "${pkgs.python3}/bin/python3 -E -s";

  # Gitea's accounts for services.firn.appAccess: every user row (orgs too,
  # for held names); subjects are the account's login_name on this source
  # (accounts Gitea created) and its links (external_login_user).
  source = "(SELECT id FROM login_source WHERE name = '${cfg.name}')";
  accountsSql = {
    identity = "subject";
    database = dbConfig;
    queries = {
      list = ''
        SELECT u.id, u.lower_name, s.sub, u.prohibit_login FROM "user" u LEFT JOIN (
          SELECT id AS uid, login_name AS sub FROM "user"
            WHERE login_type = 6 AND login_source = ${source}
          UNION SELECT user_id, external_id FROM external_login_user
            WHERE login_source_id = ${source}
        ) s ON s.uid = u.id
      '';
      names = ''SELECT lower_name FROM "user"'';
      # Prohibit login also stops SSH keys and access tokens.
      block = ''UPDATE "user" SET prohibit_login = TRUE WHERE id = :id'';
      unblock = ''UPDATE "user" SET prohibit_login = FALSE WHERE id = :id'';
    };
  };

  syncConfig = pkgs.writeText "gitea-login-source.json" (
    builtins.toJSON {
      inherit (cfg)
        name
        clientId
        discoveryUrl
        scopes
        skipLocalTwoFactor
        discoveryWait
        ;
      groupClaimName = orEmpty cfg.groupClaimName;
      adminGroup = orEmpty cfg.adminGroup;
      restrictedGroup = orEmpty cfg.restrictedGroup;
      iconUrl = orEmpty cfg.iconUrl;
      requiredClaimName = if cfg.requiredGroup != null then cfg.groupClaimName else "";
      requiredClaimValue = orEmpty cfg.requiredGroup;
      db = dbConfig;
    }
  );
in
{
  config = mkIf (config.services.stratus.gitea.enable && cfg.enable) {
    assertions = [
      {
        assertion = elem db.type [
          "sqlite3"
          "postgres"
        ];
        message = "services.stratus.gitea.sso supports Gitea on sqlite3 or postgres, not ${db.type}.";
      }
      {
        assertion = cfg.appAccess -> cfg.requiredGroup != null;
        message = "services.stratus.gitea.sso.appAccess needs requiredGroup: it blocks people outside it.";
      }
      {
        assertion = cfg.clientSecretFile != null;
        message = "services.stratus.gitea.sso.clientSecretFile: set it, or services.stratus.secrets.generate = true to have it made on the host.";
      }
    ];

    services.gitea.settings = {
      oauth2_client = {
        # Used only when auto-registration is on.
        USERNAME = mkDefault "preferred_username";
        UPDATE_AVATAR = mkDefault false;
      }
      // optionalAttrs cfg.autoRegister {
        ENABLE_AUTO_REGISTRATION = true;
        ACCOUNT_LINKING = "disabled";
      };
      service = mkMerge [
        (mkIf (!cfg.passwordSignIn) {
          ENABLE_PASSWORD_SIGNIN_FORM = false;
          ENABLE_BASIC_AUTHENTICATION = false;
        })
        (mkIf cfg.autoRegister {
          DISABLE_REGISTRATION = false;
          ALLOW_ONLY_EXTERNAL_REGISTRATION = true;
        })
      ];
    };

    services.firn.authentik.oidcClients = mkIf (firn.authentik.enable && cfg.clientSecretFile != null) {
      gitea = {
        name = mkDefault "Gitea";
        inherit (cfg) clientId clientSecretFile;
        redirectUris = [ cfg.callbackUrl ];
        launchUrl = mkDefault rootUrl;
        groups = optional (cfg.requiredGroup != null) cfg.requiredGroup;
      };
    };

    services.firn.authentik.shipped.groups = genAttrs ownGroups (g: shipped.groups.${g});

    # An invitation may let someone in.
    services.firn.authentik.joining.offeredGroups = mkIf (
      firn.authentik.enable && cfg.requiredGroup != null
    ) [ cfg.requiredGroup ];

    services.stratus.secrets.generated =
      mkIf (cfg.clientSecretFile == "${stratus.secrets.dir}/gitea-oidc")
        {
          gitea-oidc.usedBy = [
            "gitea.service"
            "firn-authentik-provider-secret-setup.service"
          ];
        };

    systemd.services.gitea = {
      # Gitea reads the discovery document once, at startup.
      after = mkIf firn.authentik.enable [
        "authentik.service"
        "firn-authentik-provider-secret-setup.service"
        "nginx.service"
      ];
      wants = mkIf firn.authentik.enable [ "firn-authentik-provider-secret-setup.service" ];
      serviceConfig.LoadCredential = optional (
        cfg.clientSecretFile != null
      ) "sso-client-secret:${cfg.clientSecretFile}";
      restartTriggers = [ syncConfig ];
      preStart = mkAfter ''
        ${python} ${scripts}/sync-login-source.py ${syncConfig}
      '';
    };

    services.firn.appAccess.gitea = mkIf cfg.appAccess {
      groups = [ cfg.requiredGroup ];
      adapter.sql = accountsSql;
      serviceConfig = {
        User = gitea.user;
        Group = gitea.group;
        ReadWritePaths = optional (db.type == "sqlite3") (dirOf db.path);
      };
      # gitea.service's preStart creates the tables and the login source.
      after = [ "gitea.service" ];
    };
  };
}
