# Every option of monitoring on stratus, services.stratus.monitoring.
# Prometheus's, Alertmanager's and Grafana's own stay on
# services.prometheus and services.grafana.
{
  config,
  lib,
  ...
}:
with lib;
let
  cfg = config.services.stratus.monitoring;
  stratus = config.services.stratus;
  firn = config.services.firn;
  ntfy = config.services.stratus.ntfy;
  inherit (import ../../lib/types.nix { inherit lib; }) secretPath;

  generated =
    name: if stratus.secrets.generate == true then "${stratus.secrets.dir}/${name}" else null;
  generatedText =
    name:
    literalExpression ''"''${services.stratus.secrets.dir}/${name}" with secrets.generate, else null'';
in
{
  options.services.stratus.monitoring = {
    enable = mkEnableOption ''
      monitoring: Prometheus collecting the host's and the apps' metrics,
      alerts through Alertmanager to ntfy, and Grafana's dashboards, with
      sign-in through Authentik'';

    domain = mkOption {
      type = types.str;
      default = "grafana.${stratus.domain}";
      defaultText = literalExpression ''"grafana.''${services.stratus.domain}"'';
      description = "Name Grafana is served under, over HTTPS.";
    };

    public = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Grafana reachable from the internet under the same name, through the
        tunnel. On the LAN it's reached directly either way. Prometheus and
        Alertmanager are never served: they listen on loopback only.
      '';
    };

    textfileDir = mkOption {
      type = types.str;
      default = "/run/stratus-monitoring/textfile";
      internal = true;
      readOnly = true;
      description = ''
        Folder the host's node exporter reads `.prom` files from: metrics
        written by stratus's own units (certificates, backups).
      '';
    };

    ports = {
      grafana = mkOption {
        type = types.port;
        default = 3030;
        description = "Loopback port Grafana listens on.";
      };
      prometheus = mkOption {
        type = types.port;
        default = 9090;
        description = "Loopback port Prometheus listens on.";
      };
      alertmanager = mkOption {
        type = types.port;
        default = 9093;
        description = "Loopback port Alertmanager listens on.";
      };
      bridge = mkOption {
        type = types.port;
        default = 9095;
        description = "Loopback port of the bridge that hands Alertmanager's alerts to ntfy.";
      };
    };

    retention = {
      time = mkOption {
        type = types.strMatching "[0-9]+(ms|s|m|h|d|w|y)";
        default = "30d";
        example = "90d";
        description = ''
          How long Prometheus keeps what it collects. Older data is deleted.
        '';
      };

      size = mkOption {
        type = types.nullOr (types.strMatching "[0-9]+(B|KB|MB|GB|TB|PB|EB)");
        default = null;
        example = "20GB";
        description = ''
          Most disk Prometheus may use: past it, the oldest data is deleted
          first, whatever `time` says. null = only `time` limits it.
        '';
      };
    };

    ntfy = {
      enable = mkOption {
        type = types.bool;
        default = ntfy.enable && ntfy.alerts.enable;
        defaultText = literalExpression "services.stratus.ntfy.enable && services.stratus.ntfy.alerts.enable";
        description = ''
          Send Prometheus's alerts to stratus's ntfy, as `stratus_alerts`
          (services.stratus.ntfy.alerts), over loopback: each to the topic
          with every alert, and to its entry's app's topic
          (services.stratus.ntfy.alerts.routes) or else the host's. Off:
          they stay in Alertmanager, for a receiver of your own
          (services.prometheus.alertmanager.configuration).
        '';
      };

      priority = mkOption {
        type = types.attrsOf (
          types.enum [
            "min"
            "low"
            "default"
            "high"
            "urgent"
          ]
        );
        default = {
          critical = "urgent";
          warning = "default";
          info = "low";
        };
        description = ''
          ntfy priority for a firing alert, by its `severity` label. A
          severity not listed gets `default`; a resolved alert gets `low`.
        '';
      };
    };

    sso = {
      clientId = mkOption {
        type = types.str;
        default = "grafana";
        description = "OAuth2 client ID.";
      };

      clientSecretFile = mkOption {
        type = types.nullOr secretPath;
        default = generated "grafana-oidc";
        defaultText = generatedText "grafana-oidc";
        description = ''
          Runtime path to a file holding the client secret, readable by root.
          Authentik and Grafana both read it; it reaches grafana.service as a
          systemd credential. Made on the host with
          `services.stratus.secrets.generate`; required otherwise.
        '';
      };

      usersGroup = mkOption {
        type = types.str;
        default = "stratus_monitoring_users";
        description = ''
          Members may sign in to Grafana and see every dashboard (Grafana's
          Viewer). `stratus_monitor` is in it.
        '';
      };

      adminsGroup = mkOption {
        type = types.str;
        default = "stratus_monitoring_admins";
        description = ''
          Members may sign in too, as Grafana admins: dashboards, data
          sources and Grafana's settings. Their role follows the group at
          each sign-in.
        '';
      };
    };

    secretKeyFile = mkOption {
      type = types.nullOr secretPath;
      default = generated "grafana-secret-key";
      defaultText = generatedText "grafana-secret-key";
      description = ''
        Runtime path to a file holding Grafana's secret key, which encrypts
        what Grafana stores (data source passwords, …), readable by root. It
        can't be changed later without re-encrypting those. Made on the host
        with `services.stratus.secrets.generate`; required otherwise.
      '';
    };

    watch = mkOption {
      default = { };
      example = literalExpression ''
        {
          # Not this one.
          disks.enable = false;
          # Something of your own.
          router = {
            scrapeConfigs = [
              {
                job_name = "router";
                static_configs = [ { targets = [ "192.168.1.1:9100" ]; } ];
              }
            ];
            rules = [
              {
                alert = "RouterDown";
                expr = ''''up{job="router"} == 0'''';
                for = "5m";
                labels.severity = "warning";
                annotations.summary = "The router doesn't answer";
              }
            ];
            dashboard = ./router.json;
          };
        }
      '';
      description = ''
        What's watched, one entry each: what Prometheus collects for it, its
        alert rules, and its Grafana dashboard. Stratus brings `host`,
        `disks`, `certificates` and `monitoring`, and each stratus app brings
        its own (`gitea`, `ntfy`) when it's on. Turn any off, or add your own.

        Unit failures aren't among the rules: firn's alerts
        (services.firn.alerts) report those the moment they happen, also
        when monitoring itself is down.
      '';
      type = types.attrsOf (
        types.submodule (
          { name, ... }:
          {
            options = {
              enable = mkOption {
                type = types.bool;
                default = true;
                description = "Collect it, alert on it and show its dashboard.";
              };

              scrapeConfigs = mkOption {
                type = types.listOf types.attrs;
                default = [ ];
                description = ''
                  Prometheus scrape configs
                  (services.prometheus.scrapeConfigs).
                '';
              };

              rules = mkOption {
                type = types.listOf types.attrs;
                default = [ ];
                description = ''
                  Prometheus alerting and recording rules, as one rule group
                  named after this entry. Give alerts a `severity` label
                  (critical, warning or info): it sets the ntfy priority.
                '';
              };

              dashboard = mkOption {
                type = types.nullOr types.path;
                default = null;
                description = ''
                  Grafana dashboard, as a JSON file (Grafana's export, "Export
                  for sharing externally" off), in the Stratus folder.
                  null = none.
                '';
              };
            };
          }
        )
      );
    };
  };
}
