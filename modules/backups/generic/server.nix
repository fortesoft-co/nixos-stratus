# The private backup server (services.stratus.backups.server): restic's
# REST server with one private, append-only repository per client, placed
# in a folder or a ZFS dataset of its own with a quota; pruned and checked
# here, as the server's user, by the clients' retention.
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

  python = pkgs.python3.interpreter;
  user = "restic";
  clientDir = name: "${srv.dataDir}/${name}";
  accounts = "${srv.stateDir}/accounts";
  passwordOf =
    name: c: if c.passwordFile != null then c.passwordFile else "${srv.stateDir}/keys/${name}";
  pruned = filterAttrs (_: c: c.repositoryPasswordFile != null) srv.clients;
  withDataset = filterAttrs (_: c: c.zfs.dataset != null) srv.clients;
  zfs = optional (withDataset != { }) config.boot.zfs.package;

  # The same units as the repositories' (backup.py's prune and check).
  seconds =
    d:
    let
      units = {
        y = 365 * 86400;
        m = 30 * 86400;
        w = 7 * 86400;
        d = 86400;
        h = 3600;
      };
      parts = builtins.split "([0-9]+)([ymwdh])" d;
    in
    foldl' (acc: p: if isList p then acc + toInt (elemAt p 0) * units.${elemAt p 1} else acc) 0 parts;

  spec = pkgs.writeText "backup-server.json" (
    builtins.toJSON {
      inherit (srv) dataDir stateDir;
      inherit user accounts;
      group = user;
      inherit (cfg) metricsDir;
      htpasswd = "${pkgs.apacheHttpd}/bin/htpasswd";
      clients = mapAttrs (name: c: {
        inherit name;
        dir = clientDir name;
        passwordFile = passwordOf name c;
        generated = c.passwordFile == null;
        inherit (c.zfs) dataset quota reservation;
        staleAfter = seconds c.staleAfter;
      }) srv.clients;
    }
  );
  run = mode: file: "${python} -I ${./server.py} ${mode} ${file}";

  # A client's repository, for backup.py: local, opened with the password
  # systemd hands the unit (readable by the unit's user alone).
  repoFile =
    kind: name: c:
    pkgs.writeText "backup-server-${kind}-${name}.json" (
      builtins.toJSON {
        restic = getExe cfg.package;
        cacheDir = "/var/cache/stratus-backup-server";
        inherit (srv) stateDir;
        metricsDir = null;
        preRestoreKeep = cfg.safetyBackupRetention;
        repo = {
          name = "client ${name}";
          repository = clientDir name;
          local = true;
          mountPoint = null;
          passwordFile = "/run/credentials/stratus-backups-server-${kind}-${name}.service/password";
          generated = false;
          recoveryKeyFile = null;
          environmentFile = null;
          limitUpload = null;
          from = null;
          zfsDataset = c.zfs.dataset;
          inherit (c) retention;
          maxUnused = c.prune.maxUnused;
          readDataSubset = c.check.readDataSubset;
        };
      }
    );

  maintenance =
    kind: name: c: extra:
    nameValuePair "stratus-backups-server-${kind}-${name}" (
      recursiveUpdate {
        wants = [ "stratus-backups-server-setup.service" ];
        after = [ "stratus-backups-server-setup.service" ];
        unitConfig.RequiresMountsFor = [ (clientDir name) ];
        path = [ cfg.package ] ++ zfs;
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          User = user;
          Group = user;
          UMask = "0027";
          LoadCredential = "password:${c.repositoryPasswordFile}";
          CacheDirectory = "stratus-backup-server";
          CacheDirectoryMode = "0700";
        };
        script = "${python} -I ${./backup.py} ${kind} ${repoFile kind name c}";
      } extra
    );

  timer = calendar: {
    wantedBy = [ "timers.target" ];
    timerConfig.OnCalendar = calendar;
  };

  badNames = filter (n: builtins.match "[a-z0-9][a-z0-9-]*" n == null) (attrNames srv.clients);
  limitsWithoutDataset = attrNames (
    filterAttrs (
      _: c:
      c.zfs.dataset == null
      && (c.zfs.quota != null || c.zfs.reservation != null || c.zfs.snapshots.enable)
    ) srv.clients
  );
  snapshotted = filterAttrs (_: c: c.zfs.dataset != null && c.zfs.snapshots.enable) srv.clients;

  datasets = map (c: c.zfs.dataset) (attrValues withDataset);
  sharedDatasets = unique (filter (ds: count (x: x == ds) datasets > 1) datasets);
