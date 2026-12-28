# Backups

`nixosModules.backups` · options under `services.stratus.backups` ·
[options reference](reference/backups.md)

Backups with [restic](https://restic.net): what to back up (items), the
repositories they're kept in, when (jobs), and `stratus-restore` to put them
back. Each item is its own unit with its own journal; a job runs its items one
after another, and one failing never stops the next.

```nix
services.stratus.backups = {
  enable = true;
  recoveryKeyFile = "/run/secrets/backup-recovery";

  repositories.usb.path = "/mnt/backup/restic";

  items.documents = {
    paths = [ "/srv/documents" ];
    tier = "critical";
    exclude = [ "*.tmp" ];
  };
};
```

Every night at 02:00, `stratus-backup-documents.service` backs `/srv/documents` up to
the repository on the USB disk, which was created the first time it was
needed.

With backups on, stratus's own state and every app that's on are items
already (see [What stratus backs up](#what-stratus-backs-up)): a repository
is all they need.

The generic part stands alone: it reads nothing from stratus's foundation or
apps, so any NixOS host can import it (`modules/backups/generic` in this
repository).

## What stratus backs up

Each app that's on declares its items, backed up by the nightly job:

| Item | What | Tier | How |
|---|---|---|---|
| `stratus` | The generated secrets, firn's app-access state | `critical` | Files |
| `authentik` | Authentik's database and its files | `critical` | `pg_dump` |
| `gitea` | Gitea's folder (repositories, LFS, attachments) and its database | `critical` | SQLite backup or `pg_dump` |
| `ntfy` | Accounts, tokens and access (`user.db`) | `critical` | SQLite backup |
| `grafana` | Grafana's database (people, preferences, what they made) | `critical` | SQLite backup |
| `alertmanager` | Silences, and what was already notified | `standard` | Files |
| `prometheus` | The metrics history: off unless turned on | `bulk` | Prometheus's snapshot |

Databases are copied consistently while the apps run. Only Alertmanager is
stopped, for the second its backup takes: it writes its silences to disk now
and then and when it stops, so that's when the copy is current (Prometheus
sends its alerts again meanwhile). Restoring stops the app, puts its data back, loads the copy, fixes
the files' owner, and starts it again.

Not backed up:

- **ntfy's messages and attachments**: they expire within hours, and coming
  back would replay old messages.
- **The metrics history**, by default: big, changing all the time, and
  collected again. `items.prometheus.enable = true` backs it up through
  Prometheus's snapshot API (which turns on its admin API, on loopback like
  the rest of it); the last backup's snapshot stays in Prometheus's folder
  until the next one.
- **Certificates**: they're issued again.
- **A database stratus didn't make** (Authentik's or Gitea's on a server of
  yours): only the app's files are backed up, and there's a warning.

Turn any of them off with `items.<name>.enable = false`.

## Items

An item is what's backed up together, in one snapshot:

- **`enable`**: `false` keeps it declared but leaves it out.
- **`paths`**: folders and files.
- **`prepare`**: shell run first, as root, to make something safe to copy,
  such as a database dump. It writes into `$BACKUP_STAGING`, which is emptied
  before each run and backed up with the item. A failing prepare fails the
  item, and nothing is backed up.
