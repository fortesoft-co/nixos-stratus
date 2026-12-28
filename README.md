# nixos-stratus

**stratus** */ˈstreɪtəs/* *(n.)* — the cloud that stays low, sometimes all the
way down to the ground. Most of what gets called "the cloud" is far overhead,
in somebody else's sky: you rent a piece of it, and you can't reach it. This
one is close to home, and it's yours.

Here: **S**elf-hosted **T**ech **R**eplacing **A**ll **T**hose
**U**nnecessary **S**ubscriptions.

nixos-stratus is a suite of self-hosted apps for NixOS that arrive already
working together: one account for everything, a name and a real certificate for
each app, and access decided by group. You bring the values that are yours (a
domain, a secret, who gets in) and turn an app on.

> **Status:** pre-1.0, with three apps and backups so far. Options may still
> change between commits. Tested against nixos-unstable.

## Apps

| App | Options | What it's wired to |
|---|---|---|
| [Gitea](docs/gitea.md) | `services.stratus.gitea` | A vhost with a certificate, public or LAN-only; sign-in only through Authentik, gated by group; accounts that follow who may use it; git over the host's sshd |
| [ntfy](docs/ntfy.md) | `services.stratus.ntfy` | A vhost with a certificate, public or LAN-only; accounts and their access declared, nobody else let in; the host's alerts sent to it |
| [Monitoring](docs/monitoring.md) | `services.stratus.monitoring` | Prometheus, Alertmanager and Grafana: the host, its disks and certificates and each app watched, with rules and dashboards; alerts to ntfy; Grafana signed in through Authentik, by group |
| [Backups](docs/backups.md) | `services.stratus.backups` | restic: items backed up to repositories on a schedule, each its own unit; filters and prepare steps; passwords made on the host plus a recovery secret for every repository; nothing written to a disk that isn't mounted; prune, check and metrics; `stratus-restore` with a safety backup first; stratus's own state and every app that's on backed up already, databases copied while they run; repositories anywhere restic reaches, copies out by tier, append-only off the host, inventories; watched: failures at once, stale items and copies, budgets, a dashboard; ZFS: items backed up from a snapshot, repositories' datasets snapshotted by sanoid; a backup server of your own: a private, append-only repository per client, pruned on the server, quotas, snapshots of each client's dataset; silent clients and filling disks alerted |

An app's own NixOS options (`services.gitea`, …) are still there for everything
else: package, database, where its data lives. stratus only sets defaults, plus
the few settings sign-in depends on.

## The foundation

The apps need something underneath them to answer for names, certificates,
users and sign-in. That's
[nixos-firn](https://github.com/fortesoft-co/nixos-firn), a web gateway. It
comes with stratus, at the revision the apps were tested against, so there's
nothing to import or keep in step. [`services.stratus`](docs/foundation.md)
turns it on once per host, with stratus's defaults: `<app>.<domain>` names
answered on your LAN, certificates through your DNS host, and Authentik with
MFA at `auth.<domain>`. Everything under `services.firn` is still yours to
set, and wins. Each app you turn on then registers itself with it.

Already importing nixos-firn on the host? Remove that import and its flake
input: two different revisions of it can't be loaded together.

## Quick start

```nix
# flake.nix
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  inputs.nixos-stratus.url = "github:fortesoft-co/nixos-stratus";

  outputs = { nixpkgs, nixos-stratus, ... }: {
    nixosConfigurations.server = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        # Every app, all off; or pick one, e.g. nixosModules.gitea.
        nixos-stratus.nixosModules.default
        ./foundation.nix
        ./apps.nix
      ];
    };
  };
}
```

```nix
# foundation.nix: once per host
{
  security.acme = {
    acceptTerms = true;
    defaults.email = "admin@example.com";
  };
  services.stratus = {
    enable = true;
    domain = "example.com";
    address = "192.168.1.10";
    secrets.generate = true;
  };
  services.firn.tunnelConfig.cloudflare.dnsTokenFile = "/run/secrets/cloudflare-dns";
  services.firn.authentik.users.firn_admin.passwordFile = "/run/secrets/firn-admin";
}
```

```nix
# apps.nix
{
  services.stratus.gitea.enable = true; # https://git.example.com

  services.firn.authentik.users.alice = {
    id = "6f1c2b0a-4d1e-4c55-9a53-0b7c1f3f2d11"; # uuidgen, once
    uidNumber = 20001;
    groups = [ "firn_members" "stratus_git_users" ];
  };
}
```

## Names

Everything stratus itself puts on a host starts with `stratus-`: its systemd
units, its commands, and what it keeps under `/var/lib` and `/run`. So it's
found together, and clashes with nothing else:

```sh
systemctl list-units 'stratus-*'
systemctl list-timers 'stratus-*'
```

Software with a name of its own keeps it: `gitea.service`,
`grafana.service`, `ntfy-sh.service`, the `restic` command. What stratus adds
around one is stratus's: `stratus-backup-gitea.service`. The gateway under it
does the same with `firn-`. The `names` check holds every unit and command to
this.

## Secrets

Every secret option takes a runtime path, and a Nix store path is refused. The
secret reaches only the unit that needs it, never a command line. The ones
nobody types can be [made on the host](docs/foundation.md#secrets) instead.

## Tests

```sh
nix flake check
```

| Check | What it proves |
|---|---|
| `gitea` | `git.<domain>` with stratus's groups and numbers; served under its name, with nothing shown before sign-in; large pushes over HTTPS with a token; git over sshd, with the Gitea user held to its keys and other users unaffected; the Authentik client and Gitea's login source come from config, with a client secret made on the host; a full sign-in creates the account under the person's ID; someone outside the group gets none; leaving the group blocks sign-in and tokens, and coming back lifts it, while an admin's block stays; every name Gitea holds is published; the client secret is on no command line |
| `ntfy` | `ntfy.<domain>`, closed to anyone without an account; accounts, tokens and access from config, with passwords reaching ntfy only as hashes, in a root-only file, kept the same across restarts; an admin gets every topic; the alerts account only publishes, with a token made on the host; a failing unit arrives on the topic with every alert and on the host's, or its app's instead of the host's; an unreadable secret stops ntfy and says which; a switch moves ntfy into `stateDir`, removes a dropped account and wakes `stratus_monitor` |
| `monitoring` | Every entry collected and answering, with its rules loaded; certificates' expiry collected; a firing alert arrives as urgent on the topic with every alert and on its app's, and an unclaimed one on the host's, through a root-only token file; Grafana has no password sign-in or local admin, sends to Authentik, and signs in a users-group member as Viewer, seeing the dashboards, and an admins-group member as Grafana's admin, while someone in neither gets nothing; a failed backup alerts on the backups topic, an item that never ran goes stale, a repository over budget alerts; a repository's disk is joined to its free space for the disk alert; a backup server is served under its name, LAN-only, its units and rules in place; Grafana served under its name but not its metrics, Prometheus and Alertmanager on loopback; everything in `stateDir`; entries turned off, no ntfy, public, retention, refusals without secrets |
| `backups` | The generic part evaluates alone, without stratus; repositories made on their disks with a password each, never replaced, and the recovery secret opens them all; nothing written under a mount point whose disk isn't mounted, at creation or backup; a job runs every item past one that fails; exclude, include-only, size and marker-file filters, and a prepare step's output, shape the snapshot; one repository failing doesn't stop the others; results written as metrics; prune and check run; a restore won't go ahead unasked, takes a safety backup first, stops and starts the item's units, swaps the data in and runs its restore step, and the safety backup undoes it; files restored into a folder leave live data alone; a filtered item is laid over what's there; `--all` restores what it can and names the rest; a backup and a restore of the same item wait for each other, the restore bringing back what was latest when asked and the backup taking the restored data |
| `backups-apps` | Every app's item, Prometheus's only when asked for, in stateDir or /var/lib; Authentik, Gitea, ntfy, Grafana, Alertmanager and Prometheus each backed up while running, their data lost, restored with `stratus-restore` and working on it again, and the restore undone; disaster recovery: the host loses everything but the backup disk, the recovery secret opens the repository again at boot, and `stratus-restore --all` brings back every app's data and the secrets |
| `backups-copies` | Two machines, the second running restic's REST server (append-only, private repositories, passwords): off-site defaults, and a warning without a repository off the host; items back up once, locally; the copy is chunked like its source, takes only its tiers and a bulk item's inventory, and sends only what's new; the host never prunes it and the server refuses deletions; each host sees only its own; the recovery secret opens it; an item restored from it |
| `backups-zfs` | A pool made in the VM: an item backed up from one snapshot of its dataset and a child dataset, a file changed during the backup kept as it was, the snapshot gone after and never mounted on the host, a path inside a dataset alone; a path not on ZFS and a tmpfs under one refused; a restore and its safety backup from a snapshot; a repository whose dataset isn't mounted untouched, one outside its dataset refused; sanoid snapshotting the repository's dataset and not a sibling replica or the pool; a damaged repository read back from a dataset snapshot; ZFS required, remote and shared datasets refused |
| `backups-server` | Two machines: the server places a client in a folder and one in a ZFS dataset with refquota and refreservation, makes passwords root's alone and accounts the server's alone, and a client whose dataset is mounted elsewhere is refused without keeping the others out; a client backs up and sees no other repository, can't sign in with a wrong password, can't delete; the server prunes by the client's retention, as its own user, and checks; the node exporter sees a client's dataset with its quota as its size, free space dropping as it fills; a client's repository damaged by mistake comes back from a sanoid snapshot of its dataset, and no other dataset gets snapshots; at its quota a backup fails at once (507), and the server's prune gets the space back with the quota restored, a snapshot holding the pruned data not counting against it; metrics for the last snapshot, a silent client, used and quota, and the disk holding each; refusals and the unpruned warning |
| `backups-sftp` | Two machines, the second an SSH server on port 23, like a Hetzner Storage Box: a host backs up over SFTP with its declared key, accepting only the declared host key, and a server with another key is refused; root's own SSH config, which sends the server's name elsewhere, isn't used; a copy through `rclone serve restic` as the key's forced command, append-only: the host adds, and can't forget, nor delete over SSH or SFTP with that key; an unreadable key is said; refusals |
| `foundation` | firn on, with stratus's defaults, each overridable; Authentik at `auth.<domain>`, public once an app is; certificates need a DNS host's token, any of lego's; a public app needs a tunnel; the secrets nobody types made once, root-only, never replaced, and a path of yours wins; `stratus_monitor` shipped with fixed values; names starting with `stratus` refused |
| `names` | Every unit and command the modules make starts with `stratus-`; what keeps another name is listed with why (no VM) |
| `docs` | Every option is in its page; every link resolves; the [options reference](docs/reference) matches the modules, rewritten with `nix run .#update-reference` (no VM) |

The VM tests need KVM.

## License

[AGPL-3.0](LICENSE).