in
{
  config = mkIf srv.enable {
    assertions = [
      {
        assertion = badNames == [ ];
        message = "services.stratus.backups.server.clients: names take lowercase letters, digits and -: ${concatStringsSep ", " badNames}.";
      }
      {
        assertion = limitsWithoutDataset == [ ];
        message = "services.stratus.backups.server.clients: ${concatStringsSep ", " limitsWithoutDataset}: zfs.quota, zfs.reservation and zfs.snapshots need zfs.dataset.";
      }
      {
        assertion = withDataset == { } || config.boot.zfs.enabled;
        message = "services.stratus.backups.server.clients: ${concatStringsSep ", " (attrNames withDataset)} have ZFS datasets, but ZFS isn't enabled (boot.supportedFilesystems.zfs).";
      }
      {
        assertion = sharedDatasets == [ ];
        message = "services.stratus.backups.server.clients: ${concatStringsSep ", " sharedDatasets} hold more than one client: give each its own dataset.";
      }
    ];

    warnings = optional (srv.appendOnly && pruned != srv.clients) ''
      services.stratus.backups.server: ${concatStringsSep ", " (attrNames (removeAttrs srv.clients (attrNames pruned)))}
      have no repositoryPasswordFile, so nothing prunes them: append-only, their repositories
      only grow.'';

    # Each client's dataset alone, every period given (sanoid's own defaults
    # would keep more).
    services.sanoid = mkIf (snapshotted != { }) {
      enable = true;
      datasets = mapAttrs' (
        _: c:
        nameValuePair c.zfs.dataset {
          autosnap = true;
          autoprune = true;
          recursive = false;
          frequently = 0;
          inherit (c.zfs.snapshots) hourly daily monthly;
          weekly = 0;
          yearly = 0;
        }
      ) snapshotted;
    };

    services.restic.server = {
      enable = true;
      inherit (srv) listenAddress dataDir appendOnly;
      privateRepos = true;
      htpasswd-file = accounts;
    };

    # Passed through, not listed: the server's user to its accounts and
    # repositories, the node exporter to each client's dataset (its free
    # space, for the disk alerts). Each repository stays the server's alone.
    systemd.tmpfiles.rules = [
      "d ${srv.stateDir} 0711 root root -"
      "d ${srv.stateDir}/keys 0700 root root -"
    ];
    users.users.${user}.homeMode = "711";

    systemd.services = mkMerge [
      {
        stratus-backups-server-setup = {
          description = "Set up the backup server's clients";
          # Wanted, not required: a client whose dataset is missing fails
          # this unit, and the others still sign in.
          wantedBy = [
            "multi-user.target"
            "restic-rest-server.service"
          ];
          before = [ "restic-rest-server.service" ];
          after = [
            "local-fs.target"
            "systemd-tmpfiles-setup.service"
          ]
          ++ optional config.boot.zfs.enabled "zfs-mount.service";
          path = zfs;
          restartTriggers = [ spec ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            UMask = "0077";
          };
          # The server reads its accounts when it starts.
          script = ''
            status=0
            ${run "setup" spec} || status=$?
            systemctl try-restart --no-block restic-rest-server.service
            exit $status
          '';
        };

        restic-rest-server.unitConfig.RequiresMountsFor = [ srv.dataDir ];
      }

      (optionalAttrs (cfg.metricsDir != null) {
        stratus-backups-server-metrics = {
          description = "Write the backup server's metrics";
          wantedBy = [ "multi-user.target" ];
          after = [ "stratus-backups-server-setup.service" ];
          path = zfs;
          restartTriggers = [ spec ];
          serviceConfig = {
            Type = "oneshot";
            UMask = "0022";
          };
          script = run "metrics" spec;
        };
      })

      # While pruning, the quota is lifted: a prune writes the data it
      # keeps before deleting the rest, and a client at its quota would
      # otherwise never get space back.
      (mapAttrs' (
        name: c:
        maintenance "prune" name c (
          optionalAttrs (c.zfs.dataset != null && c.zfs.quota != null) {
            serviceConfig = {
              ExecStartPre = "+${config.boot.zfs.package}/bin/zfs set refquota=none ${c.zfs.dataset}";
              ExecStopPost = "+${config.boot.zfs.package}/bin/zfs set refquota=${c.zfs.quota} ${c.zfs.dataset}";
            };
          }
          // {
            description = "Forget old snapshots and prune the backup server's client ${name}";
          }
        )
      ) pruned)

      (mapAttrs' (
        name: c: maintenance "check" name c { description = "Check the backup server's client ${name}"; }
      ) pruned)
    ];

    systemd.timers = mkMerge [
      (optionalAttrs (cfg.metricsDir != null) {
        stratus-backups-server-metrics = {
          wantedBy = [ "timers.target" ];
          timerConfig.OnCalendar = "*:0/15";
        };
      })
      (mapAttrs' (name: c: nameValuePair "stratus-backups-server-prune-${name}" (timer c.prune.schedule)) pruned)
      (mapAttrs' (name: c: nameValuePair "stratus-backups-server-check-${name}" (timer c.check.schedule)) pruned)
    ];
  };
}
