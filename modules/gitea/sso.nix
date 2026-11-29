# Gitea sign-in through an OIDC provider, declared in config; firn's
# Authentik by default, with the client registered there.
#
# Keeps one Gitea login source equal to config: sync-login-source.py runs in
# gitea.service's preStart (after nixpkgs' `gitea migrate`, so before Gitea
# is up) and writes the source into Gitea's database, because
# `gitea admin auth add-oauth` only takes the client secret on its command
# line. The secret reaches gitea.service as a systemd credential, so only
# Gitea's own unit can read it.
#
# Accounts (accounts = true): Gitea's adapter for services.firn.accounts,
# which then blocks people who left the access group (Gitea's prohibit
# login: web, SSH keys, tokens), links accounts to a new provider ID, and
# publishes the names Gitea holds. This module gives the adapter (SQL
# against Gitea's database) and the unit's user and ordering; the rest of
# the policy (dryRun, maxBlocksPerRun) is set on services.firn.accounts.gitea.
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

  # Gitea's accounts for services.firn.accounts: every user row (orgs too,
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
      # Gitea finds an OAuth2 user by login_name or by a link, so a new ID
      # is a link; the old one stays.
      link = ''
        INSERT INTO external_login_user
          (external_id, user_id, login_source_id, provider, email, name)
        SELECT :subject, id, ${source}, 'openidConnect', email, full_name
          FROM "user" WHERE id = :id
      '';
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

  inherit (import ../../lib/types.nix { inherit lib; }) secretPath;
