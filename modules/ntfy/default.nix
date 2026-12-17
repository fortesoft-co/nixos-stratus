# ntfy on the stratus foundation: a vhost with a certificate (public or
# LAN-only), accounts and their access declared, nobody else let in, and the
# host's alerts (services.firn.alerts) published to it over loopback.
# Everything about ntfy itself stays on services.ntfy-sh. With
# services.stratus.stateDir, ntfy's folder is ntfy/ in it.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  inherit (import ../../lib/defaults.nix { inherit lib; }) stratusDefault;
  cfg = config.services.stratus.ntfy;
  stratus = config.services.stratus;
  ntfy = config.services.ntfy-sh;

  alertsUser = "stratus_alerts";
  shippedUsers = [ "stratus_monitor" ];
  generatedToken = "${stratus.secrets.dir}/ntfy-alerts-token";

  runDir = "/run/stratus-ntfy";
  alertTokenFile = "/run/stratus-ntfy-alerts/token";
  dataDir = if stratus.stateDir != null then "${stratus.stateDir}/ntfy" else null;

  # Dormant until it has a password or a token: what stratus ships.
  active = filterAttrs (_: u: u.passwordFile != null || u.tokens != { }) cfg.users;
  alertsOn = cfg.alerts.enable && cfg.alerts.tokenFile != null;

  # ntfy counts requests per address, and stratus's accounts have no tier,
  # so everything published over loopback (the host's alerts, monitoring's)
  # shares one count: a burst of alerts would be turned away. Loopback is
  # exempt, which is safe as long as only the host's own programs come from
  # it. Through nginx, ntfy takes the last X-Forwarded-For address, the one
  # nginx adds, so a client can't claim loopback. A public vhost with
  # firn web's realIp.header null is the exception: there every tunnel
  # request reaches nginx from loopback.
  tunnelAsLoopback = cfg.public && config.services.firn.web.realIp.header == null;

  access =
    concatLists (
      mapAttrsToList (
        name: u: optionals (!u.admin) (mapAttrsToList (topic: p: "${name}:${topic}:${p}") u.access)
      ) active
    )
    ++ optionals alertsOn (map (t: "${alertsUser}:${t}:write-only") alertTopics);

  # Every alert goes to topics.alerts, and to its app's topic or the host's.
  alertTopics = unique (
    [
      cfg.topics.alerts
      cfg.topics.host
    ]
    ++ mapAttrsToList (_: r: r.topic) cfg.alerts.routes
  );
  publishConfig = pkgs.writeText "stratus-ntfy-publish.json" (
    builtins.toJSON {
      inherit (cfg) port;
      all = cfg.topics.alerts;
      host = cfg.topics.host;
      routes = mapAttrsToList (_: r: { inherit (r) topic units; }) cfg.alerts.routes;
    }
  );
  publish = [
    "${pkgs.python3}/bin/python3"
    "-I"
    "${./alert.py}"
    "${publishConfig}"
  ];

  provisionConfig = pkgs.writeText "stratus-ntfy-accounts.json" (
    builtins.toJSON {
      users =
        mapAttrsToList (name: u: {
          inherit name;
          inherit (u) passwordFile tokens;
          role = if u.admin then "admin" else "user";
        }) active
        ++ optional alertsOn {
          name = alertsUser;
          role = "user";
          passwordFile = null;
          tokens.alerts = cfg.alerts.tokenFile;
          derive = cfg.alerts.tokenFile == generatedToken;
        };
      alerts =
        if alertsOn then
          {
            user = alertsUser;
            inherit (cfg) port;
            inherit (cfg.alerts) tokenFile;
            derive = cfg.alerts.tokenFile == generatedToken;
            out = alertTokenFile;
          }
        else
          null;
      envFile = "${runDir}/env";
      cacheFile = "/var/lib/stratus-ntfy/hashes.json";
    }
  );
  python = pkgs.python3.withPackages (ps: [ ps.bcrypt ]);
  provision = mode: "${python}/bin/python3 -I ${./provision.py} ${mode} ${provisionConfig}";

  reserved = name: builtins.match "(firn|stratus).*" (toLower name) != null;
  badNames = filter (n: builtins.match "[-_.+@a-zA-Z0-9]+" n == null) (attrNames cfg.users);
  takenNames = filter (n: reserved n && !elem n shippedUsers) (attrNames cfg.users);
  noCredentials = filter (n: !elem n shippedUsers && !(active ? ${n})) (attrNames cfg.users);
  badLabels = concatLists (
    mapAttrsToList (
      name: u: map (l: "${name}.${l}") (filter (l: builtins.match "[-_. A-Za-z0-9]+" l == null) (attrNames u.tokens))
    ) cfg.users
  );
