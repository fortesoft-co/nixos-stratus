# Backups on stratus: a failed unit (an item, a copy, a prune, a check, a
# repository that won't open, sanoid snapshotting a dataset, the backup
# server) alerts at once through firn's unit alerts, with its journal, on
# the `alerts-backups` topic. A backup server here is served under its own
# name, LAN-only unless public. What Prometheus watches is monitoring.nix's.
{
  config,
  lib,
  ...
}:
with lib;
let
  cfg = config.services.stratus.backups;
  srv = cfg.server;
  stratus = config.services.stratus;

  items = attrNames (filterAttrs (_: i: i.enable) cfg.items);
  repos = attrNames cfg.repositories;
  copies = attrNames (filterAttrs (_: r: r.copyFrom != null) cfg.repositories);
  pruned = attrNames (filterAttrs (_: r: !r.appendOnly) cfg.repositories);
  # Snapshots of repositories' datasets, or of the server's clients'.
  sanoid =
    any (r: r.zfs.dataset != null) (attrValues cfg.repositories)
    || any (c: c.zfs.snapshots.enable) (attrValues srv.clients);
  serverPruned = attrNames (filterAttrs (_: c: c.repositoryPasswordFile != null) srv.clients);
  serverUnits = [
    "restic-rest-server.service"
    "stratus-backups-server-setup.service"
  ]
  ++ optional (cfg.metricsDir != null) "stratus-backups-server-metrics.service"
  ++ concatMap (c: [
    "stratus-backups-server-prune-${c}.service"
    "stratus-backups-server-check-${c}.service"
  ]) serverPruned;
  units =
    map (n: "stratus-backup-${n}.service") items
    ++ map (n: "stratus-backups-${n}.service") (
      map (r: "init-${r}") repos
      ++ map (r: "check-${r}") repos
      ++ map (r: "prune-${r}") pruned
      ++ map (r: "copy-${r}") copies
    );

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
      services.firn.alerts.units =
        optionals cfg.enable units ++ optionals srv.enable serverUnits ++ optional sanoid "sanoid.service";
      services.stratus.ntfy.alerts.routes.backups = {
        units = [
          "stratus-backup-*"
          "stratus-backups-*"
        ]
        ++ optional sanoid "sanoid.service"
        ++ optional srv.enable "restic-rest-server.service";
        watch = [ "backups" ];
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
  ]);
}
