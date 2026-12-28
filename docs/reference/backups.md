# backups: options reference

<!-- Generated from the modules by `nix run .#update-reference`. Don't edit. -->

Every option under `services.stratus.backups`, grouped by the file that declares it, with the systemd units and commands each file makes. How to use them: [backups](../backups.md).

| File | Options | Units and commands |
|---|---|---|
| [generic](#generic) | 0 | 16 |
| [generic/options](#genericoptions) | 83 | 0 |
| [stratus](#stratus) | 2 | 0 |

## generic

[`modules/backups/generic/default.nix`](../../modules/backups/generic/default.nix)

Makes `stratus-backup-alertmanager.service`, `stratus-backup-authentik.service`, `stratus-backup-documents.service`, `stratus-backup-grafana.service`, `stratus-backup-ntfy.service`, `stratus-backup-stratus.service`, `stratus-backups-check-usb.service`, `stratus-backups-check-usb.timer`, `stratus-backups-init-usb.service`, `stratus-backups-job-nightly.service`, `stratus-backups-job-nightly.timer`, `stratus-backups-metrics.service`, `stratus-backups-prune-usb.service`, `stratus-backups-prune-usb.timer`, `restic` (command), `stratus-restore` (command).

## generic/options

[`modules/backups/generic/options.nix`](../../modules/backups/generic/options.nix)

### `enable`

Whether to enable backups with restic: items backed up to repositories on a schedule,
each item its own unit, old snapshots pruned and the repositories
checked.

- Type: boolean
- Default: `false`
- Example: `true`

### `items`

What's backed up, by name. Each item is its own unit,
`stratus-backup-<name>.service`, with its own journal; a job runs its
items one after another, and one failing never stops the next.

- Type: attribute set of (submodule)
- Default: `{ }`

### `items.<name>.enable`

Whether the item is backed up. `false` keeps it declared
but leaves it out: no unit, not in any job, not restorable
by `stratus-restore`.

- Type: boolean
- Default: `true`

### `items.<name>.exclude`

Patterns left out (restic's `--exclude`).

- Type: list of string
- Default: `[ ]`
- Example:

  ```nix
  [
    ".sync"
    "*.tmp"
  ]
  ```

### `items.<name>.excludeIfPresent`

Folders containing a file of this name are left out (the
marker file itself is kept, as restic does).

- Type: list of string
- Default: `[ ]`
- Example:

  ```nix
  [
    ".nobackup"
  ]
  ```

### `items.<name>.include`

When set, only files matching one of these patterns (by
name, case-insensitive, or by path relative to their
folder in `paths`) are backed up. `exclude` and the other
filters still apply.

- Type: list of string
- Default: `[ ]`
- Example:

  ```nix
  [
    "*.als"
    "*.flp"
  ]
  ```

### `items.<name>.inventory`

After each backup, also keep a listing of the item's files
(path, size, modified), tagged `critical`: where the item
itself isn't copied (a big library off the host), you still
know what was there.

- Type: boolean
- Default: `false`

### `items.<name>.job`

The job whose schedule runs this item.

- Type: name (lowercase letters, digits and -)
- Default: `"nightly"`

### `items.<name>.maxFileSize`

Files larger than this are left out (restic's `--exclude-larger-than`).

- Type: null or size, such as 50M or 2G
- Default: `null`
- Example: `"50M"`

### `items.<name>.paths`

Folders and files backed up.

- Type: list of absolute path
- Default: `[ ]`
- Example:

  ```nix
  [
    "/srv/documents"
  ]
  ```

### `items.<name>.prepare`

Shell run before each backup, as root, to make something
safe to copy (a database dump). It writes into
`$BACKUP_STAGING`, emptied before each run and backed up
with the item. A failing prepare fails the item.

- Type: strings concatenated with "\n"
- Default: `""`
- Example: `"pg_dump -Fc mydb >\"$BACKUP_STAGING/mydb.dump\""`

### `items.<name>.repositories`

Repositories the item is backed up to. A failure at one
doesn't stop the others. Copies (`copyFrom`) get it from
the repository they copy.

- Type: list of name (lowercase letters, digits and -)
- Default: `every repository taking its tier, copies aside`

### `items.<name>.restore`

Shell run by `stratus-restore` after the item's files are
back, as root, with its units stopped: the reverse of
`prepare`. `$BACKUP_STAGING` is the restored output of
`prepare` (the dump to load).

- Type: strings concatenated with "\n"
- Default: `""`
- Example: `"pg_restore --clean -d mydb \"$BACKUP_STAGING/mydb.dump\""`

### `items.<name>.stopUnits`

Units stopped while the item is backed up and started
again after: the last resort, for data with no safe way to
copy it while running.

- Type: list of string
- Default: `[ ]`

### `items.<name>.tier`

How much it matters: `critical` (databases, secrets,
documents), `standard` (data you'd miss), `bulk` (big,
rebuildable libraries). Repositories off the host take
only some tiers.

- Type: one of "critical", "standard", "bulk"
- Default: `"standard"`

### `items.<name>.units`

Units using the item's data: stopped while `stratus-restore`
puts it back, started again after.

- Type: list of string
- Default: `[ ]`
- Example:

  ```nix
  [
    "myapp.service"
  ]
  ```

### `items.<name>.zfsSnapshot`

Back up from a ZFS snapshot: every dataset holding or
mounted under `paths` is snapshotted at once, after
`prepare`, and restic reads the snapshot in their place,
so files that change together are copied as they were
together, with nothing stopped. The snapshot is destroyed
after. Fails when a path isn't on ZFS, or another kind of
filesystem is mounted under one.

- Type: boolean
- Default: `false`

### `jobs`

Schedules, by name. `nightly` always exists; add others for items
that need their own timing.

- Type: attribute set of (submodule)
- Default: `{ }`

### `jobs.<name>.persistent`

Run at the next boot when a start was missed while the host
was off. Off by default: a catch-up can land in the middle
of a deploy, and a missed night shows as a stale backup.

- Type: boolean
- Default: `false`

### `jobs.<name>.randomizedDelay`

Random delay added to each start (systemd's `RandomizedDelaySec`).

- Type: string
- Default: `"0"`
- Example: `"30m"`

### `jobs.<name>.schedule`

When the job's items run (systemd calendar).

- Type: string
- Default: `"*-*-* 02:00:00"`

### `jobs.<name>.staleAfter`

An item of this job is stale when it hasn't backed up for
this long (metric `stratus_backup_stale_after_seconds`):
a night and a half for a nightly job, longer for others.

- Type: duration, such as 90d or 1y6m
- Default: `"36h"`
- Example: `"8d"`

### `keysDir`

Root-only folder for the passwords made for repositories without a
`passwordFile`: one per repository, made when its repository is
created, never replaced.

- Type: string
- Default: `"/var/lib/stratus-backups/keys"`

### `metricsDir`

Folder to write each item's results to as Prometheus metrics, in
the node exporter's textfile format: last success, last run and
whether it worked, duration, data added, per item and repository.
null = none written.

- Type: null or string
- Default: `null`
- Example: `"/var/lib/prometheus-node-exporter-text"`

### `package`

The restic package to use.

- Type: package
- Default: `pkgs.restic`

### `recoveryKeyFile`

File holding the recovery secret: added as a second key to every
repository, so that with this one secret every backup opens when
the host and its generated passwords are gone. Keep a copy off the
host (printed, in a password manager). null = no recovery key, and
a warning.

- Type: null or absolute path to a runtime secret file (a string, outside the Nix store)
- Default: `null`
- Example: `"/run/agenix/backup-recovery"`

### `repositories`

Repositories items are backed up to, by name. Each is created when
missing, pruned and checked on its own schedule.

- Type: attribute set of (submodule)
- Default: `{ }`

### `repositories.<name>.appendOnly`

The host only adds to this repository: no forgetting or
pruning from here. Pruning is then up to whoever runs
the far end. Making the far end refuse deletions is the
far end's setting (rest-server's `--append-only`, a key
without delete rights, object lock).

- Type: boolean
- Default: ```offsite```

### `repositories.<name>.budget`

The size the repository should stay under. Watched, not
enforced: going over is reported (metric
`stratus_backup_repository_budget_bytes`, next to its
size), and backups carry on.

- Type: null or size, such as 50M or 2G
- Default: `null`
- Example: `"500G"`

### `repositories.<name>.check.readDataSubset`

Share of the stored data read back at each check
(`--read-data-subset`), so corruption is found over
time. null = structure only.

- Type: null or string
- Default: `"5%"`

### `repositories.<name>.check.schedule`

When the repository is checked (systemd calendar).

- Type: string
- Default: `"*-*-08 06:00:00"`

### `repositories.<name>.copy.schedule`

When the copy runs (systemd calendar), with `copyFrom`.

- Type: string
- Default: `"*-*-* 04:00:00"`

### `repositories.<name>.copy.staleAfter`

A copy is behind when it hasn't worked for this long
(metric `stratus_backup_copy_stale_after_seconds`).

- Type: duration, such as 90d or 1y6m
- Default: `"36h"`

### `repositories.<name>.copyFrom`

Make this repository a copy of a local one: instead of
items backing up to it, the snapshots of its tiers are
copied from that repository (`restic copy`) on
`copy.schedule`. Items are backed up (and their prepare
steps run) once; the copy sends only what's new.

- Type: null or name (lowercase letters, digits and -)
- Default: `null`
- Example: `"usb"`

### `repositories.<name>.environmentFile`

File of `KEY=value` lines handed to restic for this
repository only: the credentials of a remote one
(`AWS_ACCESS_KEY_ID`, `B2_ACCOUNT_KEY`,
`RESTIC_REST_USERNAME`, …).

- Type: null or absolute path to a runtime secret file (a string, outside the Nix store)
- Default: `null`
- Example: `"/run/secrets/backup-offsite.env"`

### `repositories.<name>.limitUpload`

Upload cap to the repository, in KiB/s (restic's `--limit-upload`).

- Type: null or (positive integer, meaning >0)
- Default: `null`
- Example: `2048`

### `repositories.<name>.mountPoint`

Where the repository's disk is mounted. Nothing touches
the repository unless this is mounted, so a disk that
failed to mount never gets a new, empty repository
written under its mount point. Set it for disks
`fileSystems` doesn't know (a ZFS dataset with its own
mountpoint). null = the repository is on the root
filesystem, or remote.

- Type: null or string
- Default: ``the `fileSystems` mount point `path` is under, if any``

### `repositories.<name>.offsite`

Whether the repository is off the host. Off the host,
the defaults change: only `critical` items, append-only,
longer retention, a monthly prune.

- Type: boolean
- Default: ```true` with a `url```

### `repositories.<name>.passwordFile`

File with the repository's password. null = one made for
it in `keysDir` when the repository is created.

- Type: null or absolute path to a runtime secret file (a string, outside the Nix store)
- Default: `null`

### `repositories.<name>.path`

The repository's folder, on a local disk. Made
when missing, but never on a disk that isn't mounted,
and never in a folder that has other things in it.
Set this or `url`.

- Type: null or absolute path
- Default: `null`
- Example: `"/mnt/backup/restic/host"`

### `repositories.<name>.prune.maxUnused`

Unused space a prune may leave instead of rewriting
data to reclaim it (restic's `--max-unused`): rewriting
costs traffic, and on paid storage, money. null =
restic's own default.

- Type: null or string
- Default: ```null`; off the host `"10%"```

### `repositories.<name>.prune.schedule`

When old snapshots are forgotten by `retention` and
their data pruned (systemd calendar). Never with
`appendOnly`.

- Type: string
- Default: `Sundays 05:00; off the host, the 1st of the month`

### `repositories.<name>.retention.daily`

Also keep the last snapshot of this many days.

- Type: null or (positive integer, meaning >0)
- Default: `null`

### `repositories.<name>.retention.monthly`

Also keep the last snapshot of this many months.

- Type: null or (positive integer, meaning >0)
- Default: ```6`; off the host `12```

### `repositories.<name>.retention.weekly`

Also keep the last snapshot of this many weeks.

- Type: null or (positive integer, meaning >0)
- Default: `null`

### `repositories.<name>.retention.within`

Keep every snapshot this recent (restic's `--keep-within`): any
version of a file, deleted or changed, stays restorable at least
this long. null = no such rule.

- Type: null or duration, such as 90d or 1y6m
- Default: ```"30d"`; off the host `"90d"```
- Example: `"90d"`

### `repositories.<name>.retention.yearly`

Also keep the last snapshot of this many years.

- Type: null or (positive integer, meaning >0)
- Default: ```null`; off the host `2```

### `repositories.<name>.ssh.hostKeys`

The server's public host keys (`ssh-keyscan -p <port>
<host>`, checked against what the provider publishes):
the only ones accepted, so another server answering in
its place is refused. Needed with `ssh.keyFile`.

- Type: list of string
- Default: `[ ]`
- Example:

  ```nix
  [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA…"
  ]
  ```

### `repositories.<name>.ssh.keyFile`

The private key that signs in over SSH, for an
`sftp:` url or `ssh.rcloneServe`; root's alone. Nothing
else of root's SSH setup is used.

- Type: null or absolute path to a runtime secret file (a string, outside the Nix store)
- Default: `null`
- Example: `"/run/secrets/backup-offsite-ssh"`

### `repositories.<name>.ssh.rcloneServe`

An SSH server where the key's forced command is
`rclone serve restic --stdio`, given as
`ssh://user@host:port`. With `--append-only` in that
forced command (in the server's `authorized_keys`), the
server enforces append-only, as a Hetzner Storage Box
does. `url` is then `rclone:`.

- Type: null or string
- Default: `null`
- Example: `"ssh://backup@backups.example.com:23"`

### `repositories.<name>.tiers`

The tiers of items it takes: an item goes to every
repository taking its tier, unless it lists its own
`repositories`; a copy takes only these tiers' snapshots.

- Type: value "all" (singular enum) or list of (one of "critical", "standard", "bulk")
- Default: ```"all"`; off the host `[ "critical" ]```
- Example:

  ```nix
  [
    "critical"
    "standard"
  ]
  ```

### `repositories.<name>.url`

A repository elsewhere, in restic's form:
`rest:https://…`, `sftp:user@host:/path`,
`s3:https://…/bucket/path`, `b2:bucket:path`,
`rclone:remote:path`. Created when missing. Set this or
`path`.

- Type: null or string
- Default: `null`
- Example: `"rest:https://backups.example.com/host"`

### `repositories.<name>.zfs.daily`

Daily snapshots of the dataset kept.

- Type: unsigned integer, meaning >=0
- Default: `14`

### `repositories.<name>.zfs.dataset`

The ZFS dataset holding the repository (`path` at or
under where it's mounted): snapshotted by sanoid, so a
bad prune, a deleted folder or a damaged repository can
be read back from before. Only this dataset, never its
children (a replica next to it stays untouched). Also
checked to be mounted before each use. null = no
snapshots.

- Type: null or string
- Default: `null`
- Example: `"tank/restic"`

### `repositories.<name>.zfs.hourly`

Hourly snapshots of the dataset kept.

- Type: unsigned integer, meaning >=0
- Default: `24`

### `repositories.<name>.zfs.monthly`

Monthly snapshots of the dataset kept.

- Type: unsigned integer, meaning >=0
- Default: `3`

### `safetyBackupRetention`

How long the safety backups `stratus-restore` takes before replacing
data (snapshots tagged `pre-restore`) are kept. The scheduled
retention never applies to them.

- Type: duration, such as 90d or 1y6m
- Default: `"30d"`

### `server.appendOnly`

Clients can add snapshots and data, never delete or change them:
a client that's broken into can't take its history with it. The
server prunes instead (`clients.<name>.repositoryPasswordFile`).

- Type: boolean
- Default: `true`

### `server.clients`

The client hosts, by name: each signs in with its name and its own
password, and sees only its own repository
(`rest:https://<server>/<name>/`).

- Type: attribute set of (submodule)
- Default: `{ }`

### `server.clients.<name>.check.readDataSubset`

Share of the stored data read back at each check;
local disks, so more than a client reads remotely.
null = structure only.

- Type: null or string
- Default: `"10%"`

### `server.clients.<name>.check.schedule`

When the repository is checked (systemd calendar).

- Type: string
- Default: `"*-*-15 06:00:00"`

### `server.clients.<name>.passwordFile`

File with the password the client signs in with
(user name: the client's name). null = one made here, in
`<stateDir>/keys/<name>`, root-only, never replaced: give
it to the client (`RESTIC_REST_PASSWORD` in its
repository's `environmentFile`).

- Type: null or absolute path to a runtime secret file (a string, outside the Nix store)
- Default: `null`

### `server.clients.<name>.prune.maxUnused`

Unused space a prune may leave (restic's `--max-unused`); null = restic's default.

- Type: null or string
- Default: `null`

### `server.clients.<name>.prune.schedule`

When old snapshots are forgotten by `retention` and
their data pruned, here (systemd calendar).

- Type: string
- Default: `"Sun *-*-* 05:00:00"`

### `server.clients.<name>.repositoryPasswordFile`

File with the client repository's own password (restic's,
not the sign-in): lets the server forget old snapshots,
prune and check. Whoever holds it can read the client's
backups. null = nothing pruned or checked here; with
`appendOnly`, the repository only grows.

- Type: null or absolute path to a runtime secret file (a string, outside the Nix store)
- Default: `null`

### `server.clients.<name>.retention.daily`

Also keep the last snapshot of this many days.

- Type: null or (positive integer, meaning >0)
- Default: `null`

### `server.clients.<name>.retention.monthly`

Also keep the last snapshot of this many months.

- Type: null or (positive integer, meaning >0)
- Default: ```6`; off the host `12```

### `server.clients.<name>.retention.weekly`

Also keep the last snapshot of this many weeks.

- Type: null or (positive integer, meaning >0)
- Default: `null`

### `server.clients.<name>.retention.within`

Keep every snapshot this recent (restic's `--keep-within`): any
version of a file, deleted or changed, stays restorable at least
this long. null = no such rule.

- Type: null or duration, such as 90d or 1y6m
- Default: ```"30d"`; off the host `"90d"```
- Example: `"90d"`

### `server.clients.<name>.retention.yearly`

Also keep the last snapshot of this many years.

- Type: null or (positive integer, meaning >0)
- Default: ```null`; off the host `2```

### `server.clients.<name>.staleAfter`

The client is silent when no snapshot has arrived for this
long (metric `stratus_backup_server_stale_after_seconds`).

- Type: duration, such as 90d or 1y6m
- Default: `"36h"`

### `server.clients.<name>.zfs.dataset`

A ZFS dataset of its own for the client's repository,
mounted at `<dataDir>/<name>`; made when missing (its
parent must exist). An existing one mounted elsewhere is
refused, never moved. null = a plain folder.

- Type: null or string
- Default: `null`
- Example: `"tank/backups/laptop"`

### `server.clients.<name>.zfs.quota`

Most the client may store (ZFS's `refquota`: its live
data, the dataset's snapshots aside). A backup that would
go over fails, loudly, on the client; the server's prune
may go over while it rewrites data. null = no limit.

- Type: null or size, such as 50M or 2G
- Default: `null`
- Example: `"500G"`

### `server.clients.<name>.zfs.reservation`

Space kept for the client's live data whatever the others
use (ZFS's `refreservation`). null = none.

- Type: null or size, such as 50M or 2G
- Default: `null`
- Example: `"100G"`

### `server.clients.<name>.zfs.snapshots.daily`

Daily snapshots kept.

- Type: unsigned integer, meaning >=0
- Default: `14`

### `server.clients.<name>.zfs.snapshots.enable`

Snapshots of the client's dataset, by sanoid: what the
server pruned, deleted or damaged by mistake can be read
back from before. Data the server prunes stays on the
pool until the last snapshot holding it goes; it doesn't
count against the client's quota.

- Type: boolean
- Default: `false`

### `server.clients.<name>.zfs.snapshots.hourly`

Hourly snapshots kept.

- Type: unsigned integer, meaning >=0
- Default: `0`

### `server.clients.<name>.zfs.snapshots.monthly`

Monthly snapshots kept.

- Type: unsigned integer, meaning >=0
- Default: `3`

### `server.dataDir`

The repositories' folder: each client's is `<dataDir>/<name>`, a
folder or its own ZFS dataset mounted there.

- Type: absolute path
- Default: `"/var/lib/stratus-backup-server/repositories"`

### `server.enable`

Whether to enable a private backup server: restic's REST server, one repository per
client, which clients can add to but not delete from, pruned and
checked here
.

- Type: boolean
- Default: `false`
- Example: `true`

### `server.listenAddress`

Where the REST server listens (systemd socket syntax: a port, or
address:port). On loopback by default, for a proxy in front with
TLS; clients send their passwords with every request.

- Type: string
- Default: `"127.0.0.1:8100"`
- Example: `"8100"`

### `server.stateDir`

Folder for the server's own files: the clients' passwords it
made (root-only), and the list of accounts.

- Type: absolute path
- Default: `"/var/lib/stratus-backup-server"`

### `stateDir`

Folder for what backups keep between runs: the staging folder
prepare steps write into, and each item's last results.

- Type: string
- Default: `"/var/lib/stratus-backups"`

## stratus

[`modules/backups/stratus.nix`](../../modules/backups/stratus.nix)

### `server.domain`

Name the backup server is served under, with TLS.

- Type: string
- Default: `"backups.${services.stratus.domain}"`

### `server.public`

Reachable from the internet too, for clients elsewhere. Off: the
LAN only.

- Type: boolean
- Default: `false`
