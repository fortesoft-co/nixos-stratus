# Every option of backups, services.stratus.backups. This part stands
# alone: it reads nothing from the foundation or the apps, so it works on
# any NixOS host; stratus's own wiring lives next to it.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.stratus.backups;
  inherit (import ../../../lib/types.nix { inherit lib; }) secretPath;

  name = types.strMatching "[a-z0-9][a-z0-9-]*" // {
    description = "name (lowercase letters, digits and -)";
  };
  duration = types.strMatching "[0-9]+[ymwdh]([0-9]+[ymwdh])*" // {
    description = "duration, such as 90d or 1y6m";
  };
  size = types.strMatching "[0-9]+[kKmMgGtT]?" // {
    description = "size, such as 50M or 2G";
  };
  absolute = types.strMatching "/.+" // {
    description = "absolute path";
  };

  # The longest fileSystems mount point a path sits under, other than /:
  # where a local repository's disk is expected to be mounted.
  mountOf =
    path:
    let
      points = filter (p: p != "/" && (path == p || hasPrefix "${p}/" path)) (
        map (fs: fs.mountPoint) (attrValues config.fileSystems)
      );
    in
    if points == [ ] then null else last (sort (a: b: stringLength a < stringLength b) points);

  retentionOptions = {
    within = mkOption {
      type = types.nullOr duration;
      default = "30d";
      example = "90d";
      description = ''
        Keep every snapshot this recent (restic's `--keep-within`): any
        version of a file, deleted or changed, stays restorable at least
        this long. null = no such rule.
      '';
    };
    daily = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = "Also keep the last snapshot of this many days.";
    };
    weekly = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = "Also keep the last snapshot of this many weeks.";
    };
    monthly = mkOption {
      type = types.nullOr types.ints.positive;
      default = 6;
      description = "Also keep the last snapshot of this many months.";
    };
    yearly = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      description = "Also keep the last snapshot of this many years.";
    };
  };
