# backups: options reference

<!-- Generated from the modules by `nix run .#update-reference`. Don't edit. -->

Every option under `services.stratus.backups`, grouped by the file that declares it, with the systemd units and commands each file makes. How to use them: [backups](../backups.md).

| File | Options | Units and commands |
|---|---|---|
| [generic](#generic) | 0 | 16 |
| [generic/options](#genericoptions) | 55 | 0 |

## generic

[`modules/backups/generic/default.nix`](../../modules/backups/generic/default.nix)

Makes `backup-alertmanager.service`, `backup-authentik.service`, `backup-documents.service`, `backup-grafana.service`, `backup-ntfy.service`, `backup-stratus.service`, `backups-check-usb.service`, `backups-check-usb.timer`, `backups-init-usb.service`, `backups-job-nightly.service`, `backups-job-nightly.timer`, `backups-metrics.service`, `backups-prune-usb.service`, `backups-prune-usb.timer`, `backup-restore` (command), `restic` (command).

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
`backup-<name>.service`, with its own journal; a job runs its
items one after another, and one failing never stops the next.

- Type: attribute set of (submodule)
- Default: `{ }`

### `items.<name>.enable`

Whether the item is backed up. `false` keeps it declared
but leaves it out: no unit, not in any job, not restorable
by `backup-restore`.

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

Shell run by `backup-restore` after the item's files are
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

Units using the item's data: stopped while `backup-restore`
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

How long the safety backups `backup-restore` takes before replacing
data (snapshots tagged `pre-restore`) are kept. The scheduled
retention never applies to them.

- Type: duration, such as 90d or 1y6m
- Default: `"30d"`

### `stateDir`

Folder for what backups keep between runs: the staging folder
prepare steps write into, and each item's last results.

- Type: string
- Default: `"/var/lib/stratus-backups"`
