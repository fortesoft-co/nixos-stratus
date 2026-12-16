# Backups on stratus, watched: a failed unit (an item, a copy, a prune, a
# check, a repository that won't open, sanoid snapshotting a repository's
# dataset) alerts at once through firn's unit alerts, with its journal;
# Prometheus alerts when an item or a copy has gone stale (including one
# that never ran) and when a repository is over its budget. All of it on
# the `alerts-backups` topic, and a Grafana "Backups" dashboard.
#
# A backup server here is served under its own name (LAN-only unless
# public), and watched the same way: its units, a client gone silent, a
# client near its quota.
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
  stratus = config.services.stratus;
  mon = config.services.stratus.monitoring;
  inherit (import ../../lib/defaults.nix { inherit lib; }) stratusDefault;
  d = import ../monitoring/dashboards.nix { inherit lib pkgs; };

  items = attrNames (filterAttrs (_: i: i.enable) cfg.items);
  repos = attrNames cfg.repositories;
  copies = attrNames (filterAttrs (_: r: r.copyFrom != null) cfg.repositories);
  pruned = attrNames (filterAttrs (_: r: !r.appendOnly) cfg.repositories);
  # Snapshots of repositories' datasets.
  sanoid = any (r: r.zfs.dataset != null) (attrValues cfg.repositories);
  serverPruned = attrNames (filterAttrs (_: c: c.repositoryPasswordFile != null) srv.clients);
  serverUnits = [
    "restic-rest-server.service"
    "backups-server-setup.service"
  ]
  ++ optional (cfg.metricsDir != null) "backups-server-metrics.service"
  ++ concatMap (c: [
    "backups-server-prune-${c}.service"
    "backups-server-check-${c}.service"
  ]) serverPruned;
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
  # A client's silence: since its newest snapshot, or since it was declared.
  clientAge = "time() - (stratus_backup_server_last_snapshot_timestamp_seconds or stratus_backup_server_declared_timestamp_seconds)";
  clientShare = "stratus_backup_server_used_bytes / stratus_backup_server_quota_bytes";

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

  port = toInt (last (splitString ":" srv.listenAddress));
in
{
  options.services.stratus.backups.server = {
    domain = mkOption {
      type = types.str;
      default = "backups.${stratus.domain}";
      defaultText = literalExpression ''"backups.''${services.stratus.domain}"'';
      description = "Name the backup server is served under, with TLS.";
    };
    public = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Reachable from the internet too, for clients elsewhere. Off: the
        LAN only.
      '';
    };
  };

  config = mkIf (stratus.enable && (cfg.enable || srv.enable)) (mkMerge [
    {
      services.firn.alerts.units = optionals cfg.enable units ++ optionals srv.enable serverUnits;
      services.stratus.ntfy.alerts.routes.backups = {
        units = [
          "backup-*"
          "backups-*"
        ]
        ++ optional sanoid "sanoid.service"
        ++ optional srv.enable "restic-rest-server.service";
        watch = [ "backups" ];
      };

      services.stratus.monitoring.watch.backups = {
        rules =
          optionals cfg.enable [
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
          ]
          ++ optionals srv.enable [
            (rule "BackupClientSilent" "warning"
              "${clientAge} > on(client) group_left() stratus_backup_server_stale_after_seconds"
              "{{ $labels.client }} isn't backing up here"
              "No snapshot from {{ $labels.client }} has arrived for {{ $value | humanizeDuration }}. Its own backup units say why, on it."
            )
            (
              (rule "BackupClientNearQuota" "warning" "${clientShare} > 0.8"
                "{{ $labels.client }} is near its quota"
                "{{ $labels.client }} uses {{ $value | humanizePercentage }} of its quota. At the quota its backups fail: raise it, or shorten the client's retention here."
              )
              // {
                for = "15m";
              }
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

    (mkIf srv.enable {
      services.firn.web.vhosts.${srv.domain} = {
        inherit port;
        inherit (srv) public;
        tls = true;
        # Packs of several MiB each, streamed through; long uploads.
        rootExtraConfig = ''
          proxy_buffering off;
          proxy_request_buffering off;
          client_max_body_size 0;
          proxy_read_timeout 10m;
          proxy_send_timeout 10m;
        '';
      };
    })

    # Its metrics where the host's node exporter reads them.
    (mkIf (mon.enable && mon.watch.host.enable) {
      services.stratus.backups.metricsDir = stratusDefault mon.textfileDir;
    })
  ]);
}
