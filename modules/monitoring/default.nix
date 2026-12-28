# Monitoring on the stratus foundation: Prometheus collects what each entry
# in `watch` names, Alertmanager sends its alerts to stratus's ntfy, and
# Grafana shows the dashboards, signed in through Authentik. Prometheus and
# Alertmanager listen on loopback only; Grafana gets a vhost (public or
# LAN-only). Everything about the three stays on services.prometheus and
# services.grafana. With services.stratus.stateDir, their folders are
# prometheus/, alertmanager/ and grafana/ in it.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  inherit (import ../../lib/defaults.nix { inherit lib; }) stratusDefault;
  cfg = config.services.stratus.monitoring;
  stratus = config.services.stratus;
  firn = config.services.firn;
  ntfy = config.services.stratus.ntfy;
  grafana = config.services.grafana;
  shipped = import ../../lib/shipped.nix;

  watched = filterAttrs (_: w: w.enable) cfg.watch;

  # Each rule says which entry it's from (label `watch`), so its alerts
  # find that entry's topic.
  ruleGroups = mapAttrsToList (name: w: {
    inherit name;
    rules = map (r: r // { labels = (r.labels or { }) // { watch = name; }; }) w.rules;
  }) (filterAttrs (_: w: w.rules != [ ]) watched);
  rulesFile = pkgs.writeText "stratus-rules.json" (builtins.toJSON { groups = ruleGroups; });

  dashboards = pkgs.linkFarm "stratus-dashboards" (
    mapAttrsToList (name: w: {
      name = "${name}.json";
      path = w.dashboard;
    }) (filterAttrs (_: w: w.dashboard != null) watched)
  );

  dirOf' = name: if stratus.stateDir != null then "${stratus.stateDir}/${name}" else null;
  dirs = {
    prometheus = dirOf' "prometheus";
    alertmanager = dirOf' "alertmanager";
    grafana = dirOf' "grafana";
  };

  rootUrl =
    let
      u = grafana.settings.server.root_url;
    in
    if hasSuffix "/" u then u else "${u}/";
  credentials = "/run/credentials/grafana.service";

  # Groups Grafana uses that stratus ships.
  ownGroups = filter (g: shipped.groups ? ${g}) [
    cfg.sso.usersGroup
    cfg.sso.adminsGroup
  ];

  ntfyOn = cfg.ntfy.enable;
  bridgeAuth = "/run/stratus-monitoring-ntfy/auth.yml";

  # Each alert reaches the bridge twice, through two receivers: once for
  # the topic with every alert, once for its own (its entry's app, or the
  # host's). The bridge picks the topic by receiver and `watch` label.
  routedWatch = concatLists (
    mapAttrsToList (_: r: map (w: { inherit w; inherit (r) topic; }) r.watch) ntfy.alerts.routes
  );
  topic =
    let
      own = foldr (
        x: rest: ''labels.watch == "${x.w}" ? "${x.topic}" : (${rest})''
      ) ''"${ntfy.topics.host}"'' routedWatch;
    in
    ''payload.receiver == "ntfy-all" ? "${ntfy.topics.alerts}" : (${own})'';
  receiver = name: {
    inherit name;
    webhook_configs = [
      {
        url = "http://127.0.0.1:${toString cfg.ports.bridge}/hook";
        send_resolved = true;
      }
    ];
  };

  # The ntfy priority of an alert, from its severity (alertmanager-ntfy's
  # expression language, gval).
  priority =
    let
      bySeverity = foldr (
        s: rest: ''labels.severity == "${s}" ? "${cfg.ntfy.priority.${s}}" : (${rest})''
      ) ''"default"'' (attrNames cfg.ntfy.priority);
    in
    ''status == "firing" ? (${bySeverity}) : "low"'';
in
{
  imports = [
    ./options.nix
    ./watches.nix
    ./backup.nix
    # Its alerts go out through ntfy's alerts account, so its options are
    # here (the app itself stays off unless enabled).
    ../ntfy
  ];

  config = mkIf cfg.enable (mkMerge [
    {
      assertions = [
        {
          assertion = stratus.enable;
          message = "services.stratus.monitoring needs the foundation: services.stratus.enable, with its domain.";
        }
        {
          assertion = cfg.sso.clientSecretFile != null;
          message = "services.stratus.monitoring.sso.clientSecretFile: set it, or services.stratus.secrets.generate = true to have it made on the host.";
        }
        {
          assertion = cfg.secretKeyFile != null;
          message = "services.stratus.monitoring.secretKeyFile: set it, or services.stratus.secrets.generate = true to have it made on the host.";
        }
        {
          assertion = ntfyOn -> ntfy.enable && ntfy.alerts.enable && ntfy.alerts.tokenFile != null;
          message = ''
            services.stratus.monitoring.ntfy sends as ntfy's alerts account:
            it needs services.stratus.ntfy.enable and its alerts on.'';
        }
        {
          assertion = cfg.watch.certificates.enable -> cfg.watch.host.enable;
          message = "services.stratus.monitoring.watch.certificates is read through the host's exporter: it needs watch.host on.";
        }
      ];

      # ── Prometheus ───────────────────────────────────────────────────────
      services.prometheus = {
        enable = true;
        listenAddress = stratusDefault "127.0.0.1";
        port = cfg.ports.prometheus;
        retentionTime = stratusDefault cfg.retention.time;
        extraFlags = optional (
          cfg.retention.size != null
        ) "--storage.tsdb.retention.size=${cfg.retention.size}";
        globalConfig = {
          scrape_interval = stratusDefault "30s";
          evaluation_interval = stratusDefault "30s";
        };
        scrapeConfigs = concatMap (w: w.scrapeConfigs) (attrValues watched);
        ruleFiles = optional (ruleGroups != [ ]) rulesFile;
        alertmanagers = [
          { static_configs = [ { targets = [ "127.0.0.1:${toString cfg.ports.alertmanager}" ]; } ]; }
        ];

        # ── Alertmanager ─────────────────────────────────────────────────
        # Alerts of the same kind on the same thing are sent together, a
        # firing one again every 12 hours, and once more when it clears.
        alertmanager = {
          enable = true;
          listenAddress = stratusDefault "127.0.0.1";
          port = cfg.ports.alertmanager;
          # One Alertmanager: no cluster, so nothing listens for peers (it
          # would on every address).
          extraFlags = [ "--cluster.listen-address=" ];
          configuration = stratusDefault {
            route = {
              receiver = if ntfyOn then "ntfy-own" else "none";
              group_by = [
                "alertname"
                "instance"
              ];
              group_wait = "30s";
              group_interval = "5m";
              repeat_interval = "12h";
            }
            // optionalAttrs ntfyOn {
              # Every alert to the topic with all of them, then on to its own
              # (a matching child route takes over from the root's receiver).
              routes = [
                {
                  receiver = "ntfy-all";
                  continue = true;
                }
                { receiver = "ntfy-own"; }
              ];
            };
            receivers =
              if ntfyOn then
                [
                  (receiver "ntfy-all")
                  (receiver "ntfy-own")
                ]
              else
                [ { name = "none"; } ];
          };
        };
      };

      # ── Grafana ──────────────────────────────────────────────────────────
      services.grafana = {
        enable = true;
        dataDir = mkIf (dirs.grafana != null) (stratusDefault dirs.grafana);
        settings = {
          server = {
            http_addr = stratusDefault "127.0.0.1";
            http_port = cfg.ports.grafana;
            domain = stratusDefault cfg.domain;
            root_url = stratusDefault "https://${cfg.domain}/";
          };
          security = {
            secret_key = "$__file{${credentials}/secret-key}";
            # Nobody signs in with a password: there's no local admin.
            disable_initial_admin_creation = stratusDefault true;
            cookie_secure = stratusDefault true;
            disable_gravatar = stratusDefault true;
          };
          # Nothing reported to, or fetched from, grafana.com: plugins come
          # from Nix (services.grafana.declarativePlugins), not downloaded
          # at startup.
          analytics = {
            reporting_enabled = stratusDefault false;
            check_for_updates = stratusDefault false;
            check_for_plugin_updates = stratusDefault false;
            feedback_links_enabled = stratusDefault false;
          };
          plugins = {
            preinstall_disabled = stratusDefault true;
            public_key_retrieval_disabled = stratusDefault true;
          };
          news.news_feed_enabled = stratusDefault false;
          users.allow_sign_up = stratusDefault false;
          auth = {
            disable_login_form = stratusDefault true;
            signout_redirect_url = stratusDefault "${firn.authentik.url}/application/o/${cfg.sso.clientId}/end-session/";
          };
          "auth.basic".enabled = stratusDefault false;
          "auth.anonymous".enabled = stratusDefault false;
          # Signing in is through Authentik only, and its groups decide who
          # gets in and as what, at every sign-in.
          "auth.generic_oauth" = {
            enabled = true;
            name = stratusDefault "Authentik";
            auto_login = stratusDefault true;
            allow_sign_up = true;
            client_id = cfg.sso.clientId;
            client_secret = "$__file{${credentials}/oidc-secret}";
            scopes = "openid email profile";
            use_pkce = true;
            auth_url = "${firn.authentik.url}/application/o/authorize/";
            token_url = "${firn.authentik.url}/application/o/token/";
            api_url = "${firn.authentik.url}/application/o/userinfo/";
            login_attribute_path = "preferred_username";
            name_attribute_path = "name";
            email_attribute_path = "email";
            groups_attribute_path = "groups";
            allowed_groups = "${cfg.sso.usersGroup},${cfg.sso.adminsGroup}";
            allow_assign_grafana_admin = true;
            role_attribute_strict = true;
            role_attribute_path = "contains(groups[*], '${cfg.sso.adminsGroup}') && 'GrafanaAdmin' || contains(groups[*], '${cfg.sso.usersGroup}') && 'Viewer'";
          };
        };
        provision = {
          enable = true;
          datasources.settings = {
            apiVersion = 1;
            datasources = [
              {
                name = "Prometheus";
                type = "prometheus";
                uid = "prometheus";
                url = "http://127.0.0.1:${toString cfg.ports.prometheus}";
                isDefault = true;
                editable = false;
              }
              {
                name = "Alertmanager";
                type = "alertmanager";
                uid = "alertmanager";
                url = "http://127.0.0.1:${toString cfg.ports.alertmanager}";
                jsonData.implementation = "prometheus";
                editable = false;
              }
            ];
          };
          dashboards.settings = {
            apiVersion = 1;
            providers = [
              {
                name = "stratus";
                folder = "Stratus";
                type = "file";
                disableDeletion = true;
                allowUiUpdates = false;
                options.path = dashboards;
              }
            ];
          };
        };
      };

      systemd.services.grafana = {
        serviceConfig.LoadCredential = [
          "oidc-secret:${cfg.sso.clientSecretFile}"
          "secret-key:${cfg.secretKeyFile}"
        ];
        # Sign-in goes to Authentik, which then knows the client.
        after = mkIf firn.authentik.enable [ "firn-authentik-provider-secret-setup.service" ];
        wants = mkIf firn.authentik.enable [ "firn-authentik-provider-secret-setup.service" ];
      };

      services.firn.authentik.oidcClients.grafana = mkIf (firn.authentik.enable && cfg.sso.clientSecretFile != null) {
        name = mkDefault "Grafana";
        inherit (cfg.sso) clientId clientSecretFile;
        redirectUris = [ "${rootUrl}login/generic_oauth" ];
        launchUrl = mkDefault rootUrl;
        groups = [
          cfg.sso.usersGroup
          cfg.sso.adminsGroup
        ];
      };
      services.firn.authentik.shipped.groups = genAttrs ownGroups (g: shipped.groups.${g});
      services.firn.authentik.shipped.users.stratus_monitor.groups = [ cfg.sso.usersGroup ];

      services.stratus.secrets.generated = mkMerge [
        (mkIf (cfg.sso.clientSecretFile == "${stratus.secrets.dir}/grafana-oidc") {
          grafana-oidc.usedBy = [
            "grafana.service"
            "firn-authentik-provider-secret-setup.service"
          ];
        })
        (mkIf (cfg.secretKeyFile == "${stratus.secrets.dir}/grafana-secret-key") {
          grafana-secret-key.usedBy = [ "grafana.service" ];
        })
      ];

      services.stratus.publicApps = mkIf cfg.public [ "grafana" ];

      services.firn.web.vhosts.${cfg.domain} = {
        port = cfg.ports.grafana;
        public = cfg.public;
        tls = true;
        # Grafana Live.
        proxyWebsockets = true;
        # Grafana's own metrics are for Prometheus, on loopback.
        extraLocations."= /metrics".extraConfig = "return 404;";
      };

      # Its own alerts: its units (watched by firn's alerts, so if
      # monitoring is down, that still gets out) and its own entry.
      services.stratus.ntfy.alerts.routes.monitoring = {
        units = [
          "prometheus*"
          "alertmanager*"
          "grafana.service"
          "stratus-monitoring-*"
        ];
        watch = [ "monitoring" ];
      };
      services.firn.alerts.units = [
        "prometheus.service"
        "alertmanager.service"
        "grafana.service"
      ]
      ++ optional ntfyOn "alertmanager-ntfy.service"
      ++ optional cfg.watch.host.enable "prometheus-node-exporter.service"
      ++ optional cfg.watch.disks.enable "prometheus-smartctl-exporter.service"
      ++ optional cfg.watch.certificates.enable "stratus-monitoring-certificates.service";
    }

    # ── Alerts to ntfy ───────────────────────────────────────────────────
    (mkIf ntfyOn {

      services.prometheus.alertmanager-ntfy = {
        enable = true;
        settings = {
          http.addr = "127.0.0.1:${toString cfg.ports.bridge}";
          ntfy = {
            baseurl = "http://127.0.0.1:${toString ntfy.port}";
            notification = {
              inherit topic priority;
              templates.title = ''
                {{ if eq .Status "resolved" }}Resolved: {{ end }}{{ index .Annotations "summary" }}
              '';
            };
          };
        };
        # stratus_alerts's token, written at runtime (root-only).
        extraConfigFiles = [ bridgeAuth ];
      };

      systemd.services.stratus-monitoring-ntfy = {
        description = "ntfy token for Alertmanager's alerts";
        requiredBy = [ "alertmanager-ntfy.service" ];
        before = [ "alertmanager-ntfy.service" ];
        restartTriggers = [ ntfy.alerts.writeBridgeAuth ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${ntfy.alerts.writeBridgeAuth} ${bridgeAuth}";
          RuntimeDirectory = "stratus-monitoring-ntfy";
          RuntimeDirectoryMode = "0700";
          UMask = "0077";
        };
      };
      systemd.services.alertmanager-ntfy.restartTriggers = [ ntfy.alerts.writeBridgeAuth ];
    })

    (mkIf (ntfyOn && stratus.secrets.generate == true && ntfy.alerts.tokenFile == "${stratus.secrets.dir}/ntfy-alerts-token") {
      services.stratus.secrets.generated.ntfy-alerts-token.usedBy = [ "stratus-monitoring-ntfy.service" ];
    })

    # ── Folders in stateDir ──────────────────────────────────────────────
    # Prometheus and Alertmanager keep theirs under /var/lib (nixpkgs fixes
    # the path): their folder in stateDir is bind-mounted there, inside
    # their units only.
    (mkIf (stratus.stateDir != null) {
      systemd.services.prometheus = {
        serviceConfig.BindPaths = [ "${dirs.prometheus}:/var/lib/${config.services.prometheus.stateDir}" ];
        unitConfig.RequiresMountsFor = [ dirs.prometheus ];
      };
      # A fixed user: DynamicUser's state can't come from outside /var/lib.
      systemd.services.alertmanager = {
        serviceConfig = {
          DynamicUser = mkForce false;
          User = "alertmanager";
          Group = "alertmanager";
          BindPaths = [ "${dirs.alertmanager}:/var/lib/alertmanager" ];
        };
        unitConfig.RequiresMountsFor = [ dirs.alertmanager ];
      };
      users.users.alertmanager = {
        isSystemUser = true;
        group = "alertmanager";
      };
      users.groups.alertmanager = { };
      systemd.services.grafana.unitConfig.RequiresMountsFor = [ dirs.grafana ];
      systemd.tmpfiles.rules = [
        "d ${dirs.prometheus} 0700 prometheus prometheus - -"
        "d ${dirs.alertmanager} 0700 alertmanager alertmanager - -"
        "d ${dirs.grafana} 0700 grafana grafana - -"
      ];
    })
  ]);
}