- **`tier`**: `critical` (databases, secrets, documents), `standard` (data
  you'd miss) or `bulk` (big libraries you could rebuild). Snapshots are
  tagged with it.
- **Filters**: `exclude` (patterns), `include` (only files matching one of
  these, by name or by path inside the folder), `maxFileSize`, and
  `excludeIfPresent` (folders holding a file of that name: their contents
  are left out, the marker file itself is kept).
- **`restore`**: shell run by `stratus-restore` once the files are back, the
  reverse of `prepare`: `$BACKUP_STAGING` is the restored prepare output (the
  dump to load).
- **`units`**: units using the item's data, stopped while it's restored.
- **`zfsSnapshot`**: back up from a ZFS snapshot of its paths (see
  [ZFS](#zfs)).
- **`stopUnits`**: units stopped during the backup and started after. The last
  resort, for data with no safe way to copy it while running.
- **`repositories`**: where it goes: by default, every repository taking its
  tier (copies aside).
- **`inventory`**: also keep a listing of its files, tagged `critical`.
- **`job`**: which schedule runs it, `nightly` by default.

A filtered selection is its own item. Two items over the same folder, one
with only the project files and one with everything, cost little more than
one, because restic stores each piece of data once:

```nix
items.projects-essentials = {
  paths = [ "/srv/projects" ];
  include = [ "*.als" "*.flp" "*.mid" ];
  maxFileSize = "50M";
  tier = "critical";
};
items.projects = {
  paths = [ "/srv/projects" ];
  tier = "bulk";
};
```

## Repositories

A repository is where an item's snapshots are kept, and where they're
restored from: a restic repository in a folder on a local disk (`path`), or
anywhere restic reaches (`url`): a REST server, SFTP, S3-compatible storage,
B2, or any rclone remote. A remote one's credentials go in `environmentFile`
(`KEY=value` lines, handed to restic for that repository alone). Each has its
own password: a file you give (`passwordFile`), or one made for it in
`keysDir` when the repository is created, root-only, and never replaced.

- **Nothing touches a repository whose disk isn't mounted.** The disk is
  found from `fileSystems` (`mountPoint`); set it for one `fileSystems`
  doesn't know, or give a ZFS dataset (`zfs.dataset`, see [ZFS](#zfs)), which
  is checked to be mounted before each use. Otherwise a
  disk that failed to mount would get a new, empty repository written under
  its mount point, hidden once the disk mounts, or mixed into the real one
  if it mounts mid-backup.
- **A repository is only created in a new or empty folder.** A folder with
  other things in it and no repository is refused.
- **An existing repository never gets its password replaced.** On a rebuilt
  host, a password stratus made and lost is made again, and added to the
  repository with the recovery secret. Any other missing or empty password
  file fails the unit, which says how to add one back.
- **Old snapshots are forgotten by `retention`**, per item: every snapshot of
  the last `within` (30 days), and the last of each of `monthly` months (6),
  with `daily`, `weekly` and `yearly` available. Then the unused data is
  pruned, weekly (`prune.schedule`). An `appendOnly` repository is never
  forgotten or pruned from the host.
- **The repository is checked** monthly (`check.schedule`), reading back 5%
  of its data each time (`check.readDataSubset`), so corruption is found
  over the months.

An item backed up to several repositories goes to each in turn; one failing
doesn't stop the others, and the item fails, naming which.

**Tiers.** Each repository takes items by tier (`tiers`, `"all"` or a list).
An item goes to every repository taking its tier, unless it lists its own
`repositories`. Opting in is always on the repository's side: an item never
sends itself off the host.

## Off the host

A copy of the backups somewhere else is what survives a fire, a theft or a
failed disk controller. There's a warning while no repository is off the
host. `offsite` (on by default for a `url`) changes a repository's defaults:

| | On the host | Off the host |
|---|---|---|
| `tiers` | `"all"` | `[ "critical" ]` |
| `appendOnly` | `false` | `true` |
| `retention` | 30 days, 6 monthly | 90 days, 12 monthly, 2 yearly |
| `prune.schedule` | Sundays | the 1st of the month |
| `prune.maxUnused` | restic's | `"10%"` |

**Back up once, then copy.** With `copyFrom`, a repository is a copy of a
local one: items back up (and run their prepare steps) once, locally, and
`stratus-backups-copy-<name>` copies the snapshots of the copy's tiers on its own
schedule (`copy.schedule`, 04:00). Only what's new is sent; the copy is
created with the local repository's chunking, so data deduplicates there as
it does here. A safety backup from a restore stays where it was taken.

```nix
repositories = {
  usb.path = "/mnt/backup/restic";
  offsite = {
    url = "rest:https://backups.example.com/host/";
    environmentFile = "/run/secrets/backup-offsite.env";
    copyFrom = "usb";
    limitUpload = 2048;
  };
};
```

**Append-only.** `appendOnly` means the host only adds: nothing is forgotten
or pruned from here, so a compromised host can't delete the history. Making
the far end refuse deletions is the far end's setting: rest-server's
`--append-only`, a storage key without delete rights, or object lock.
Pruning is then up to whoever runs the far end (or set `appendOnly = false`
and the host prunes it monthly, leaving up to 10% unused rather than
rewriting data, which costs traffic).

**Over SSH.** An `sftp:` url, or `ssh.rcloneServe`, signs in with the
key in `ssh.keyFile` (root's alone) and accepts only the server's host keys
in `ssh.hostKeys`: another server answering in its place is refused.
Nothing of root's own SSH setup is used. Take the host keys from
`ssh-keyscan -p <port> <host>`, checked against what the provider
publishes. Where the server runs `rclone serve restic --stdio
--append-only` as the key's forced command (in its `authorized_keys`), as a
Hetzner Storage Box can, `ssh.rcloneServe` reaches it, and the server
enforces append-only: that key can add, and nothing else.

```nix
repositories.offsite = {
  url = "rclone:";
  ssh = {
    rcloneServe = "ssh://u123456@u123456.your-storagebox.de:23";
    keyFile = "/run/secrets/backup-offsite-ssh";
    hostKeys = [ "ssh-ed25519 AAAA…" ];
  };
  copyFrom = "usb";
};
```

The server's side, one line in its `authorized_keys`:

```
command="rclone serve restic --stdio --append-only restic",restrict ssh-ed25519 AAAA… host
```

**Where to keep it.** Anything restic reaches; how each kind connects:

| Kind | `url` | Sign-in | Append-only enforced by | Mind |
|---|---|---|---|---|
| [A backup server of your own](#a-backup-server-of-your-own) | `rest:https://…/<client>/` | `environmentFile`: `RESTIC_REST_USERNAME`, `RESTIC_REST_PASSWORD` | the server (on by default) | a place to put it |
| SSH storage, e.g. Hetzner Storage Box, rsync.net | `sftp://user@host:port//path` | `ssh.keyFile`, `ssh.hostKeys` | the provider's snapshots of the account, if any | the host can delete over SFTP |
| SSH storage running `rclone serve restic`, e.g. Hetzner Storage Box | `rclone:` with `ssh.rcloneServe` | `ssh.keyFile`, `ssh.hostKeys` | the key's forced command (`--append-only`) | set up on the server's side |
| S3-compatible, e.g. Backblaze B2, IDrive e2, Hetzner Object Storage | `s3:https://…/bucket/path` | `environmentFile`: `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` | a key without delete rights, or object lock | minimum storage time, download fees |
| Backblaze B2's own API | `b2:bucket:path` | `environmentFile`: `B2_ACCOUNT_ID`, `B2_ACCOUNT_KEY` | a key without delete rights, or object lock | download fees past the free allowance |
| Anything rclone reaches | `rclone:remote:path` | rclone's config, from `environmentFile` (`RCLONE_CONFIG_*`) | depends on the remote | |

Prices change; compare a provider's minimum charges, minimum storage time
and download fees (a restore, and a check reading data back, download)
against the size you'll keep there.

**The first upload** can be large: `limitUpload` caps it (KiB/s), and only
`critical` items go off the host unless the repository takes more.

**Inventories.** A big library you could get again (`bulk`) usually stays
on the host. With `inventory = true` on its item, each backup also keeps a
listing of its files (path, size, modified) as a `critical` snapshot of its
own, which does go off the host: after a disaster, you know what to get
back.

```
restic -r … dump latest /music.inventory.jsonl --tag inventory:music
```

Restoring from a copy is restoring from any repository:
`stratus-restore documents --from offsite`.

## A backup server of your own

A stratus host can be the far end for your other machines
(`server.enable`): restic's REST server, with one private repository per
client. Each client signs in with its own name and password and sees only its
own repository; clients can add snapshots but not delete them
(`server.appendOnly`), so a client that's broken into can't take its history
with it. It's served under `server.domain` (`backups.<your domain>`), with
TLS, on the LAN only unless `server.public`.

```nix
services.stratus.backups.server = {
  enable = true;
  clients.laptop = {
    repositoryPasswordFile = "/run/secrets/laptop-restic";
    zfs = {
      dataset = "tank/backups/laptop";
      quota = "500G";
    };
  };
};
```

On the client, it's a repository like any other:

```nix
repositories.home = {
  url = "rest:https://backups.example.com/laptop/";
  environmentFile = "/run/secrets/backup-home.env"; # RESTIC_REST_USERNAME=laptop, RESTIC_REST_PASSWORD=…
  copyFrom = "usb";
};
```

- **Sign-in passwords.** A client without `passwordFile` gets one made on the
  server, root-only, in `/var/lib/stratus-backup-server/keys/<name>`: give it
  to the client. Never replaced.
- **The server prunes.** With the client repository's own password
  (`repositoryPasswordFile`), the server forgets old snapshots by the client's
  `retention` (off-site defaults: 90 days, 12 monthly, 2 yearly) and prunes,
  weekly, and checks the repository monthly, reading back 10%. That password
  reads the client's backups: fine when you run both ends, and the server
  never gets the recovery secret. Without it, nothing is pruned, the
  repository only grows, and there's a warning.
- **Placement.** A client's repository is `<dataDir>/<name>`: a folder, or a
  ZFS dataset of its own (`zfs.dataset`, made when missing, under a parent
  that exists), any pool. An existing dataset mounted elsewhere is refused,
  never moved.
- **Never full without a word.** `zfs.quota` caps a client's live data
  (ZFS's `refquota`): a backup that would go over fails at once on the client
  ("507 Insufficient Storage"). The client's dataset reports its quota as its
  size, so the disk alerts treat it as a disk of its own: `BackupSpaceLow` at
  80% (see [Watched](#watched)), the host's own at 90% and 95%. While the
  server prunes, the quota is lifted, since a prune writes what it keeps
  before deleting the rest. `zfs.reservation` keeps space for a client's live
  data whatever the others use (`refreservation`).
- **Snapshots of a client's dataset** (`zfs.snapshots.enable`, off by
  default): sanoid keeps 14 daily and 3 monthly (`zfs.snapshots.hourly`,
  `.daily`, `.monthly`), of that dataset alone. What the server pruned,
  deleted or damaged by mistake can be read back, or copied back, from before.
  Data the server prunes stays on the pool until the last snapshot holding it
  goes; it doesn't count against the client's quota.

  ```sh
  zfs list -t snapshot tank/backups/laptop
  restic -r /var/lib/stratus-backup-server/repositories/laptop/.zfs/snapshot/<snapshot> --no-lock snapshots
  ```
- **One client's trouble stays its own.** A client whose dataset can't be set
  up fails `stratus-backups-server-setup.service`, and the others still sign in.

## ZFS

Two kinds of ZFS snapshots, each opt-in, each needing ZFS on the host.

**An item backed up from a snapshot** (`zfsSnapshot`). After `prepare`, every
dataset holding or mounted under the item's paths is snapshotted, all in one
command, so they're taken at the same moment. restic then runs in a mount
namespace of its own where the paths show the snapshot: files that change
together are backed up as they were together, nothing is stopped, the host
never sees the snapshot mounted, and the snapshot is destroyed after. The
snapshots keep the item's paths, so restoring is as usual. It's a third way to
make data safe to copy, after an app's own export (`prepare`) and before
stopping it (`stopUnits`); with `stopUnits` too, the units start again as soon
as the snapshot is taken. A path not on ZFS, or another kind of filesystem
mounted under one, fails the item rather than backing up something else.

```nix
items.documents = {
  paths = [ "/srv/documents" ];
  zfsSnapshot = true;
};
```

**A repository's dataset snapshotted** (`zfs.dataset`). sanoid snapshots the
dataset holding the repository: 24 hourly, 14 daily and 3 monthly snapshots
kept (`zfs.hourly`, `zfs.daily`, `zfs.monthly`). A bad prune, a deleted
folder or a damaged repository can then be read back from before: the
snapshot is a repository itself, read-only.

```nix
repositories.usb = {
  path = "/mnt/backup/restic";
  zfs.dataset = "backup/restic";
};
```

```sh
zfs list -t snapshot backup/restic
restic -r /mnt/backup/restic/.zfs/snapshot/<snapshot> --no-lock snapshots
```

- **Only that dataset**, never its children or the pool: a replica received
  next to it (`zfs receive`) must have no snapshots of its own, or its next
  incremental receive fails. Give each repository a dataset of its own; one
  dataset holding two is refused.
- **The dataset must be mounted and hold the repository** (`path` at or under
  where it's mounted, which for a `legacy` dataset is where `fileSystems`
  or `mount` put it), checked before every use; otherwise nothing is
  touched.
- It goes into NixOS's `services.sanoid`, next to any datasets of your own.
  Deleted data stays on disk until the last snapshot holding it goes, up to
  three months by default.
- Snapshots on the same host guard against mistakes, not against someone
  with root on it: that's what an append-only repository off the host is
  for.

## The recovery secret

`recoveryKeyFile` is added to every repository as a second key. The
passwords made for the repositories live on the host; if the host is lost,
so are they. With the recovery secret, every repository still opens:

```
restic -r /mnt/backup/restic -p recovery-secret.txt snapshots
```

Keep a copy of it away from the host: printed, in a password manager, on a
USB stick in a drawer. Without it set, there's a warning.

On a host rebuilt from its config, the repositories' made passwords are
gone; with the recovery secret in place, each repository gets a new one at
boot, added with the recovery secret, and backups and restores carry on.

## Restoring

`stratus-restore`, as root, puts an item back:

```
stratus-restore documents
```

1. The latest scheduled backup of the item is restored into a working folder,
   from the first repository that can be reached (`--from` to choose,
   `--snapshot` for another one).
2. What would change is shown, and you're asked. Without a terminal, nothing
   happens unless `--yes` is given.
3. **A safety backup of what's there now is taken first**, tagged
   `pre-restore`, to the same repository, and its ID is printed. If it fails,
   nothing is replaced. `--no-safety-backup` skips it.
4. The item's `units` (and `stopUnits`) are stopped, the data is swapped in,
   its `restore` step runs, and the units start again.

**One run per item at a time.** A backup and a restore of the same item (or
two restores) never overlap: whichever comes second says what it's waiting for
and waits. A restore started during the item's backup still brings back the
snapshot that was latest when you asked, not the one that backup is making; a
backup started during a restore backs up the restored data. Other items aren't
held up.

Undoing a restore is restoring the safety backup:

```
stratus-restore documents --snapshot 4f2a9c1e --no-safety-backup
```

Safety backups are kept for `safetyBackupRetention` (30 days), whatever the
repository's retention.

- **Files into a folder**, with nothing live touched: `--target /tmp/out`
  for all of the item, `--path` (repeatable) for some of it:
  `stratus-restore documents --path /srv/documents/report.odt --target /tmp/out`.
  To browse a repository, `restic mount` works too.
- **A filtered item** (`include`, `exclude`, `maxFileSize`,
  `excludeIfPresent`) holds only some of its files, so it's laid over what's
  there: files the filters left out are neither restored nor deleted. An
  unfiltered item's folders end up exactly as backed up.
- **Several items**: `stratus-restore grafana alertmanager` restores the
  latest backup of each, in that order, and names any it couldn't.
- **Every item**, after losing a host: see below.

### After losing the host

1. Install the host from the same config, with the recovery secret where
   `recoveryKeyFile` says and the repository's disk mounted.
2. Let it boot: the apps start empty, with new secrets, and each repository
   gets a new password, added with the recovery secret.
3. `stratus-restore --all --yes --no-safety-backup` restores each item's
   latest backup, job by job, and names any it couldn't. The secrets come
   back too, and everything using them restarts on them.

## Jobs

A job is a schedule. `nightly` (02:00) always exists; items with other needs
get their own:

```nix
jobs.weekly.schedule = "Sun *-*-* 03:00:00";
items.library = {
  paths = [ "/srv/library" ];
  tier = "bulk";
  job = "weekly";
};
```

A job starts its items in order of name, each after the one before has
finished, whatever its result. A start missed while the host was off is
skipped (`persistent = false`): a catch-up at boot can land in the middle of
a deploy, and a missed night shows as a stale backup in the metrics.

## Units and logs

| Unit | What it does |
|---|---|
| `stratus-backup-<item>.service` | Backs the item up to its repositories. |
| `stratus-backups-job-<job>.timer`, `.service` | Starts the job's items. |
| `stratus-backups-init-<repository>.service` | Creates and opens the repository, adds the recovery key. Runs at boot. |
| `stratus-backups-copy-<repository>.timer`, `.service` | Copies snapshots into a copy. |
| `stratus-backups-prune-<repository>.timer`, `.service` | Forgets by retention, prunes. None when `appendOnly`. |
| `stratus-backups-check-<repository>.timer`, `.service` | Checks the repository. |
| `stratus-backups-metrics.service` | Writes the metrics again, at boot and on changes (with `metricsDir`). |
| `restic-rest-server.service`, `.socket` | The backup server. |
| `stratus-backups-server-setup.service` | Makes clients' passwords, places their repositories, writes the accounts. Boot and changes. |
| `stratus-backups-server-prune-<client>.timer`, `.service` | Forgets the client's old snapshots, prunes. |
| `stratus-backups-server-check-<client>.timer`, `.service` | Checks the client's repository. |
| `stratus-backups-server-metrics.timer`, `.service` | Each client's last snapshot and storage, every 15 minutes. |

`journalctl -u stratus-backup-documents` is one item's history: each repository's
snapshot, new and changed files, data added, and time taken.
`systemctl list-units 'stratus-backup-*'` shows what's running.

## Watched

With stratus's [monitoring](monitoring.md) on, backups are watched, and their
alerts go to their own ntfy topic, `alerts-backups` (and `alerts`, with every
alert). Each signal says something the others don't:

| What | When | From |
|---|---|---|
| An item, copy, prune or check failed, or a repository won't open | at once, with the journal; "working again" after the next success | firn's unit alerts |
| An item is stale: no backup to a repository for its job's `staleAfter` (36 hours for `nightly`), counted from when it was declared if it never worked | within a minute | Prometheus: `BackupStale` |
| A copy is behind: nothing copied for `copy.staleAfter` (36 hours) | within a minute | Prometheus: `BackupCopyBehind` |
| A repository is over its `budget` | after the next backup, copy or prune measures it | Prometheus: `BackupOverBudget` |
| The backup server, its setup, a prune or a check failed | at once | firn's unit alerts |
| A client is silent: no snapshot has arrived for its `staleAfter` (36 hours), counted from when it was declared if none ever did | within 15 minutes | Prometheus: `BackupClientSilent` |
| A disk holding a repository here, or a client's on the server, is over 80% full (a client with a quota: 80% of it) | after 10 minutes | Prometheus: `BackupSpaceLow` |

A failure that goes on becomes stale too: the second alert is the
escalation. The Grafana "Backups" dashboard shows the time since each item's
last backup and each copy, how long they take, what they add, and each
repository's size against its budget.

**Budgets are watched, not enforced.** restic can't cap a repository, and a
copy stopped halfway is worse than one over budget: over budget, backups
carry on, and the alert says so. Before giving an off-site repository a
budget, its local source tells you roughly what to expect:
`restic -r /mnt/backup/restic stats --mode raw-data --tag tier:critical`.

```nix
jobs.weekly.staleAfter = "8d";
repositories.offsite.budget = "200G";
```

## Metrics

With `metricsDir` set (stratus points it at its node exporter), each item
writes its results there in the node exporter's textfile format, per
repository:

| Metric | |
|---|---|
| `stratus_backup_last_success_timestamp_seconds` | When it last worked. |
| `stratus_backup_last_run_timestamp_seconds` | When it last ran. |
| `stratus_backup_last_run_success` | 1 if the last run worked, 0 if not. |
| `stratus_backup_duration_seconds` | How long the last successful run took. |
| `stratus_backup_data_added_bytes` | What it added to the repository. |
| `stratus_backup_declared_timestamp_seconds` | Since when it has gone to the repository. |
| `stratus_backup_stale_after_seconds` | Its job's `staleAfter` (no `repository` label). |

Each carries `item`, `tier` and `repository` labels. Copies write
`stratus_backup_copy_last_success_timestamp_seconds`,
`_last_run_timestamp_seconds`, `_last_run_success`, `_duration_seconds`,
`_declared_timestamp_seconds` and `_stale_after_seconds`, labelled
`repository` and `from`. Each repository writes
`stratus_backup_repository_size_bytes` (measured after each backup, copy and
prune: a local one's files, a remote one's data as restic counts it) and,
with a `budget`, `stratus_backup_repository_budget_bytes`.

`stratus-backups-metrics.service` writes them all again at boot and whenever items or
repositories change, so an item that never ran still shows, and the files of
items no longer declared go.

A backup server writes, per client (`client` label),
`stratus_backup_server_last_snapshot_timestamp_seconds` (when its newest
snapshot arrived, read from the file's time, no password needed),
`_declared_timestamp_seconds`, `_stale_after_seconds`, `_used_bytes` and,
with a quota, `_quota_bytes` (live data, the dataset's snapshots aside).

`stratus_backup_storage_info` (value 1) says which mount holds each local
repository (`repository` label) and each client's on a server (`client`),
for `BackupSpaceLow` to join with the node exporter's free space.

## Options

| Option | Default | |
|---|---|---|
| `enable` | `false` | Turn backups on. |
| `package` | `pkgs.restic` | restic. |
| `recoveryKeyFile` | `null` | The recovery secret, added to every repository. |
| `keysDir` | `/var/lib/stratus-backups/keys` | Passwords made for repositories. |
| `stateDir` | `/var/lib/stratus-backups` | Staging and each item's last results. |
| `safetyBackupRetention` | `"30d"` | How long a restore's safety backups are kept. |
| `metricsDir` | `null` | Where results are written as metrics. |
| `repositories.<name>.path` | `null` | The repository's folder, on a local disk. |
| `repositories.<name>.url` | `null` | A repository elsewhere. |
| `repositories.<name>.environmentFile` | `null` | Its credentials. |
| `repositories.<name>.ssh.keyFile` | `null` | The SSH key for an `sftp:` url or `ssh.rcloneServe`. |
| `repositories.<name>.ssh.hostKeys` | `[ ]` | The server's host keys, the only ones accepted. |
| `repositories.<name>.ssh.rcloneServe` | `null` | `ssh://user@host:port` running `rclone serve restic` as the key's forced command. |
| `repositories.<name>.offsite` | with a `url` | Off the host: other defaults. |
| `repositories.<name>.tiers` | `"all"`; off the host `[ "critical" ]` | The tiers it takes. |
| `repositories.<name>.copyFrom` | `null` | A copy of this local repository. |
| `repositories.<name>.copy.schedule` | 04:00 daily | When the copy runs. |
| `repositories.<name>.appendOnly` | `offsite` | Never forgotten or pruned from the host. |
| `repositories.<name>.limitUpload` | `null` | Upload cap, KiB/s. |
| `repositories.<name>.budget` | `null` | The size it should stay under; watched. |
| `repositories.<name>.copy.staleAfter` | `"36h"` | A copy is behind after this long. |
| `repositories.<name>.passwordFile` | made in `keysDir` | The repository's password. |
| `repositories.<name>.mountPoint` | from `fileSystems` | Where its disk is mounted. |
| `repositories.<name>.zfs.dataset` | `null` | Its ZFS dataset, snapshotted by sanoid. |
| `repositories.<name>.zfs.hourly` | `24` | Hourly dataset snapshots kept. |
| `repositories.<name>.zfs.daily` | `14` | Daily dataset snapshots kept. |
| `repositories.<name>.zfs.monthly` | `3` | Monthly dataset snapshots kept. |
| `repositories.<name>.retention.within` | `"30d"`; off the host `"90d"` | Keep every snapshot this recent. |
| `repositories.<name>.retention.daily` | `null` | Last of this many days. |
| `repositories.<name>.retention.weekly` | `null` | Last of this many weeks. |
| `repositories.<name>.retention.monthly` | `6`; off the host `12` | Last of this many months. |
| `repositories.<name>.retention.yearly` | `null`; off the host `2` | Last of this many years. |
| `repositories.<name>.prune.schedule` | Sundays 05:00; off the host the 1st | When to forget and prune. |
| `repositories.<name>.prune.maxUnused` | `null`; off the host `"10%"` | Unused space a prune may leave. |
| `repositories.<name>.check.schedule` | the 8th, 06:00 | When to check. |
| `repositories.<name>.check.readDataSubset` | `"5%"` | Data read back per check. |
| `items.<name>.enable` | `true` | Whether it's backed up. |
| `items.<name>.paths` | `[ ]` | What's backed up. |
| `items.<name>.prepare` | `""` | Shell run first, writing into `$BACKUP_STAGING`. |
| `items.<name>.tier` | `"standard"` | `critical`, `standard` or `bulk`. |
| `items.<name>.exclude` | `[ ]` | Patterns left out. |
| `items.<name>.include` | `[ ]` | Only files matching these. |
| `items.<name>.maxFileSize` | `null` | Larger files left out. |
| `items.<name>.excludeIfPresent` | `[ ]` | Folders with this file left out. |
| `items.<name>.restore` | `""` | Shell run after a restore, loading `$BACKUP_STAGING`. |
| `items.<name>.units` | `[ ]` | Stopped while the item is restored. |
| `items.<name>.stopUnits` | `[ ]` | Stopped during the backup. |
| `items.<name>.zfsSnapshot` | `false` | Back up from a ZFS snapshot of its paths. |
| `items.<name>.repositories` | every repository taking its tier | Where it goes. |
| `items.<name>.inventory` | `false` | Also keep a listing of its files, `critical`. |
| `items.<name>.job` | `"nightly"` | Which schedule runs it. |
| `jobs.<name>.schedule` | 02:00 daily | When it runs. |
| `jobs.<name>.randomizedDelay` | `"0"` | Random delay per start. |
| `jobs.<name>.staleAfter` | `"36h"` | Its items are stale after this long. |
| `jobs.<name>.persistent` | `false` | Catch up a missed start at boot. |
| `server.enable` | `false` | Run a backup server for other machines. |
| `server.domain` | `backups.<domain>` | Its name, with TLS. |
| `server.public` | `false` | Reachable from the internet too. |
| `server.listenAddress` | `"127.0.0.1:8100"` | Where the REST server listens. |
| `server.dataDir` | `/var/lib/stratus-backup-server/repositories` | The clients' repositories. |
| `server.stateDir` | `/var/lib/stratus-backup-server` | Passwords made here, the accounts. |
| `server.appendOnly` | `true` | Clients add, never delete. |
| `server.clients.<name>.passwordFile` | `null` (made) | Its sign-in password. |
| `server.clients.<name>.repositoryPasswordFile` | `null` | Its repository's password, to prune and check. |
| `server.clients.<name>.retention.within` | `"90d"` | Keep every snapshot this recent. |
| `server.clients.<name>.retention.daily` | `null` | Last of this many days. |
| `server.clients.<name>.retention.weekly` | `null` | Last of this many weeks. |
| `server.clients.<name>.retention.monthly` | `12` | Last of this many months. |
| `server.clients.<name>.retention.yearly` | `2` | Last of this many years. |
| `server.clients.<name>.prune.schedule` | Sundays 05:00 | When it's pruned. |
| `server.clients.<name>.prune.maxUnused` | `null` | Unused space a prune may leave. |
| `server.clients.<name>.check.schedule` | the 15th, 06:00 | When it's checked. |
| `server.clients.<name>.check.readDataSubset` | `"10%"` | Data read back per check. |
| `server.clients.<name>.zfs.dataset` | `null` | A ZFS dataset of its own. |
| `server.clients.<name>.zfs.quota` | `null` | Most it may store (`refquota`). |
| `server.clients.<name>.zfs.reservation` | `null` | Space kept for it (`refreservation`). |
| `server.clients.<name>.zfs.snapshots.enable` | `false` | Snapshots of its dataset, by sanoid. |
| `server.clients.<name>.zfs.snapshots.hourly` | `0` | Hourly snapshots kept. |
| `server.clients.<name>.zfs.snapshots.daily` | `14` | Daily snapshots kept. |
| `server.clients.<name>.zfs.snapshots.monthly` | `3` | Monthly snapshots kept. |
| `server.clients.<name>.staleAfter` | `"36h"` | Silent after this long without a snapshot. |
