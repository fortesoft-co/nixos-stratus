# Backups with restic, on any NixOS host: reads nothing from the
# foundation or the apps (stratus's wiring sits next to this folder).
#
# Units, per name:
#   backup-<item>.service            backs one item up to its repositories
#   backups-job-<job>.{timer,service} starts a job's items, one after another
#   backups-init-<repo>.service       creates and opens a repository
#   backups-prune-<repo>.{timer,service}  forgets by retention, prunes
#   backups-check-<repo>.{timer,service}  checks the repository
#
# And backup-restore, the command that puts an item back.
#
# A job's items are ordered with After= only: one failing never stops the
# next. Nothing touches a repository whose disk isn't mounted.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.stratus.backups;
  items = filterAttrs (_: i: i.enable) cfg.items;

  script = ./backup.py;
  python = pkgs.python3.interpreter;

  passwordOf = name: d: if d.passwordFile != null then d.passwordFile else "${cfg.keysDir}/${name}";

  repoSpec = name: d: {
    inherit name;
    inherit (d) mountPoint retention;
    repository = d.path;
    passwordFile = passwordOf name d;
    generated = d.passwordFile == null;
    recoveryKeyFile = cfg.recoveryKeyFile;
    readDataSubset = d.check.readDataSubset;
  };

  common = {
    restic = getExe cfg.package;
    cacheDir = "/var/cache/stratus-backups";
    inherit (cfg) stateDir metricsDir;
    preRestoreKeep = cfg.safetyBackupRetention;
  };

  specFile = kind: name: value: pkgs.writeText "backup-${kind}-${name}.json" (builtins.toJSON (common // value));

  prepareScript =
    name: item:
    if item.prepare == "" then
      null
    else
      toString (
        pkgs.writeShellScript "backup-${name}-prepare" ''
          set -euo pipefail
          ${item.prepare}
        ''
      );

  restoreScript =
    name: item:
    if item.restore == "" then
      null
    else
      toString (
        pkgs.writeShellScript "backup-${name}-restore" ''
          set -euo pipefail
          ${item.restore}
        ''
      );

  itemData = name: item: {
    inherit name;
    inherit (item)
      paths
      tier
      exclude
      include
      maxFileSize
      excludeIfPresent
      stopUnits
      units
      repositories
      ;
    prepare = prepareScript name item;
    restore = restoreScript name item;
    repos = map (d: repoSpec d cfg.repositories.${d}) item.repositories;
  };

  itemSpec = name: item: specFile "item" name { item = itemData name item; };

  # Every item, for backup-restore.
  allSpec = specFile "restore" "all" {
    items = mapAttrs itemData items;
    order = concatMap itemsOf (attrNames cfg.jobs);
  };

  restoreCommand = pkgs.writeShellApplication {
    name = "backup-restore";
    runtimeInputs = [
      cfg.package
      pkgs.rsync
      pkgs.systemd
      pkgs.coreutils
    ];
    text = ''exec ${python} -I ${script} restore ${allSpec} "$@"'';
  };

  repoFile = kind: name: d: specFile kind name { repo = repoSpec name d; };

  run = mode: file: "${python} -I ${script} ${mode} ${file}";

  # Local repositories an item writes to: waited for, not required, so a
  # repository whose disk is missing fails only itself.
  repoPaths = item: map (d: cfg.repositories.${d}.path) item.repositories;

  # A job's items in a fixed order (by name), each after the one before.
  itemsOf = job: sort lessThan (attrNames (filterAttrs (_: i: i.job == job) items));
  previous =
    name: item:
    let
      order = itemsOf item.job;
      idx = lists.findFirstIndex (n: n == name) null order;
    in
    if idx == 0 then [ ] else [ "backup-${elemAt order (idx - 1)}.service" ];

  serviceDefaults = {
    path = [
      cfg.package
      pkgs.systemd
      pkgs.coreutils
    ];
    serviceConfig = {
      Type = "oneshot";
      UMask = "0077";
      CacheDirectory = "stratus-backups";
      CacheDirectoryMode = "0700";
    };
  };

  timer = calendar: extra: {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = calendar;
    }
    // extra;
  };

  badNames = filter (n: builtins.match "[a-z0-9][a-z0-9-]*" n == null) (
    attrNames items ++ attrNames cfg.repositories ++ attrNames cfg.jobs
  );
  unknownRepos = unique (
    concatMap (i: filter (d: !(cfg.repositories ? ${d})) i.repositories) (attrValues items)
  );
  unknownJobs = unique (
    filter (j: !(cfg.jobs ? ${j})) (map (i: i.job) (attrValues items))
  );
  noRepos = attrNames (filterAttrs (_: i: i.repositories == [ ]) items);
  noPaths = attrNames (filterAttrs (_: i: i.paths == [ ] && i.prepare == "") items);
in
{
  imports = [ ./options.nix ];

  config = mkIf cfg.enable {
    services.stratus.backups.jobs.nightly = { };

    assertions = [
      {
        assertion = badNames == [ ];
        message = "services.stratus.backups: item, repository and job names take lowercase letters, digits and -: ${concatStringsSep ", " badNames}.";
      }
      {
        assertion = unknownRepos == [ ];
        message = "services.stratus.backups.items: no such repository: ${concatStringsSep ", " unknownRepos}.";
      }
      {
        assertion = unknownJobs == [ ];
        message = "services.stratus.backups.items: no such job: ${concatStringsSep ", " unknownJobs}.";
      }
      {
        assertion = noRepos == [ ];
        message = "services.stratus.backups.items: ${concatStringsSep ", " noRepos} go to no repository: declare one in services.stratus.backups.repositories.";
      }
      {
        assertion = noPaths == [ ];
        message = "services.stratus.backups.items: ${concatStringsSep ", " noPaths} have no paths and no prepare step.";
      }
    ];

    warnings = optional (cfg.recoveryKeyFile == null && cfg.repositories != { }) ''
      services.stratus.backups.recoveryKeyFile is not set: the repositories open only with
      passwords kept on this host, so losing the host loses the backups. Set a recovery
      secret, and keep a copy of it somewhere else.'';

    environment.systemPackages = [
      cfg.package
      restoreCommand
    ];

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0700 root root -"
      "d ${cfg.keysDir} 0700 root root -"
    ]
    ++ optional (cfg.metricsDir != null) "d ${cfg.metricsDir} 0755 root root -";

    systemd.services = mkMerge [
      (mapAttrs' (
        name: d:
        nameValuePair "backups-init-${name}" (recursiveUpdate serviceDefaults {
          description = "Create and open the backup repository ${name}";
          wantedBy = [ "multi-user.target" ];
          after = [ "local-fs.target" ];
          unitConfig.RequiresMountsFor = [ d.path ];
          serviceConfig.RemainAfterExit = true;
          script = run "init" (repoFile "init" name d);
          restartTriggers = [ (repoFile "init" name d) ];
        })
      ) cfg.repositories)

      (mapAttrs' (
        name: item:
        nameValuePair "backup-${name}" (recursiveUpdate serviceDefaults {
          description = "Back up ${name}";
          wants = map (d: "backups-init-${d}.service") item.repositories;
          after = map (d: "backups-init-${d}.service") item.repositories ++ previous name item;
          unitConfig = {
            RequiresMountsFor = item.paths;
            WantsMountsFor = repoPaths item;
          };
          restartIfChanged = false;
          script = run "item" (itemSpec name item);
        })
      ) items)

      (mapAttrs' (
        name: _:
        nameValuePair "backups-job-${name}" {
          description = "Start the ${name} backup job's items";
          serviceConfig.Type = "oneshot";
          restartIfChanged = false;
          script =
            let
              units = map (i: "backup-${i}.service") (itemsOf name);
            in
            if units == [ ] then
              "echo 'no items in this job'"
            else
              "${pkgs.systemd}/bin/systemctl start --no-block ${concatStringsSep " " units}";
        }
      ) cfg.jobs)

      (mapAttrs' (
        name: d:
        nameValuePair "backups-prune-${name}" (recursiveUpdate serviceDefaults {
          description = "Forget old snapshots and prune the backup repository ${name}";
          requires = [ "backups-init-${name}.service" ];
          after = [ "backups-init-${name}.service" ];
          unitConfig.RequiresMountsFor = [ d.path ];
          restartIfChanged = false;
          script = run "prune" (repoFile "prune" name d);
        })
      ) cfg.repositories)

      (mapAttrs' (
        name: d:
        nameValuePair "backups-check-${name}" (recursiveUpdate serviceDefaults {
          description = "Check the backup repository ${name}";
          requires = [ "backups-init-${name}.service" ];
          after = [ "backups-init-${name}.service" ];
          unitConfig.RequiresMountsFor = [ d.path ];
          restartIfChanged = false;
          script = run "check" (repoFile "check" name d);
        })
      ) cfg.repositories)
    ];

    systemd.timers = mkMerge [
      (mapAttrs' (
        name: job:
        nameValuePair "backups-job-${name}" (
          timer job.schedule {
            Persistent = job.persistent;
            RandomizedDelaySec = job.randomizedDelay;
          }
        )
      ) (filterAttrs (name: _: itemsOf name != [ ]) cfg.jobs))
      (mapAttrs' (
        name: d: nameValuePair "backups-prune-${name}" (timer d.prune.schedule { })
      ) cfg.repositories)
      (mapAttrs' (
        name: d: nameValuePair "backups-check-${name}" (timer d.check.schedule { })
      ) cfg.repositories)
    ];
  };
}
