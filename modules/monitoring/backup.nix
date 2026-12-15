# Monitoring's backup items (services.stratus.backups.items), backed up
# when backups are on:
#   grafana       Grafana's database (people, preferences, what they made),
#                 copied consistently while it runs
#   alertmanager  silences and what was already notified: stopped for
#                 the second its backup takes, as it writes them to disk
#                 only now and then, and when it stops (Prometheus sends
#                 alerts again meanwhile)
#   prometheus    the metrics history; off unless turned on
#                 (items.prometheus.enable): big, churning, and rebuilt
#                 by collecting again. A snapshot through Prometheus's
#                 admin API, which is then on, on loopback like the rest.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.stratus.monitoring;
  stratus = config.services.stratus;
  grafana = config.services.grafana;
  prometheus = config.services.prometheus;
  steps = import ../../lib/backups.nix { inherit lib pkgs; };

  grafanaDb = grafana.settings.database.path;
  grafanaSqlite = (grafana.settings.database.type or "sqlite3") == "sqlite3";

  # Left in /var/lib, Alertmanager's folder is a DynamicUser's.
  alertmanagerDir =
    if stratus.stateDir != null then "${stratus.stateDir}/alertmanager" else "/var/lib/private/alertmanager";
  relocated = stratus.stateDir != null;

  promData =
    if stratus.stateDir != null then
      "${stratus.stateDir}/prometheus/data"
    else
      "/var/lib/${prometheus.stateDir}/data";
  promSnapshot = "${promData}/snapshots/stratus-backup";
  promOn = config.services.stratus.backups.enable && config.services.stratus.backups.items.prometheus.enable;
in
{
  config = mkIf cfg.enable (mkMerge [
    {
      services.stratus.backups.items = {
        grafana = mkIf grafanaSqlite {
          tier = "critical";
          prepare = steps.sqliteDump grafanaDb "grafana.db";
          restore = steps.sqliteRestore grafanaDb "grafana.db";
          units = [ "grafana.service" ];
        };

        alertmanager = {
          tier = "standard";
          paths = [ alertmanagerDir ];
          restore = optionalString relocated (steps.chownTo "alertmanager:alertmanager" [ alertmanagerDir ]);
          units = [ "alertmanager.service" ];
          stopUnits = [ "alertmanager.service" ];
        };

        prometheus = {
          enable = mkDefault false;
          tier = "bulk";
          # Prometheus's own snapshot (hard links into its data, so quick
          # and small), under a fixed name: the one from the last backup
          # stays until the next.
          prepare = ''
            dir=${promData}/snapshots
            rm -rf ${promSnapshot}
            if ! out=$(${pkgs.curl}/bin/curl -sS --fail-with-body -XPOST \
              http://127.0.0.1:${toString cfg.ports.prometheus}/api/v1/admin/tsdb/snapshot 2>&1); then
              echo "Prometheus made no snapshot: $out" >&2
              exit 1
            fi
            name=$(${pkgs.jq}/bin/jq -er .data.name <<<"$out")
            mv "$dir/$name" ${promSnapshot}
          '';
          paths = [ promSnapshot ];
          # The snapshot becomes Prometheus's data again; its write-ahead
          # log and anything newer go.
          restore = ''
            find ${promData} -mindepth 1 -maxdepth 1 ! -name snapshots -exec rm -rf {} +
            cp -al ${promSnapshot}/. ${promData}/
            ${steps.chownTo "prometheus:prometheus" [ promData ]}
          '';
          units = [ "prometheus.service" ];
        };
      };
    }

    (mkIf promOn {
      services.prometheus.extraFlags = [ "--web.enable-admin-api" ];
    })
  ]);
}
