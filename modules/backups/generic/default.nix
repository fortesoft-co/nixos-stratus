# Backups with restic, on any NixOS host: reads nothing from the
# foundation or the apps (stratus's wiring sits next to this folder).
#
# Units, per name:
#   stratus-backup-<item>.service            backs one item up to its repositories
#   stratus-backups-job-<job>.{timer,service} starts a job's items, one after another
#   stratus-backups-init-<repo>.service       creates and opens a repository
#   stratus-backups-copy-<repo>.{timer,service}   copies snapshots into a copy
#   stratus-backups-prune-<repo>.{timer,service}  forgets by retention, prunes
#                                         (none when appendOnly)
#   stratus-backups-check-<repo>.{timer,service}  checks the repository
#
# And stratus-restore, the command that puts an item back.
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
    inherit (d)
      mountPoint
      retention
      environmentFile
      limitUpload
      tiers
      ;
    repository = if d.url != null then d.url else d.path;
    local = d.path != null;
    passwordFile = passwordOf name d;
    generated = d.passwordFile == null;
    recoveryKeyFile = cfg.recoveryKeyFile;
    readDataSubset = d.check.readDataSubset;
    maxUnused = d.prune.maxUnused;
    inherit (d) budget;
    copyStaleAfter = d.copy.staleAfter;
    zfsDataset = d.zfs.dataset;
    ssh =
      if d.ssh.keyFile != null then
        {
          inherit (d.ssh) keyFile rcloneServe;
          # Any name: the file is this repository's alone, so its keys are
          # what's checked, whatever host and port the url gives.
          knownHosts = pkgs.writeText "backups-${name}-known-hosts" (
            concatMapStrings (k: "* ${k}\n") d.ssh.hostKeys
          );
        }
      else
        null;
    # A copy's source: created first, so the copy shares its chunking.
    from = if d.copyFrom != null then repoSpec d.copyFrom cfg.repositories.${d.copyFrom} else null;
  };

  copies = filterAttrs (_: d: d.copyFrom != null) cfg.repositories;
  pruned = filterAttrs (_: d: !d.appendOnly) cfg.repositories;
  takes = d: tier: d.tiers == "all" || elem tier d.tiers;
  # The copies an item's snapshots reach: restorable from there too.
  copiesOf =
    item: attrNames (filterAttrs (_: d: elem d.copyFrom item.repositories && takes d item.tier) copies);

  common = {
    restic = getExe cfg.package;
    cacheDir = "/var/cache/stratus-backups";
    inherit (cfg) stateDir metricsDir;
    preRestoreKeep = cfg.safetyBackupRetention;
  };

  specFile =
    kind: name: value:
    pkgs.writeText "backup-${kind}-${name}.json" (builtins.toJSON (common // value));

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
      inventory
      zfsSnapshot
      ;
    prepare = prepareScript name item;
    restore = restoreScript name item;
    staleAfter = cfg.jobs.${item.job}.staleAfter or "36h";
    repos = map (d: repoSpec d cfg.repositories.${d}) item.repositories;
    copies = map (d: repoSpec d cfg.repositories.${d}) (copiesOf item);
  };

  itemSpec = name: item: specFile "item" name { item = itemData name item; };

  # Every item, for stratus-restore.
  allSpec = specFile "restore" "all" {
    items = mapAttrs itemData items;
    order = concatMap itemsOf (attrNames cfg.jobs);
    repositories = mapAttrs repoSpec cfg.repositories;
  };

  restoreCommand = pkgs.writeShellApplication {
    name = "stratus-restore";
    runtimeInputs = [
      cfg.package
      pkgs.rsync
      pkgs.systemd
      pkgs.coreutils
    ]
    ++ remoteTools
    ++ zfsTools;
    text = ''exec ${python} -I ${script} restore ${allSpec} "$@"'';
  };

  repoFile =
    kind: name: d:
    specFile kind name { repo = repoSpec name d; };

  run = mode: file: "${python} -I ${script} ${mode} ${file}";

  # Local repositories an item writes to: waited for, not required, so a
  # repository whose disk is missing fails only itself.
  repoPaths = item: filter (p: p != null) (map (d: d.path) (known item));
  remote = d: d.url != null;
  # Lookups by name that tolerate unknown names: those are an assertion's
  # to report, not an evaluation error.
  known =
    item: map (d: cfg.repositories.${d}) (filter (d: cfg.repositories ? ${d}) item.repositories);
  anyRemote = any remote (attrValues cfg.repositories);
  # ZFS: snapshots of items (A) and of repositories' datasets (B).
  zfsRepos = filterAttrs (_: d: d.zfs.dataset != null) cfg.repositories;
  zfsItems = filterAttrs (_: i: i.zfsSnapshot) items;
  usesZfs = zfsRepos != { } || zfsItems != { };
  zfsTools = optionals usesZfs [
    config.boot.zfs.package
    pkgs.util-linux
  ];
  zfsDatasets = map (d: d.zfs.dataset) (attrValues zfsRepos);
  sharedDatasets = unique (filter (ds: count (x: x == ds) zfsDatasets > 1) zfsDatasets);
  remoteZfs = attrNames (filterAttrs (_: d: d.path == null) zfsRepos);
  # Every unit here: after ZFS's own mounts, which systemd doesn't wait for
  # through RequiresMountsFor.
  unitNames =
    map (n: "stratus-backups-init-${n}") (attrNames cfg.repositories)
    ++ map (n: "stratus-backups-check-${n}") (attrNames cfg.repositories)
    ++ map (n: "stratus-backups-prune-${n}") (attrNames pruned)
    ++ map (n: "stratus-backups-copy-${n}") (attrNames copies)
    ++ map (n: "stratus-backup-${n}") (attrNames items);
  # sftp: and rcloneServe need ssh, rclone: otherwise rclone.
  remoteTools =
    optional anyRemote pkgs.openssh
    ++ optional (any (d: remote d && hasPrefix "rclone:" d.url && d.ssh.rcloneServe == null) (
      attrValues cfg.repositories
    )) pkgs.rclone;
  network =
    d:
    optionalAttrs (remote d) {
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
    };

  # A job's items in a fixed order (by name), each after the one before.
  itemsOf = job: sort lessThan (attrNames (filterAttrs (_: i: i.job == job) items));
  previous =
    name: item:
    let
      order = itemsOf item.job;
      idx = lists.findFirstIndex (n: n == name) null order;
    in
    if idx == 0 then [ ] else [ "stratus-backup-${elemAt order (idx - 1)}.service" ];

  serviceDefaults = {
    path = [
      cfg.package
      pkgs.systemd
      pkgs.coreutils
    ]
    ++ remoteTools
    ++ zfsTools;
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
  unknownJobs = unique (filter (j: !(cfg.jobs ? ${j})) (map (i: i.job) (attrValues items)));
  noRepos = attrNames (filterAttrs (_: i: i.repositories == [ ]) items);
  noPaths = attrNames (filterAttrs (_: i: i.paths == [ ] && i.prepare == "") items);
  # SSH: sftp: and rcloneServe sign in with a declared key, and accept only
  # the declared host keys.
  sshUrl = d: d.url != null && (hasPrefix "sftp:" d.url || d.ssh.rcloneServe != null);
  sshMissing = attrNames (
    filterAttrs (_: d: sshUrl d && (d.ssh.keyFile == null || d.ssh.hostKeys == [ ])) cfg.repositories
  );
  sshUnused = attrNames (
    filterAttrs (
      _: d: !sshUrl d && (d.ssh.keyFile != null || d.ssh.hostKeys != [ ])
    ) cfg.repositories
  );
  rcloneServeUrl = attrNames (
    filterAttrs (
      _: d: d.ssh.rcloneServe != null && (d.url == null || !hasPrefix "rclone:" d.url)
    ) cfg.repositories
  );
  rcloneServeForm = attrNames (
    filterAttrs (
      _: d: d.ssh.rcloneServe != null && builtins.match "ssh://[^/ ]+" d.ssh.rcloneServe == null
    ) cfg.repositories
  );
  pathOrUrl = attrNames (filterAttrs (_: d: (d.path == null) == (d.url == null)) cfg.repositories);
  badCopies = attrNames (
    filterAttrs (
      _: d:
      !(cfg.repositories ? ${d.copyFrom})
      || cfg.repositories.${d.copyFrom}.path == null
      || cfg.repositories.${d.copyFrom}.copyFrom != null
    ) copies
  );
  # Items listing a copy, and the copies they list.
  toCopies = attrNames (filterAttrs (_: i: any (d: copies ? ${d}) i.repositories) items);
  listedCopies = unique (concatMap (i: filter (d: copies ? ${d}) i.repositories) (attrValues items));
in
{
  imports = [
    ./options.nix
    ./server.nix
  ];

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
        assertion = pathOrUrl == [ ];
        message = "services.stratus.backups.repositories: ${concatStringsSep ", " pathOrUrl}: set either path (a local folder) or url (elsewhere), not both.";
      }
      {
        assertion = sshMissing == [ ];
        message = "services.stratus.backups.repositories: ${concatStringsSep ", " sshMissing} sign in over SSH: set ssh.keyFile and ssh.hostKeys.";
      }
      {
        assertion = sshUnused == [ ];
        message = "services.stratus.backups.repositories: ${concatStringsSep ", " sshUnused}: ssh.keyFile and ssh.hostKeys are for an sftp: url or ssh.rcloneServe.";
      }
      {
        assertion = rcloneServeUrl == [ ];
        message = "services.stratus.backups.repositories: ${concatStringsSep ", " rcloneServeUrl}: with ssh.rcloneServe, url is rclone:.";
      }
      {
        assertion = rcloneServeForm == [ ];
        message = "services.stratus.backups.repositories: ${concatStringsSep ", " rcloneServeForm}: ssh.rcloneServe is ssh://user@host:port.";
      }
      {
        assertion = badCopies == [ ];
        message = "services.stratus.backups.repositories: ${concatStringsSep ", " badCopies}: copyFrom names a local repository (with a path) that isn't a copy itself.";
      }
      {
        assertion = toCopies == [ ];
        message = "services.stratus.backups.items: ${concatStringsSep ", " toCopies} list ${concatStringsSep ", " listedCopies}, which copy another repository: a copy gets its items from the repository it copies.";
      }
      {
        assertion = !usesZfs || config.boot.zfs.enabled;
        message = "services.stratus.backups: ${
          concatStringsSep ", " (attrNames zfsRepos ++ attrNames zfsItems)
        } use ZFS snapshots, but ZFS isn't enabled (boot.supportedFilesystems.zfs).";
      }
      {
        assertion = remoteZfs == [ ];
        message = "services.stratus.backups.repositories: ${concatStringsSep ", " remoteZfs}: zfs.dataset is for a repository on this host (with a path).";
      }
      {
        assertion = sharedDatasets == [ ];
        message = "services.stratus.backups.repositories: ${concatStringsSep ", " sharedDatasets} hold more than one repository: give each its own dataset.";
      }
      {
        assertion = noPaths == [ ];
        message = "services.stratus.backups.items: ${concatStringsSep ", " noPaths} have no paths and no prepare step.";
      }
    ];

    warnings =
      optional (cfg.recoveryKeyFile == null && cfg.repositories != { }) ''
        services.stratus.backups.recoveryKeyFile is not set: the repositories open only with
        passwords kept on this host, so losing the host loses the backups. Set a recovery
        secret, and keep a copy of it somewhere else.''
      ++ optional (cfg.repositories != { } && !any (d: d.offsite) (attrValues cfg.repositories)) ''
        services.stratus.backups: no repository is off the host (offsite), so a fire, theft or
        failed disk controller takes the backups with the data. Add one, even for the
        critical items only.'';

    environment.systemPackages = [
      cfg.package
      restoreCommand
    ];

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0700 root root -"
      "d ${cfg.keysDir} 0700 root root -"
    ]
    ++ optional (cfg.metricsDir != null) "d ${cfg.metricsDir} 0755 root root -";

    # The repositories' own datasets, never their children: a replica
    # received next to them must not get snapshots of its own, or its next
    # incremental receive fails.
    services.sanoid = mkIf (zfsRepos != { }) {
      enable = true;
      datasets = listToAttrs (
        mapAttrsToList (
          _: d:
          nameValuePair d.zfs.dataset {
            autosnap = true;
            autoprune = true;
            recursive = false;
            frequently = 0;
            inherit (d.zfs) hourly daily monthly;
            weekly = 0;
            yearly = 0;
          }
        ) zfsRepos
      );
    };

    systemd.services = mkMerge [
      (optionalAttrs config.boot.zfs.enabled (
        genAttrs unitNames (_: {
          after = [ "zfs-mount.service" ];
        })
      ))

      # The metric files, written again at boot and on every change of
      # items or repositories: the folder may be in memory, and an item
      # that never ran must show (as declared, and from when).
      (optionalAttrs (cfg.metricsDir != null) {
        stratus-backups-metrics = {
          description = "Write the backups' metrics";
          wantedBy = [ "multi-user.target" ];
          after = [
            "local-fs.target"
            "systemd-tmpfiles-setup.service"
          ];
          restartTriggers = [ allSpec ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            UMask = "0022";
          };
          script = "${python} -I ${script} metrics ${allSpec}";
        };
      })

      (mapAttrs' (
        name: d:
        nameValuePair "stratus-backups-init-${name}" (
          recursiveUpdate serviceDefaults {
            description = "Create and open the backup repository ${name}";
            wantedBy = [ "multi-user.target" ];
            wants =
              optionals (remote d) [ "network-online.target" ]
              ++ optional (d.copyFrom != null) "stratus-backups-init-${d.copyFrom}.service";
            after = [
              "local-fs.target"
            ]
            ++ optionals (remote d) [ "network-online.target" ]
            ++ optional (d.copyFrom != null) "stratus-backups-init-${d.copyFrom}.service";
            unitConfig.RequiresMountsFor = optional (d.path != null) d.path;
            serviceConfig.RemainAfterExit = true;
            script = run "init" (repoFile "init" name d);
            restartTriggers = [ (repoFile "init" name d) ];
          }
        )
      ) cfg.repositories)

      (mapAttrs' (
        name: item:
        nameValuePair "stratus-backup-${name}" (
          recursiveUpdate serviceDefaults {
            description = "Back up ${name}";
            wants =
              map (d: "stratus-backups-init-${d}.service") item.repositories
              ++ optional (any remote (known item)) "network-online.target";
            after =
              map (d: "stratus-backups-init-${d}.service") item.repositories
              ++ optional (any remote (known item)) "network-online.target"
              ++ previous name item;
            unitConfig = {
              RequiresMountsFor = item.paths;
              WantsMountsFor = repoPaths item;
            };
            restartIfChanged = false;
            script = run "item" (itemSpec name item);
          }
        )
      ) items)

      (mapAttrs' (
        name: _:
        nameValuePair "stratus-backups-job-${name}" {
          description = "Start the ${name} backup job's items";
          serviceConfig.Type = "oneshot";
          restartIfChanged = false;
          script =
            let
              units = map (i: "stratus-backup-${i}.service") (itemsOf name);
            in
            if units == [ ] then
              "echo 'no items in this job'"
            else
              "${pkgs.systemd}/bin/systemctl start --no-block ${concatStringsSep " " units}";
        }
      ) cfg.jobs)

      (mapAttrs' (
        name: d:
        nameValuePair "stratus-backups-prune-${name}" (
          recursiveUpdate serviceDefaults {
            description = "Forget old snapshots and prune the backup repository ${name}";
            requires = [ "stratus-backups-init-${name}.service" ];
            after = [ "stratus-backups-init-${name}.service" ] ++ optional (remote d) "network-online.target";
            wants = optional (remote d) "network-online.target";
            unitConfig.RequiresMountsFor = optional (d.path != null) d.path;
            restartIfChanged = false;
            script = run "prune" (repoFile "prune" name d);
          }
        )
      ) pruned)

      (mapAttrs' (
        name: d:
        nameValuePair "stratus-backups-copy-${name}" (
          recursiveUpdate serviceDefaults {
            description = "Copy snapshots into the backup repository ${name}";
            requires = [
              "stratus-backups-init-${name}.service"
              "stratus-backups-init-${d.copyFrom}.service"
            ];
            after = [
              "stratus-backups-init-${name}.service"
              "stratus-backups-init-${d.copyFrom}.service"
            ]
            ++ optional (remote d) "network-online.target";
            wants = optional (remote d) "network-online.target";
            unitConfig.RequiresMountsFor = [
              cfg.repositories.${d.copyFrom}.path
            ]
            ++ optional (d.path != null) d.path;
            restartIfChanged = false;
            script = run "copy" (repoFile "copy" name d);
          }
        )
      ) copies)

      (mapAttrs' (
        name: d:
        nameValuePair "stratus-backups-check-${name}" (
          recursiveUpdate serviceDefaults {
            description = "Check the backup repository ${name}";
            requires = [ "stratus-backups-init-${name}.service" ];
            after = [ "stratus-backups-init-${name}.service" ] ++ optional (remote d) "network-online.target";
            wants = optional (remote d) "network-online.target";
            unitConfig.RequiresMountsFor = optional (d.path != null) d.path;
            restartIfChanged = false;
            script = run "check" (repoFile "check" name d);
          }
        )
      ) cfg.repositories)
    ];

    systemd.timers = mkMerge [
      (mapAttrs' (
        name: job:
        nameValuePair "stratus-backups-job-${name}" (
          timer job.schedule {
            Persistent = job.persistent;
            RandomizedDelaySec = job.randomizedDelay;
          }
        )
      ) (filterAttrs (name: _: itemsOf name != [ ]) cfg.jobs))
      (mapAttrs' (name: d: nameValuePair "stratus-backups-prune-${name}" (timer d.prune.schedule { })) pruned)
      (mapAttrs' (name: d: nameValuePair "stratus-backups-copy-${name}" (timer d.copy.schedule { })) copies)
      (mapAttrs' (
        name: d: nameValuePair "stratus-backups-check-${name}" (timer d.check.schedule { })
      ) cfg.repositories)
    ];
  };
}