in
{
  imports = [
    ./options.nix
    ./monitoring.nix
    ./backup.nix
  ];

  config = mkIf cfg.enable (mkMerge [
    {
      assertions = [
        {
          assertion = stratus.enable;
          message = "services.stratus.ntfy needs the foundation: services.stratus.enable, with its domain.";
        }
        {
          assertion = cfg.alerts.enable -> cfg.alerts.tokenFile != null;
          message = ''
            services.stratus.ntfy.alerts.tokenFile: set it to a file holding an
            ntfy token (`ntfy token generate`), or turn on
            services.stratus.secrets.generate to have one made, or set
            alerts.enable = false.'';
        }
        {
          assertion = badNames == [ ];
          message = "services.stratus.ntfy.users: ntfy allows letters, digits and - _ . + @ in names, not: ${concatStringsSep ", " badNames}.";
        }
        {
          assertion = takenNames == [ ];
          message = "services.stratus.ntfy.users: names starting with firn or stratus are for accounts stratus ships, not: ${concatStringsSep ", " takenNames}.";
        }
        {
          assertion = noCredentials == [ ];
          message = "services.stratus.ntfy.users: ${concatStringsSep ", " noCredentials} need a passwordFile, tokens, or both.";
        }
        {
          assertion = badLabels == [ ];
          message = "services.stratus.ntfy.users: token labels take letters, digits, spaces and - _ ., not: ${concatStringsSep ", " badLabels}.";
        }
        {
          assertion = ntfy.environmentFile == null;
          message = ''
            services.ntfy-sh.environmentFile: stratus passes ntfy its accounts
            through the environment; put other settings in
            services.ntfy-sh.settings.'';
        }
        {
          assertion = !cfg.users.stratus_monitor.admin;
          message = "services.stratus.ntfy.users.stratus_monitor reads; it can't be an admin.";
        }
      ];

      # Shipped, dormant until it has a password or a token.
      services.stratus.ntfy.users.stratus_monitor = { };

      services.stratus.ntfy.alerts.writeBridgeAuth = provision "bridge-auth";

      services.ntfy-sh = {
        enable = true;
        settings = {
          base-url = stratusDefault "https://${cfg.domain}";
          listen-http = stratusDefault "127.0.0.1:${toString cfg.port}";
          behind-proxy = stratusDefault true;
          # Nobody without an account, and no sign-ups: accounts are declared.
          auth-default-access = stratusDefault "deny-all";
          enable-login = stratusDefault true;
          enable-signup = stratusDefault false;
          auth-access = access;
          visitor-request-limit-exempt-hosts = mkIf (!tunnelAsLoopback) (
            stratusDefault "127.0.0.1/32,::1/128"
          );
        };
      };

      warnings = optional tunnelAsLoopback ''
        services.stratus.ntfy: ntfy is public and services.firn.web.realIp.header
        is null, so tunnel requests come from loopback. Loopback is left
        under ntfy's rate limits, and a burst of the host's alerts may be
        turned away.'';

      # The declared accounts, written as root (+) at every start of ntfy,
      # so it always starts on the current files. systemd reads the
      # environment file anew for each command, so ntfy gets this start's.
      systemd.services.ntfy-sh = {
        restartTriggers = [ provisionConfig ];
        serviceConfig = {
          ExecStartPre = [ "+${provision "accounts"}" ];
          EnvironmentFile = mkForce "-${runDir}/env";
        };
      };

      services.stratus.secrets.generated = mkIf (alertsOn && cfg.alerts.tokenFile == generatedToken) {
        ntfy-alerts-token.usedBy = [
          "ntfy-sh.service"
          "stratus-ntfy-alerts-token.service"
        ];
      };

      services.stratus.publicApps = mkIf cfg.public [ "ntfy" ];

      # Its own alerts: its failures can only be sent once it's back.
      services.firn.alerts.units = [ "ntfy-sh.service" ];
      services.stratus.ntfy.alerts.routes.ntfy = {
        units = [
          "ntfy-sh.service"
          "stratus-ntfy-*"
        ];
        watch = [ "ntfy" ];
      };

      services.firn.web.vhosts.${cfg.domain} = {
        port = cfg.port;
        public = cfg.public;
        tls = true;
        # Subscriptions are long-lived streams (WebSocket, JSON, SSE).
        proxyWebsockets = true;
        rootExtraConfig = ''
          proxy_buffering off;
          proxy_request_buffering off;
          proxy_read_timeout 3m;
          proxy_send_timeout 3m;
          # Attachments (ntfy's own limit is 15M).
          client_max_body_size 20m;
        '';
        # Signing in for a token (the web app's login) is where passwords
        # get guessed: firn web's strict rate limit, on top of ntfy's own
        # limit on failed logins. The rest stays on the default level.
        rateLimit.paths."= /v1/account/token" = stratusDefault "strict";
      };
    }

    (mkIf alertsOn {
      services.firn.alerts = {
        enable = stratusDefault true;
        command = stratusDefault publish;
      };
    })

    (mkIf (alertsOn && config.services.firn.alerts.command == publish) {
      # stratus_alerts's token, for the alert units: written at runtime,
      # root-only, and handed to them as a credential.
      systemd.services =
        {
          stratus-ntfy-alerts-token = {
            description = "ntfy token for the host's alerts";
            # At boot, so a bad token shows before the first alert needs it.
            wantedBy = [ "multi-user.target" ];
            # No default dependencies, like the alert units that require it.
            unitConfig.DefaultDependencies = false;
            restartTriggers = [ provisionConfig ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = provision "alert-token";
              RuntimeDirectory = "stratus-ntfy-alerts";
              RuntimeDirectoryMode = "0700";
              UMask = "0077";
            };
          };
        }
        // genAttrs [ "firn-alert-failed@" "firn-alert-ok@" ] (_: {
          requires = [ "stratus-ntfy-alerts-token.service" ];
          after = [ "stratus-ntfy-alerts-token.service" ];
          serviceConfig.LoadCredential = [ "ntfy-token:${alertTokenFile}" ];
        });
    })

    (mkIf (dataDir != null) {
      services.ntfy-sh.settings = {
        auth-file = stratusDefault "${dataDir}/user.db";
        cache-file = stratusDefault "${dataDir}/cache-file.db";
        attachment-cache-dir = stratusDefault "${dataDir}/attachments";
      };
      # A fixed user: DynamicUser's state can't live outside /var/lib.
      systemd.services.ntfy-sh = {
        serviceConfig = {
          DynamicUser = mkForce false;
          Group = ntfy.group;
          ReadWritePaths = [ dataDir ];
        };
        unitConfig.RequiresMountsFor = [ dataDir ];
      };
      systemd.tmpfiles.rules = [ "d ${dataDir} 0750 ${ntfy.user} ${ntfy.group} - -" ];
    })
  ]);
}