in
{
  options.services.stratus.gitea.sso = {
    enable = mkOption {
      type = types.bool;
      default = firn.authentik.enable;
      defaultText = literalExpression "config.services.firn.authentik.enable";
      description = "Gitea sign-in through an OIDC provider.";
    };

    name = mkOption {
      type = types.strMatching "[A-Za-z0-9_-]+";
      default = "Authentik";
      description = ''
        Login source name. Gitea shows it on the sign-in button and puts it
        in the callback URL, so changing it means re-registering that URL
        with the provider and cuts existing accounts off from the source.
      '';
    };

    callbackUrl = mkOption {
      type = types.str;
      readOnly = true;
      default = "${rootUrl}user/oauth2/${cfg.name}/callback";
      defaultText = literalExpression ''"''${ROOT_URL}user/oauth2/''${name}/callback"'';
      description = "Redirect URI to register with the provider.";
    };

    clientId = mkOption {
      type = types.str;
      default = "gitea";
      description = "OAuth2 client ID.";
    };

    clientSecretFile = mkOption {
      type = secretPath;
      description = ''
        Runtime path (outside the Nix store) to a file holding the client
        secret, readable by root. It reaches gitea.service as a systemd
        credential.
      '';
    };

    discoveryUrl = mkOption {
      type = types.str;
      default = "${firn.authentik.url}/application/o/gitea/.well-known/openid-configuration";
      defaultText = literalExpression ''"''${services.firn.authentik.url}/application/o/gitea/.well-known/openid-configuration"'';
      example = "https://auth.example.com/application/o/gitea/.well-known/openid-configuration";
      description = ''
        OIDC discovery document. Gitea fetches it once at startup, and the
        URLs in it are where browsers are sent, so both this host and users'
        browsers must reach it.
      '';
    };

    discoveryWait = mkOption {
      type = types.ints.between 0 150;
      default = 60;
      description = ''
        Seconds Gitea's start waits for the discovery document. Gitea does
        not retry it later, so a provider that comes up after Gitea leaves
        sign-in off until Gitea restarts. It counts against the unit's
        start timeout, which nixpkgs sets to 3 minutes.
      '';
    };

    scopes = mkOption {
      type = types.listOf types.str;
      default = [
        "openid"
        "email"
        "profile"
      ];
      description = "Scopes Gitea requests.";
    };

    groupClaimName = mkOption {
      type = types.nullOr types.str;
      default =
        if cfg.adminGroup != null || cfg.restrictedGroup != null || cfg.requiredGroup != null then
          "groups"
        else
          null;
      defaultText = literalExpression ''"groups" when adminGroup, restrictedGroup or requiredGroup is set, else null'';
      description = "Claim holding the user's groups.";
    };

    adminGroup = mkOption {
      type = types.nullOr types.str;
      default = "git-admins";
      description = ''
        Members of this group are Gitea admins: on every sign-in through
        this source Gitea grants or revokes admin to match. They need
        requiredGroup too, to get in. null = manage admins in Gitea.
      '';
    };

    requiredGroup = mkOption {
      type = types.nullOr types.str;
      default = "git-users";
      description = ''
        Only members of this group may sign in through this source:
        checked by Authentik and again by Gitea, so a slip on one side
        doesn't open Gitea to everyone with an account. Invitations may
        grant it. null = everyone who can log in to Authentik.
      '';
    };

    autoRegister = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Create the Gitea account on someone's first sign-in through this
        source, named after their preferred_username. Accounts then only
        come from the provider: Gitea's own sign-up form stays off, and a
        sign-in never attaches to an existing local account (account
        linking off), so a matching email can't take one over. Pair with
        requiredGroup.
      '';
    };

    restrictedGroup = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Members of this group become restricted Gitea users.";
    };

    iconUrl = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Icon on the sign-in button.";
    };

    skipLocalTwoFactor = mkOption {
      type = types.bool;
      default = true;
      description = "Don't ask for Gitea's own 2FA after signing in through this source; the provider handles MFA.";
    };

    accounts = mkOption {
      type = types.bool;
      default = firn.directory.enable && cfg.requiredGroup != null;
      defaultText = literalExpression "services.firn.directory.enable && requiredGroup != null";
      description = ''
        Keep Gitea's accounts in line with the directory through
        services.firn.accounts.gitea (accessGroup = requiredGroup). It
        starts in dryRun, like every app there; set
        services.firn.accounts.gitea.dryRun = false once its journal reads
        right.
      '';
    };

    passwordSignIn = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Keep Gitea's username/password form and password basic auth. Off,
        local accounts are reachable only through `gitea admin` on the
        host, and git over HTTPS uses access tokens. Moving an existing
        Gitea over: keep it on until people have linked their account
        (Settings → Security → Linked accounts).
      '';
    };
  };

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
        assertion = cfg.accounts -> cfg.requiredGroup != null;
        message = "services.stratus.gitea.sso.accounts needs requiredGroup: it blocks people outside it.";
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

    services.firn.authentik.oidcClients = mkIf firn.authentik.enable {
      gitea = {
        name = mkDefault "Gitea";
        inherit (cfg) clientId clientSecretFile;
        redirectUris = [ cfg.callbackUrl ];
        launchUrl = mkDefault rootUrl;
        groups = optional (cfg.requiredGroup != null) cfg.requiredGroup;
      };
    };

    services.firn.directory = mkIf firn.directory.enable {
      groups = genAttrs (filter (g: g != null) [
        cfg.requiredGroup
        cfg.adminGroup
        cfg.restrictedGroup
      ]) (_: { });
    };

    services.firn.authentik.enrollment.grantableGroups =
      mkIf (firn.directory.enable && cfg.requiredGroup != null) [ cfg.requiredGroup ];

    systemd.services.gitea = {
      # Gitea reads the discovery document once, at startup.
      after = mkIf firn.authentik.enable [
        "authentik.service"
        "authentik-provider-secret-setup.service"
        "nginx.service"
      ];
      wants = mkIf firn.authentik.enable [ "authentik-provider-secret-setup.service" ];
      serviceConfig.LoadCredential = [ "sso-client-secret:${cfg.clientSecretFile}" ];
      restartTriggers = [ syncConfig ];
      preStart = mkAfter ''
        ${python} ${scripts}/sync-login-source.py ${syncConfig}
      '';
    };

    services.firn.accounts.gitea = mkIf cfg.accounts {
      accessGroup = cfg.requiredGroup;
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
