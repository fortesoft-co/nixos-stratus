# Backups

`nixosModules.backups` · options under `services.stratus.backups` ·
[options reference](reference/backups.md)

Backups with [restic](https://restic.net): what to back up (items), where to
(destinations), and when (jobs). Each item is its own unit with its own
journal; a job runs its items one after another, and one failing never stops
the next.

```nix
services.stratus.backups = {
  enable = true;
  recoveryKeyFile = "/run/secrets/backup-recovery";

  destinations.usb.repository = "/mnt/backup/restic";

  items.documents = {
    paths = [ "/srv/documents" ];
    tier = "critical";
    exclude = [ "*.tmp" ];
  };
};
```

Every night at 02:00, `backup-documents.service` backs `/srv/documents` up to
the repository on the USB disk, which was created the first time it was
needed.

The part described here stands alone: it reads nothing from stratus's
foundation or apps, so any NixOS host can import it
(`modules/backups/generic` in this repository).

## Items

An item is what's backed up together, in one snapshot:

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
- **`stopUnits`**: units stopped during the backup and started after. The last
  resort, for data with no safe way to copy it while running.
- **`destinations`**: where it goes, every destination by default.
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

## Destinations

A destination is a restic repository on a local disk. Each has its own
password: a file you give (`passwordFile`), or one made for it in `keysDir`
when the repository is created, root-only, and never replaced.

- **Nothing touches a repository whose disk isn't mounted.** The disk is
  found from `fileSystems` (`mountPoint`); set it for one `fileSystems`
  doesn't know, such as a ZFS dataset with its own mountpoint. Otherwise a
  disk that failed to mount would get a new, empty repository written under
  its mount point, hidden once the disk mounts, or mixed into the real one
  if it mounts mid-backup.
- **A repository is only created in a new or empty folder.** A folder with
  other things in it and no repository is refused.
- **An existing repository never gets a new password.** If its password file
  is gone or empty, the unit fails and says how to add one back with the
  recovery secret.
- **Old snapshots are forgotten by `retention`**, per item: every snapshot of
  the last `within` (30 days), and the last of each of `monthly` months (6),
  with `daily`, `weekly` and `yearly` available. Then the unused data is
  pruned, weekly (`prune.schedule`).
- **The repository is checked** monthly (`check.schedule`), reading back 5%
  of its data each time (`check.readDataSubset`), so corruption is found
  over the months.

An item backed up to several destinations goes to each in turn; one failing
doesn't stop the others, and the item fails, naming which.

## The recovery secret

`recoveryKeyFile` is added to every repository as a second key. The
passwords made for the destinations live on the host; if the host is lost,
so are they. With the recovery secret, every repository still opens:

```
restic -r /mnt/backup/restic -p recovery-secret.txt snapshots
```

Keep a copy of it away from the host: printed, in a password manager, on a
USB stick in a drawer. Without it set, there's a warning.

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
| `backup-<item>.service` | Backs the item up to its destinations. |
| `backups-job-<job>.timer`, `.service` | Starts the job's items. |
| `backups-init-<destination>.service` | Creates and opens the repository, adds the recovery key. Runs at boot. |
| `backups-prune-<destination>.timer`, `.service` | Forgets by retention, prunes. |
| `backups-check-<destination>.timer`, `.service` | Checks the repository. |

`journalctl -u backup-documents` is one item's history: each destination's
snapshot, new and changed files, data added, and time taken.
`systemctl list-units 'backup-*'` shows what's running.

## Metrics

With `metricsDir` set, each item writes its results there in the node
exporter's textfile format, per destination:

| Metric | |
|---|---|
| `stratus_backup_last_success_timestamp_seconds` | When it last worked. |
| `stratus_backup_last_run_timestamp_seconds` | When it last ran. |
| `stratus_backup_last_run_success` | 1 if the last run worked, 0 if not. |
| `stratus_backup_duration_seconds` | How long the last successful run took. |
| `stratus_backup_data_added_bytes` | What it added to the repository. |

Each carries `item`, `tier` and `destination` labels.

## Options

| Option | Default | |
|---|---|---|
| `enable` | `false` | Turn backups on. |
| `package` | `pkgs.restic` | restic. |
| `recoveryKeyFile` | `null` | The recovery secret, added to every repository. |
| `keysDir` | `/var/lib/stratus-backups/keys` | Passwords made for destinations. |
| `stateDir` | `/var/lib/stratus-backups` | Staging and each item's last results. |
| `metricsDir` | `null` | Where results are written as metrics. |
| `destinations.<name>.repository` | required | The repository's folder. |
| `destinations.<name>.passwordFile` | made in `keysDir` | The repository's password. |
| `destinations.<name>.mountPoint` | from `fileSystems` | Where its disk is mounted. |
| `destinations.<name>.retention.within` | `"30d"` | Keep every snapshot this recent. |
| `destinations.<name>.retention.daily` | `null` | Last of this many days. |
| `destinations.<name>.retention.weekly` | `null` | Last of this many weeks. |
| `destinations.<name>.retention.monthly` | `6` | Last of this many months. |
| `destinations.<name>.retention.yearly` | `null` | Last of this many years. |
| `destinations.<name>.prune.schedule` | Sundays 05:00 | When to forget and prune. |
| `destinations.<name>.check.schedule` | the 8th, 06:00 | When to check. |
| `destinations.<name>.check.readDataSubset` | `"5%"` | Data read back per check. |
| `items.<name>.paths` | `[ ]` | What's backed up. |
| `items.<name>.prepare` | `""` | Shell run first, writing into `$BACKUP_STAGING`. |
| `items.<name>.tier` | `"standard"` | `critical`, `standard` or `bulk`. |
| `items.<name>.exclude` | `[ ]` | Patterns left out. |
| `items.<name>.include` | `[ ]` | Only files matching these. |
| `items.<name>.maxFileSize` | `null` | Larger files left out. |
| `items.<name>.excludeIfPresent` | `[ ]` | Folders with this file left out. |
| `items.<name>.stopUnits` | `[ ]` | Stopped during the backup. |
| `items.<name>.destinations` | every destination | Where it goes. |
| `items.<name>.job` | `"nightly"` | Which schedule runs it. |
| `jobs.<name>.schedule` | 02:00 daily | When it runs. |
| `jobs.<name>.randomizedDelay` | `"0"` | Random delay per start. |
| `jobs.<name>.persistent` | `false` | Catch up a missed start at boot. |
