# Backups on stratus, watched: a failed unit (an item, a copy, a prune, a
# check, a repository that won't open, sanoid snapshotting a repository's
# dataset) alerts at once through firn's unit alerts, with its journal;
# Prometheus alerts when an item or a copy has gone stale (including one
# that never ran) and when a repository is over its budget. All of it on
# the `alerts-backups` topic, and a Grafana "Backups" dashboard.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.stratus.backups;
  mon = config.services.stratus.monitoring;
  inherit (import ../../lib/defaults.nix { inherit lib; }) stratusDefault;
  d = import ../monitoring/dashboards.nix { inherit lib pkgs; };

  items = attrNames (filterAttrs (_: i: i.enable) cfg.items);
  repos = attrNames cfg.repositories;
  copies = attrNames (filterAttrs (_: r: r.copyFrom != null) cfg.repositories);
  pruned = attrNames (filterAttrs (_: r: !r.appendOnly) cfg.repositories);
  # Snapshots of repositories' datasets.
  sanoid = any (r: r.zfs.dataset != null) (attrValues cfg.repositories);
  units =
    map (n: "backup-${n}.service") items
    ++ map (n: "backups-${n}.service") (
      map (r: "init-${r}") repos
      ++ map (r: "check-${r}") repos
      ++ map (r: "prune-${r}") pruned
      ++ map (r: "copy-${r}") copies
    )
    ++ optional sanoid "sanoid.service";

  rule = alert: severity: expr: summary: description: {
    inherit alert expr;
    labels.severity = severity;
    annotations = { inherit summary description; };
  };

  # A backup's age: since its last success, or since it was declared when
  # it never worked.
  age = "time() - (stratus_backup_last_success_timestamp_seconds or stratus_backup_declared_timestamp_seconds)";
  copyAge = "time() - (stratus_backup_copy_last_success_timestamp_seconds or stratus_backup_copy_declared_timestamp_seconds)";
in
{
  config = mkIf (config.services.stratus.enable && cfg.enable) (mkMerge [
    {
      services.firn.alerts.units = units;
      services.stratus.ntfy.alerts.routes.backups = {
        units = [
          "backup-*"
          "backups-*"
        ]
        ++ optional sanoid "sanoid.service";
        watch = [ "backups" ];
      };

      services.stratus.monitoring.watch.backups = {
        rules = [
          (rule "BackupStale" "warning" "${age} > on(item) group_left() stratus_backup_stale_after_seconds"
            "{{ $labels.item }} isn't being backed up to {{ $labels.repository }}"
            "{{ $labels.item }} hasn't backed up to {{ $labels.repository }} for {{ $value | humanizeDuration }}. `journalctl -u backup-{{ $labels.item }}` says why."
          )
          (rule "BackupCopyBehind" "warning"
            "${copyAge} > on(repository) group_left() stratus_backup_copy_stale_after_seconds"
            "The copy to {{ $labels.repository }} is behind"
            "Nothing has been copied from {{ $labels.from }} to {{ $labels.repository }} for {{ $value | humanizeDuration }}. `journalctl -u backups-copy-{{ $labels.repository }}` says why."
          )
          (rule "BackupOverBudget" "warning"
            "stratus_backup_repository_size_bytes > on(repository) stratus_backup_repository_budget_bytes"
            "{{ $labels.repository }} is over its budget"
            "{{ $labels.repository }} holds {{ $value | humanize1024 }}B, more than its budget. Backups carry on; shorten its retention, take fewer tiers there, or raise the budget."
          )
        ];
        dashboard = d.dashboard {
          uid = "stratus-backups";
          title = "Backups";
          panels = [
            (d.table {
              title = "Since the last backup";
              width = 12;
              height = 10;
              unit = "s";
              queries = [
                {
                  expr = age;
                  instant = true;
                }
              ];
              extra.transformations = [
                {
                  id = "organize";
                  options.excludeByName = {
                    Time = true;
                    __name__ = true;
                    instance = true;
                    job = true;
                  };
                  options.renameByName.Value = "since the last backup";
                }
              ];
            })
            (d.table {
              title = "Since the last copy";
              width = 12;
              height = 10;
              unit = "s";
              queries = [
                {
                  expr = copyAge;
                  instant = true;
                }
              ];
              extra.transformations = [
                {
                  id = "organize";
                  options.excludeByName = {
                    Time = true;
                    __name__ = true;
                    instance = true;
                    job = true;
                  };
                  options.renameByName.Value = "since the last copy";
                }
              ];
            })
            (d.timeseries {
              title = "Time taken";
              unit = "s";
              width = 12;
              queries = [
                {
                  expr = "stratus_backup_duration_seconds";
                  legend = "{{item}} → {{repository}}";
                }
              ];
            })
            (d.timeseries {
              title = "Data added";
              unit = "bytes";
              width = 12;
              queries = [
                {
                  expr = "stratus_backup_data_added_bytes";
                  legend = "{{item}} → {{repository}}";
                }
              ];
            })
            (d.timeseries {
              title = "Repository size, and budget";
              unit = "bytes";
              width = 24;
              queries = [
                {
                  expr = "stratus_backup_repository_size_bytes";
                  legend = "{{repository}}";
                }
                {
                  expr = "stratus_backup_repository_budget_bytes";
                  legend = "{{repository}} budget";
                }
              ];
            })
          ];
        };
      };
    }

    # Its metrics where the host's node exporter reads them.
    (mkIf (mon.enable && mon.watch.host.enable) {
      services.stratus.backups.metricsDir = stratusDefault mon.textfileDir;
    })
  ]);
}