in
{
  options.services.stratus.backups = {
    enable = mkEnableOption ''
      backups with restic: items backed up to repositories on a schedule,
      each item its own unit, old snapshots pruned and the repositories
      checked'';

    package = mkPackageOption pkgs "restic" { };

    recoveryKeyFile = mkOption {
      type = types.nullOr secretPath;
      default = null;
      example = "/run/agenix/backup-recovery";
      description = ''
        File holding the recovery secret: added as a second key to every
        repository, so that with this one secret every backup opens when
        the host and its generated passwords are gone. Keep a copy off the
        host (printed, in a password manager). null = no recovery key, and
        a warning.
      '';
    };

    keysDir = mkOption {
      type = types.str;
      default = "/var/lib/stratus-backups/keys";
      description = ''
        Root-only folder for the passwords made for repositories without a
        `passwordFile`: one per repository, made when its repository is
        created, never replaced.
      '';
    };

    stateDir = mkOption {
      type = types.str;
      default = "/var/lib/stratus-backups";
      description = ''
        Folder for what backups keep between runs: the staging folder
        prepare steps write into, and each item's last results.
      '';
    };

    safetyBackupRetention = mkOption {
      type = duration;
      default = "30d";
      description = ''
        How long the safety backups `backup-restore` takes before replacing
        data (snapshots tagged `pre-restore`) are kept. The scheduled
        retention never applies to them.
      '';
    };

    metricsDir = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "/var/lib/prometheus-node-exporter-text";
      description = ''
        Folder to write each item's results to as Prometheus metrics, in
        the node exporter's textfile format: last success, last run and
        whether it worked, duration, data added, per item and repository.
        null = none written.
      '';
    };

    repositories = mkOption {
      type = types.attrsOf (
        types.submodule (
          { name, config, ... }:
          {
            options = {
              path = mkOption {
                type = absolute;
                example = "/mnt/backup/restic/host";
                description = ''
                  The repository's folder, on a local disk. Made
                  when missing, but never on a disk that isn't mounted,
                  and never in a folder that has other things in it.
                '';
              };

              passwordFile = mkOption {
                type = types.nullOr secretPath;
                default = null;
                description = ''
                  File with the repository's password. null = one made for
                  it in `keysDir` when the repository is created.
                '';
              };

              mountPoint = mkOption {
                type = types.nullOr types.str;
                default = mountOf config.path;
                defaultText = literalMD "the `fileSystems` mount point `path` is under, if any";
                description = ''
                  Where the repository's disk is mounted. Nothing touches
                  the repository unless this is mounted, so a disk that
                  failed to mount never gets a new, empty repository
                  written under its mount point. Set it for disks
                  `fileSystems` doesn't know (a ZFS dataset with its own
                  mountpoint). null = the repository is on the root
                  filesystem.
                '';
              };

              retention = retentionOptions;

              prune = {
                schedule = mkOption {
                  type = types.str;
                  default = "Sun *-*-* 05:00:00";
                  description = ''
                    When old snapshots are forgotten by `retention` and
                    their data pruned (systemd calendar).
                  '';
                };
              };

              check = {
                schedule = mkOption {
                  type = types.str;
                  default = "*-*-08 06:00:00";
                  description = "When the repository is checked (systemd calendar).";
                };
                readDataSubset = mkOption {
                  type = types.nullOr types.str;
                  default = "5%";
                  description = ''
                    Share of the stored data read back at each check
                    (`--read-data-subset`), so corruption is found over
                    time. null = structure only.
                  '';
                };
              };
            };
          }
        )
      );
      default = { };
      description = ''
        Repositories items are backed up to, by name. Each is created when
        missing, pruned and checked on its own schedule.
      '';
    };

    items = mkOption {
      type = types.attrsOf (
        types.submodule {
          options = {
            enable = mkOption {
              type = types.bool;
              default = true;
              description = ''
                Whether the item is backed up. `false` keeps it declared
                but leaves it out: no unit, not in any job, not restorable
                by `backup-restore`.
              '';
            };

            paths = mkOption {
              type = types.listOf absolute;
              default = [ ];
              example = [ "/srv/documents" ];
              description = "Folders and files backed up.";
            };

            prepare = mkOption {
              type = types.lines;
              default = "";
              example = "pg_dump -Fc mydb >\"$BACKUP_STAGING/mydb.dump\"";
              description = ''
                Shell run before each backup, as root, to make something
                safe to copy (a database dump). It writes into
                `$BACKUP_STAGING`, emptied before each run and backed up
                with the item. A failing prepare fails the item.
              '';
            };

            tier = mkOption {
              type = types.enum [
                "critical"
                "standard"
                "bulk"
              ];
              default = "standard";
              description = ''
                How much it matters: `critical` (databases, secrets,
                documents), `standard` (data you'd miss), `bulk` (big,
                rebuildable libraries). Repositories off the host take
                only some tiers.
              '';
            };

            exclude = mkOption {
              type = types.listOf types.str;
              default = [ ];
              example = [
                ".sync"
                "*.tmp"
              ];
              description = "Patterns left out (restic's `--exclude`).";
            };

            include = mkOption {
              type = types.listOf types.str;
              default = [ ];
              example = [
                "*.als"
                "*.flp"
              ];
              description = ''
                When set, only files matching one of these patterns (by
                name, case-insensitive, or by path relative to their
                folder in `paths`) are backed up. `exclude` and the other
                filters still apply.
              '';
            };

            maxFileSize = mkOption {
              type = types.nullOr size;
              default = null;
              example = "50M";
              description = "Files larger than this are left out (restic's `--exclude-larger-than`).";
            };

            excludeIfPresent = mkOption {
              type = types.listOf types.str;
              default = [ ];
              example = [ ".nobackup" ];
              description = ''
                Folders containing a file of this name are left out (the
                marker file itself is kept, as restic does).
              '';
            };

            restore = mkOption {
              type = types.lines;
              default = "";
              example = "pg_restore --clean -d mydb \"$BACKUP_STAGING/mydb.dump\"";
              description = ''
                Shell run by `backup-restore` after the item's files are
                back, as root, with its units stopped: the reverse of
                `prepare`. `$BACKUP_STAGING` is the restored output of
                `prepare` (the dump to load).
              '';
            };

            units = mkOption {
              type = types.listOf types.str;
              default = [ ];
              example = [ "myapp.service" ];
              description = ''
                Units using the item's data: stopped while `backup-restore`
                puts it back, started again after.
              '';
            };

            stopUnits = mkOption {
              type = types.listOf types.str;
              default = [ ];
              description = ''
                Units stopped while the item is backed up and started
                again after: the last resort, for data with no safe way to
                copy it while running.
              '';
            };

            repositories = mkOption {
              type = types.listOf name;
              default = attrNames cfg.repositories;
              defaultText = literalMD "every repository";
              description = ''
                Repositories the item is backed up to. A failure at one
                doesn't stop the others.
              '';
            };

            job = mkOption {
              type = name;
              default = "nightly";
              description = "The job whose schedule runs this item.";
            };
          };
        }
      );
      default = { };
      description = ''
        What's backed up, by name. Each item is its own unit,
        `backup-<name>.service`, with its own journal; a job runs its
        items one after another, and one failing never stops the next.
      '';
    };

    jobs = mkOption {
      type = types.attrsOf (
        types.submodule {
          options = {
            schedule = mkOption {
              type = types.str;
              default = "*-*-* 02:00:00";
              description = "When the job's items run (systemd calendar).";
            };
            randomizedDelay = mkOption {
              type = types.str;
              default = "0";
              example = "30m";
              description = "Random delay added to each start (systemd's `RandomizedDelaySec`).";
            };
            persistent = mkOption {
              type = types.bool;
              default = false;
              description = ''
                Run at the next boot when a start was missed while the host
                was off. Off by default: a catch-up can land in the middle
                of a deploy, and a missed night shows as a stale backup.
              '';
            };
          };
        }
      );
      default = { };
      description = ''
        Schedules, by name. `nightly` always exists; add others for items
        that need their own timing.
      '';
    };
  };
}
