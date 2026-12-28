# Backups' entry in services.stratus.monitoring.watch: stale items and
# copies (including ones that never ran), repositories over budget, disks
# holding backups filling up, clients of a backup server gone silent; the
# Grafana "Backups" dashboard; and the backups' metrics where the node
# exporter reads them. Only with monitoring on.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.stratus.backups;
  srv = cfg.server;
  mon = config.services.stratus.monitoring;
  inherit (import ../../lib/defaults.nix { inherit lib; }) stratusDefault;
  d = import ../monitoring/dashboards.nix { inherit lib pkgs; };

  rule = alert: severity: expr: summary: description: {
    inherit alert expr;
    labels.severity = severity;
    annotations = { inherit summary description; };
  };

  # A backup's age: since its last success, or since it was declared when
  # it never worked.
  age = "time() - (stratus_backup_last_success_timestamp_seconds or stratus_backup_declared_timestamp_seconds)";
  copyAge = "time() - (stratus_backup_copy_last_success_timestamp_seconds or stratus_backup_copy_declared_timestamp_seconds)";
  # A client's silence: since its newest snapshot, or since it was declared.
  clientAge = "time() - (stratus_backup_server_last_snapshot_timestamp_seconds or stratus_backup_server_declared_timestamp_seconds)";
  # The share free on each disk holding backups (a repository on this host,
  # a client's on the server); a ZFS dataset with a quota counts it as its
  # size.
  storageFree = "max by (mountpoint) (node_filesystem_avail_bytes / node_filesystem_size_bytes) * on(mountpoint) group_right() stratus_backup_storage_info";

  hidden = {
    Time = true;
    __name__ = true;
    instance = true;
    job = true;
  };
  since = title: expr: column: {
    inherit title;
    width = 12;
    height = 10;
    unit = "s";
    queries = [
      {
        inherit expr;
        instant = true;
      }
    ];
    extra.transformations = [
      {
        id = "organize";
        options.excludeByName = hidden;
        options.renameByName.Value = column;
      }
    ];
  };
in
{
  config =
    mkIf (config.services.stratus.enable && (cfg.enable || srv.enable) && mon.enable)
      (mkMerge [
        {
          services.stratus.monitoring.watch.backups = {
            rules = [
              (
                (rule "BackupSpaceLow" "warning" "${storageFree} < 0.20"
                  "{{ with $labels.client }}{{ . }}'s backups are{{ else }}{{ $labels.repository }} is{{ end }} on a disk over 80% full"
                  "{{ $labels.mountpoint }} has {{ $value | humanizePercentage }} free (for a client with a quota: of its quota). When it's full, backups there fail: make room, shorten retention, or raise the quota."
                )
                // {
                  for = "10m";
                }
              )
            ]
            ++ optionals cfg.enable [
              (rule "BackupStale" "warning" "${age} > on(item) group_left() stratus_backup_stale_after_seconds"
                "{{ $labels.item }} isn't being backed up to {{ $labels.repository }}"
                "{{ $labels.item }} hasn't backed up to {{ $labels.repository }} for {{ $value | humanizeDuration }}. `journalctl -u stratus-backup-{{ $labels.item }}` says why."
              )
              (rule "BackupCopyBehind" "warning"
                "${copyAge} > on(repository) group_left() stratus_backup_copy_stale_after_seconds"
                "The copy to {{ $labels.repository }} is behind"
                "Nothing has been copied from {{ $labels.from }} to {{ $labels.repository }} for {{ $value | humanizeDuration }}. `journalctl -u stratus-backups-copy-{{ $labels.repository }}` says why."
              )
              (rule "BackupOverBudget" "warning"
                "stratus_backup_repository_size_bytes > on(repository) stratus_backup_repository_budget_bytes"
                "{{ $labels.repository }} is over its budget"
                "{{ $labels.repository }} holds {{ $value | humanize1024 }}B, more than its budget. Backups carry on; shorten its retention, take fewer tiers there, or raise the budget."
              )
            ]
            ++ optionals srv.enable [
              (rule "BackupClientSilent" "warning"
                "${clientAge} > on(client) group_left() stratus_backup_server_stale_after_seconds"
                "{{ $labels.client }} isn't backing up here"
                "No snapshot from {{ $labels.client }} has arrived for {{ $value | humanizeDuration }}. Its own backup units say why, on it."
              )
            ];
            dashboard = d.dashboard {
              uid = "stratus-backups";
              title = "Backups";
              panels =
                optionals cfg.enable [
                  (d.table (since "Since the last backup" age "since the last backup"))
                  (d.table (since "Since the last copy" copyAge "since the last copy"))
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
                ]
                ++ optionals srv.enable [
                  (d.table (since "Clients: since the last snapshot" clientAge "since the last snapshot"))
                  (d.timeseries {
                    title = "Clients: stored, and quota";
                    unit = "bytes";
                    width = 12;
                    queries = [
                      {
                        expr = "stratus_backup_server_used_bytes";
                        legend = "{{client}}";
                      }
                      {
                        expr = "stratus_backup_server_quota_bytes";
                        legend = "{{client}} quota";
                      }
                    ];
                  })
                ];
            };
          };
        }

        # Its metrics where the host's node exporter reads them.
        (mkIf mon.watch.host.enable {
          services.stratus.backups.metricsDir = stratusDefault mon.textfileDir;
        })
      ]);
}
