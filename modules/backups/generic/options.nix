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

  nameType = types.strMatching "[a-z0-9][a-z0-9-]*" // {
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

  tierType = types.enum [
    "critical"
    "standard"
    "bulk"
  ];

  # Off the host, the defaults keep more for longer.
  retentionOptions = offsite: {
    within = mkOption {
      type = types.nullOr duration;
      default = if offsite then "90d" else "30d";
      defaultText = literalMD ''`"30d"`; off the host `"90d"`'';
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
      default = if offsite then 12 else 6;
      defaultText = literalMD "`6`; off the host `12`";
      description = "Also keep the last snapshot of this many months.";
    };
    yearly = mkOption {
      type = types.nullOr types.ints.positive;
      default = if offsite then 2 else null;
      defaultText = literalMD "`null`; off the host `2`";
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
        How long the safety backups `stratus-restore` takes before replacing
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
          { config, ... }:
          {
            options = {
              path = mkOption {
                type = types.nullOr absolute;
                default = null;
                example = "/mnt/backup/restic/host";
                description = ''
                  The repository's folder, on a local disk. Made
                  when missing, but never on a disk that isn't mounted,
                  and never in a folder that has other things in it.
                  Set this or `url`.
                '';
              };

              url = mkOption {
                type = types.nullOr types.str;
                default = null;
                example = "rest:https://backups.example.com/host";
                description = ''
                  A repository elsewhere, in restic's form:
                  `rest:https://…`, `sftp:user@host:/path`,
                  `s3:https://…/bucket/path`, `b2:bucket:path`,
                  `rclone:remote:path`. Created when missing. Set this or
                  `path`.
                '';
              };

              environmentFile = mkOption {
                type = types.nullOr secretPath;
                default = null;
                example = "/run/secrets/backup-offsite.env";
                description = ''
                  File of `KEY=value` lines handed to restic for this
                  repository only: the credentials of a remote one
                  (`AWS_ACCESS_KEY_ID`, `B2_ACCOUNT_KEY`,
                  `RESTIC_REST_USERNAME`, …).
                '';
              };

              ssh = {
                keyFile = mkOption {
                  type = types.nullOr secretPath;
                  default = null;
                  example = "/run/secrets/backup-offsite-ssh";
                  description = ''
                    The private key that signs in over SSH, for an
                    `sftp:` url or `ssh.rcloneServe`; root's alone. Nothing
                    else of root's SSH setup is used.
                  '';
                };

                hostKeys = mkOption {
                  type = types.listOf types.str;
                  default = [ ];
                  example = [ "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA…" ];
                  description = ''
                    The server's public host keys (`ssh-keyscan -p <port>
                    <host>`, checked against what the provider publishes):
                    the only ones accepted, so another server answering in
                    its place is refused. Needed with `ssh.keyFile`.
                  '';
                };

                rcloneServe = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  example = "ssh://backup@backups.example.com:23";
                  description = ''
                    An SSH server where the key's forced command is
                    `rclone serve restic --stdio`, given as
                    `ssh://user@host:port`. With `--append-only` in that
                    forced command (in the server's `authorized_keys`), the
                    server enforces append-only, as a Hetzner Storage Box
                    does. `url` is then `rclone:`.
                  '';
                };
              };

              offsite = mkOption {
                type = types.bool;
                default = config.url != null;
                defaultText = literalMD "`true` with a `url`";
                description = ''
                  Whether the repository is off the host. Off the host,
                  the defaults change: only `critical` items, append-only,
                  longer retention, a monthly prune.
                '';
              };

              tiers = mkOption {
                type = types.either (types.enum [ "all" ]) (types.listOf tierType);
                default = if config.offsite then [ "critical" ] else "all";
                defaultText = literalMD ''`"all"`; off the host `[ "critical" ]`'';
                example = [
                  "critical"
                  "standard"
                ];
                description = ''
                  The tiers of items it takes: an item goes to every
                  repository taking its tier, unless it lists its own
                  `repositories`; a copy takes only these tiers' snapshots.
                '';
              };

              copyFrom = mkOption {
                type = types.nullOr nameType;
                default = null;
                example = "usb";
                description = ''
                  Make this repository a copy of a local one: instead of
                  items backing up to it, the snapshots of its tiers are
                  copied from that repository (`restic copy`) on
                  `copy.schedule`. Items are backed up (and their prepare
                  steps run) once; the copy sends only what's new.
                '';
              };

              copy.schedule = mkOption {
                type = types.str;
                default = "*-*-* 04:00:00";
                description = "When the copy runs (systemd calendar), with `copyFrom`.";
              };

              copy.staleAfter = mkOption {
                type = duration;
                default = "36h";
                description = ''
                  A copy is behind when it hasn't worked for this long
                  (metric `stratus_backup_copy_stale_after_seconds`).
                '';
              };

              budget = mkOption {
                type = types.nullOr size;
                default = null;
                example = "500G";
                description = ''
                  The size the repository should stay under. Watched, not
                  enforced: going over is reported (metric
                  `stratus_backup_repository_budget_bytes`, next to its
                  size), and backups carry on.
                '';
              };

              appendOnly = mkOption {
                type = types.bool;
                default = config.offsite;
                defaultText = literalMD "`offsite`";
                description = ''
                  The host only adds to this repository: no forgetting or
                  pruning from here. Pruning is then up to whoever runs
                  the far end. Making the far end refuse deletions is the
                  far end's setting (rest-server's `--append-only`, a key
                  without delete rights, object lock).
                '';
              };

              limitUpload = mkOption {
                type = types.nullOr types.ints.positive;
                default = null;
                example = 2048;
                description = "Upload cap to the repository, in KiB/s (restic's `--limit-upload`).";
              };

              zfs = {
                dataset = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  example = "tank/restic";
                  description = ''
                    The ZFS dataset holding the repository (`path` at or
                    under where it's mounted): snapshotted by sanoid, so a
                    bad prune, a deleted folder or a damaged repository can
                    be read back from before. Only this dataset, never its
                    children (a replica next to it stays untouched). Also
                    checked to be mounted before each use. null = no
                    snapshots.
                  '';
                };
                hourly = mkOption {
                  type = types.ints.unsigned;
                  default = 24;
                  description = "Hourly snapshots of the dataset kept.";
                };
                daily = mkOption {
                  type = types.ints.unsigned;
                  default = 14;
                  description = "Daily snapshots of the dataset kept.";
                };
                monthly = mkOption {
                  type = types.ints.unsigned;
                  default = 3;
                  description = "Monthly snapshots of the dataset kept.";
                };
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
                default = if config.path != null then mountOf config.path else null;
                defaultText = literalMD "the `fileSystems` mount point `path` is under, if any";
                description = ''
                  Where the repository's disk is mounted. Nothing touches
                  the repository unless this is mounted, so a disk that
                  failed to mount never gets a new, empty repository
                  written under its mount point. Set it for disks
                  `fileSystems` doesn't know (a ZFS dataset with its own
                  mountpoint). null = the repository is on the root
                  filesystem, or remote.
                '';
              };

              retention = retentionOptions config.offsite;

              prune = {
                schedule = mkOption {
                  type = types.str;
                  default = if config.offsite then "*-*-01 05:00:00" else "Sun *-*-* 05:00:00";
                  defaultText = literalMD "Sundays 05:00; off the host, the 1st of the month";
                  description = ''
                    When old snapshots are forgotten by `retention` and
                    their data pruned (systemd calendar). Never with
                    `appendOnly`.
                  '';
                };
                maxUnused = mkOption {
                  type = types.nullOr types.str;
                  default = if config.offsite then "10%" else null;
                  defaultText = literalMD "`null`; off the host `\"10%\"`";
                  description = ''
                    Unused space a prune may leave instead of rewriting
                    data to reclaim it (restic's `--max-unused`): rewriting
                    costs traffic, and on paid storage, money. null =
                    restic's own default.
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
        types.submodule (
          { config, ... }:
          {
            options = {
              enable = mkOption {
                type = types.bool;
                default = true;
                description = ''
                  Whether the item is backed up. `false` keeps it declared
                  but leaves it out: no unit, not in any job, not restorable
                  by `stratus-restore`.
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
                type = tierType;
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
                  Shell run by `stratus-restore` after the item's files are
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
                  Units using the item's data: stopped while `stratus-restore`
                  puts it back, started again after.
                '';
              };

              zfsSnapshot = mkOption {
                type = types.bool;
                default = false;
                description = ''
                  Back up from a ZFS snapshot: every dataset holding or
                  mounted under `paths` is snapshotted at once, after
                  `prepare`, and restic reads the snapshot in their place,
                  so files that change together are copied as they were
                  together, with nothing stopped. The snapshot is destroyed
                  after. Fails when a path isn't on ZFS, or another kind of
                  filesystem is mounted under one.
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
                type = types.listOf nameType;
                default = attrNames (
                  filterAttrs (
                    _: r: r.copyFrom == null && (r.tiers == "all" || elem config.tier r.tiers)
                  ) cfg.repositories
                );
                defaultText = literalMD "every repository taking its tier, copies aside";
                description = ''
                  Repositories the item is backed up to. A failure at one
                  doesn't stop the others. Copies (`copyFrom`) get it from
                  the repository they copy.
                '';
              };

              inventory = mkOption {
                type = types.bool;
                default = false;
                description = ''
                  After each backup, also keep a listing of the item's files
                  (path, size, modified), tagged `critical`: where the item
                  itself isn't copied (a big library off the host), you still
                  know what was there.
                '';
              };

              job = mkOption {
                type = nameType;
                default = "nightly";
                description = "The job whose schedule runs this item.";
              };
            };
          }
        )
      );
      default = { };
      description = ''
        What's backed up, by name. Each item is its own unit,
        `stratus-backup-<name>.service`, with its own journal; a job runs its
        items one after another, and one failing never stops the next.
      '';
    };

    server = {
      enable = mkEnableOption ''
        a private backup server: restic's REST server, one repository per
        client, which clients can add to but not delete from, pruned and
        checked here
      '';

      listenAddress = mkOption {
        type = types.str;
        default = "127.0.0.1:8100";
        example = "8100";
        description = ''
          Where the REST server listens (systemd socket syntax: a port, or
          address:port). On loopback by default, for a proxy in front with
          TLS; clients send their passwords with every request.
        '';
      };

      dataDir = mkOption {
        type = absolute;
        default = "/var/lib/stratus-backup-server/repositories";
        description = ''
          The repositories' folder: each client's is `<dataDir>/<name>`, a
          folder or its own ZFS dataset mounted there.
        '';
      };

      stateDir = mkOption {
        type = absolute;
        default = "/var/lib/stratus-backup-server";
        description = ''
          Folder for the server's own files: the clients' passwords it
          made (root-only), and the list of accounts.
        '';
      };

      appendOnly = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Clients can add snapshots and data, never delete or change them:
          a client that's broken into can't take its history with it. The
          server prunes instead (`clients.<name>.repositoryPasswordFile`).
        '';
      };

      clients = mkOption {
        type = types.attrsOf (
          types.submodule {
            options = {
              passwordFile = mkOption {
                type = types.nullOr secretPath;
                default = null;
                description = ''
                  File with the password the client signs in with
                  (user name: the client's name). null = one made here, in
                  `<stateDir>/keys/<name>`, root-only, never replaced: give
                  it to the client (`RESTIC_REST_PASSWORD` in its
                  repository's `environmentFile`).
                '';
              };

              repositoryPasswordFile = mkOption {
                type = types.nullOr secretPath;
                default = null;
                description = ''
                  File with the client repository's own password (restic's,
                  not the sign-in): lets the server forget old snapshots,
                  prune and check. Whoever holds it can read the client's
                  backups. null = nothing pruned or checked here; with
                  `appendOnly`, the repository only grows.
                '';
              };

              retention = retentionOptions true;

              prune = {
                schedule = mkOption {
                  type = types.str;
                  default = "Sun *-*-* 05:00:00";
                  description = ''
                    When old snapshots are forgotten by `retention` and
                    their data pruned, here (systemd calendar).
                  '';
                };
                maxUnused = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  description = "Unused space a prune may leave (restic's `--max-unused`); null = restic's default.";
                };
              };

              check = {
                schedule = mkOption {
                  type = types.str;
                  default = "*-*-15 06:00:00";
                  description = "When the repository is checked (systemd calendar).";
                };
                readDataSubset = mkOption {
                  type = types.nullOr types.str;
                  default = "10%";
                  description = ''
                    Share of the stored data read back at each check;
                    local disks, so more than a client reads remotely.
                    null = structure only.
                  '';
                };
              };

              zfs = {
                dataset = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  example = "tank/backups/laptop";
                  description = ''
                    A ZFS dataset of its own for the client's repository,
                    mounted at `<dataDir>/<name>`; made when missing (its
                    parent must exist). An existing one mounted elsewhere is
                    refused, never moved. null = a plain folder.
                  '';
                };
                quota = mkOption {
                  type = types.nullOr size;
                  default = null;
                  example = "500G";
                  description = ''
                    Most the client may store (ZFS's `refquota`: its live
                    data, the dataset's snapshots aside). A backup that would
                    go over fails, loudly, on the client; the server's prune
                    may go over while it rewrites data. null = no limit.
                  '';
                };
                reservation = mkOption {
                  type = types.nullOr size;
                  default = null;
                  example = "100G";
                  description = ''
                    Space kept for the client's live data whatever the others
                    use (ZFS's `refreservation`). null = none.
                  '';
                };
                snapshots = {
                  enable = mkOption {
                    type = types.bool;
                    default = false;
                    description = ''
                      Snapshots of the client's dataset, by sanoid: what the
                      server pruned, deleted or damaged by mistake can be read
                      back from before. Data the server prunes stays on the
                      pool until the last snapshot holding it goes; it doesn't
                      count against the client's quota.
                    '';
                  };
                  hourly = mkOption {
                    type = types.ints.unsigned;
                    default = 0;
                    description = "Hourly snapshots kept.";
                  };
                  daily = mkOption {
                    type = types.ints.unsigned;
                    default = 14;
                    description = "Daily snapshots kept.";
                  };
                  monthly = mkOption {
                    type = types.ints.unsigned;
                    default = 3;
                    description = "Monthly snapshots kept.";
                  };
                };
              };

              staleAfter = mkOption {
                type = duration;
                default = "36h";
                description = ''
                  The client is silent when no snapshot has arrived for this
                  long (metric `stratus_backup_server_stale_after_seconds`).
                '';
              };
            };
          }
        );
        default = { };
        description = ''
          The client hosts, by name: each signs in with its name and its own
          password, and sees only its own repository
          (`rest:https://<server>/<name>/`).
        '';
      };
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
            staleAfter = mkOption {
              type = duration;
              default = "36h";
              example = "8d";
              description = ''
                An item of this job is stale when it hasn't backed up for
                this long (metric `stratus_backup_stale_after_seconds`):
                a night and a half for a nightly job, longer for others.
              '';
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
