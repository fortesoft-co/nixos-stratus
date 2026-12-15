# services.stratus.backups, its generic part. It evaluates alone, with
# nothing of stratus around it. On a machine: each item is its own unit and
# a job runs them one after another, a failing one not stopping the next;
# filters (exclude, include-only, size, marker files) and a prepare step
# shape the snapshot; an item goes to each of its destinations, one failing
# not stopping the others; passwords are made once and never replaced, and
# the recovery secret opens every repository; nothing touches a repository
# whose disk isn't mounted, so no repository is made under a bare mount
# point (what happened to two of ultracore's on 2026-07-11); results are
# written as metrics; prune and check run.
{
  pkgs,
  self,
}:
let
  inherit (pkgs) lib;

  # The generic part on its own: no foundation, no firn.
  standalone =
    extra:
    import "${pkgs.path}/nixos/lib/eval-config.nix" {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        ../modules/backups/generic
        {
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "/dev/sda";
            fsType = "ext4";
          };
          fileSystems."/mnt/backup" = {
            device = "/dev/sdb";
            fsType = "ext4";
          };
          system.stateVersion = "26.05";
          services.stratus.backups = {
            enable = true;
            destinations.usb.repository = "/mnt/backup/restic";
            items.documents.paths = [ "/home/alice/Documents" ];
          };
        }
        extra
      ];
    };
  alone = standalone { };
  failed = cfg: map (a: a.message) (lib.filter (a: !a.assertion) cfg.config.assertions);
  hasMessage = cfg: s: lib.any (m: lib.hasInfix s m) (failed cfg);
in
assert !(alone.options.services ? firn);
assert alone.config.systemd.services ? "backup-documents";
assert alone.config.systemd.services ? "backups-init-usb";
assert alone.config.systemd.timers ? "backups-job-nightly";
assert alone.config.services.stratus.backups.destinations.usb.mountPoint == "/mnt/backup";
assert lib.any (lib.hasInfix "recoveryKeyFile is not set") alone.config.warnings;
assert hasMessage (standalone { services.stratus.backups.items.documents.destinations = [ "nas" ]; }) "no such destination: nas";
assert hasMessage (standalone { services.stratus.backups.items.documents.job = "weekly"; }) "no such job: weekly";
assert hasMessage (standalone { services.stratus.backups.items.empty = { }; }) "empty have no paths";
pkgs.testers.runNixOSTest {
  name = "stratus-backups";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ self.nixosModules.backups ];

      virtualisation.emptyDiskImages = [ 256 ];
      virtualisation.fileSystems."/mnt/disk" = {
        device = "/dev/vdb";
        fsType = "ext4";
        autoFormat = true;
      };

      environment.etc."backup-recovery".text = "recovery-secret-0123456789";
      environment.systemPackages = [ pkgs.jq ];

      services.stratus.backups = {
        enable = true;
        recoveryKeyFile = "/etc/backup-recovery";
        metricsDir = "/var/lib/metrics";

        destinations = {
          # On its own disk: found through fileSystems.
          disk.repository = "/mnt/disk/restic";
          # On the root filesystem.
          local.repository = "/var/lib/backup-local";
          # A disk fileSystems doesn't know (like a ZFS dataset), never
          # mounted here.
          pool = {
            repository = "/srv/pool/restic";
            mountPoint = "/srv/pool";
          };
        };

        # Run by name: broken, db, docs, music.
        items = {
          broken = {
            prepare = "echo 'the database is down' >&2; exit 3";
            destinations = [ "local" ];
          };
          db = {
            prepare = ''echo dump-content >"$BACKUP_STAGING/db.dump"'';
            destinations = [ "local" ];
          };
          docs = {
            paths = [ "/srv/data/docs" ];
            tier = "critical";
            exclude = [ "*.tmp" ];
            maxFileSize = "1M";
            excludeIfPresent = [ ".nobackup" ];
            destinations = [
              "disk"
              "local"
            ];
          };
          music = {
            paths = [ "/srv/data/music" ];
            tier = "bulk";
            include = [ "*.flac" ];
            destinations = [ "disk" ];
          };
          # Its own job: one destination missing, the other fine.
          split = {
            paths = [ "/srv/data/docs" ];
            destinations = [
              "pool"
              "local"
            ];
            job = "weekly";
          };
        };
        jobs.weekly.schedule = "Sun *-*-* 03:00:00";
      };

      systemd.tmpfiles.rules = [
        "d /srv/data/docs 0755 root root -"
        "d /srv/data/docs/skip 0755 root root -"
        "f /srv/data/docs/skip/.nobackup 0644 root root -"
        "f /srv/data/docs/skip/x.txt 0644 root root - skipped"
        "f /srv/data/docs/a.txt 0644 root root - kept"
        "f /srv/data/docs/b.tmp 0644 root root - excluded"
        "d /srv/data/music/sub 0755 root root -"
        "f /srv/data/music/a.flac 0644 root root - flac"
        "f /srv/data/music/b.mp3 0644 root root - mp3"
        "f /srv/data/music/sub/c.FLAC 0644 root root - FLAC"
      ];
    };

  testScript = ''
    import json

    keys = "/var/lib/stratus-backups/keys"

    def restic(dest, repo, *args, password=None):
        pw = password or f"{keys}/{dest}"
        return machine.succeed(f"restic -r {repo} -p {pw} " + " ".join(args))

    def snapshots(dest, repo, item):
        return json.loads(restic(dest, repo, "snapshots", "--json", "--tag", f"item:{item}"))

    def files(dest, repo, item):
        out = restic(dest, repo, "ls", "--json", "latest", "--tag", f"item:{item}")
        nodes = [json.loads(l) for l in out.splitlines() if l.strip()]
        return {n["path"] for n in nodes if n.get("struct_type") == "node" and n.get("type") == "file"}

    def run_job():
        # The job only queues its items; done when none is queued or running.
        machine.succeed("systemctl start backups-job-nightly.service")
        machine.wait_until_succeeds("! systemctl list-jobs --no-legend | grep -q backup-", timeout=300)

    # Finished oneshots are unloaded, so `systemctl show` forgets them: the
    # journal keeps each run's outcome.
    def outcome(unit, description):
        out = machine.succeed(f"journalctl -u {unit} -o cat")
        if f"Finished {description}." in out:
            return "success"
        if f"Failed to start {description}." in out or "Failed with result" in out:
            return "failed"
        return "never ran"

    machine.wait_for_unit("multi-user.target")
    # Over maxFileSize (1M).
    machine.succeed("head -c 2000000 /dev/urandom >/srv/data/docs/big.bin")

    with subtest("repositories are created on their disks, with a password made for each"):
        machine.wait_for_unit("backups-init-disk.service")
        machine.wait_for_unit("backups-init-local.service")
        machine.succeed("test -f /mnt/disk/restic/config && test -f /var/lib/backup-local/config")
        assert machine.succeed(f"stat -c '%a %U' {keys}").strip() == "700 root"
        assert machine.succeed(f"stat -c '%a %U' {keys}/disk").strip() == "600 root"

    with subtest("the recovery secret opens every repository"):
        for dest, repo in [("disk", "/mnt/disk/restic"), ("local", "/var/lib/backup-local")]:
            restic(dest, repo, "cat config", password="/etc/backup-recovery")

    with subtest("a disk that isn't mounted gets no repository"):
        assert machine.succeed("systemctl is-failed backups-init-pool.service").strip() == "failed"
        machine.succeed("mkdir -p /srv/pool")
        machine.fail("systemctl restart backups-init-pool.service")
        assert machine.succeed("ls -A /srv/pool").strip() == ""
        out = machine.succeed("journalctl -u backups-init-pool.service")
        assert "/srv/pool isn't mounted" in out, out

    with subtest("a job runs every item, past one that fails"):
        run_job()
        assert outcome("backup-broken.service", "Back up broken") == "failed"
        for u in ["db", "docs", "music"]:
            assert outcome(f"backup-{u}.service", f"Back up {u}") == "success", u
        out = machine.succeed("journalctl -u backup-broken.service")
        assert "the database is down" in out and "prepare failed" in out, out

    with subtest("filters shape the snapshot"):
        for dest, repo in [("disk", "/mnt/disk/restic"), ("local", "/var/lib/backup-local")]:
            got = files(dest, repo, "docs")
            # The marker stays, as restic keeps it; the folder's contents don't.
            assert got == {"/srv/data/docs/a.txt", "/srv/data/docs/skip/.nobackup"}, (dest, got)
            assert "tier:critical" in snapshots(dest, repo, "docs")[0]["tags"]
        got = files("disk", "/mnt/disk/restic", "music")
        assert got == {"/srv/data/music/a.flac", "/srv/data/music/sub/c.FLAC"}, got

    with subtest("a prepare step's output is backed up"):
        got = files("local", "/var/lib/backup-local", "db")
        dump = "/var/lib/stratus-backups/staging/db/db.dump"
        assert got == {dump}, got
        out = restic("local", "/var/lib/backup-local", "dump", "latest", dump, "--tag", "item:db")
        assert out.strip() == "dump-content", out

    with subtest("results are written as metrics"):
        out = machine.succeed("cat /var/lib/metrics/backup-docs.prom")
        for dest in ["disk", "local"]:
            assert f'stratus_backup_last_success_timestamp_seconds{{item="docs",tier="critical",destination="{dest}"}}' in out, out
            assert f'stratus_backup_last_run_success{{item="docs",tier="critical",destination="{dest}"}} 1' in out, out
        out = machine.succeed("cat /var/lib/metrics/backup-broken.prom")
        assert 'stratus_backup_last_run_success{item="broken",tier="standard",destination="local"} 0' in out, out
        assert not any(l.startswith("stratus_backup_last_success_timestamp_seconds{") for l in out.splitlines()), out
        assert machine.succeed("stat -c %a /var/lib/metrics/backup-docs.prom").strip() == "644"

    with subtest("one destination failing doesn't stop the others"):
        machine.fail("systemctl start backup-split.service")
        assert len(snapshots("local", "/var/lib/backup-local", "split")) == 1
        out = machine.succeed("journalctl -u backup-split.service")
        assert "failed for pool" in out, out

    with subtest("a backup whose disk fails to mount writes nothing under the mount point"):
        machine.succeed("umount /mnt/disk && systemctl mask --runtime mnt-disk.mount")
        machine.fail("systemctl start backup-music.service")
        assert machine.succeed("ls -A /mnt/disk").strip() == ""
        machine.fail("systemctl restart backups-init-disk.service")
        assert machine.succeed("ls -A /mnt/disk").strip() == ""
        machine.succeed("systemctl unmask --runtime mnt-disk.mount && systemctl start mnt-disk.mount")
        machine.succeed("systemctl restart backups-init-disk.service")
        machine.succeed("systemctl start backup-music.service")
        assert len(snapshots("disk", "/mnt/disk/restic", "music")) == 2

    with subtest("a password is never replaced"):
        machine.succeed(f"cp {keys}/local /root/local-key")
        machine.succeed(f": >{keys}/local")
        machine.fail("systemctl restart backups-init-local.service")
        assert "is empty" in machine.succeed("journalctl -u backups-init-local.service")
        machine.succeed(f"rm {keys}/local")
        machine.fail("systemctl restart backups-init-local.service")
        machine.fail(f"test -e {keys}/local")
        assert "is gone" in machine.succeed("journalctl -u backups-init-local.service")
        machine.succeed(f"cp /root/local-key {keys}/local")
        machine.succeed("systemctl restart backups-init-local.service")

    with subtest("prune and check run"):
        machine.succeed("systemctl start backups-prune-local.service")
        machine.succeed("systemctl start backups-check-local.service")
        assert len(snapshots("local", "/var/lib/backup-local", "docs")) == 1

    with subtest("timers: one per job with items, prune and check per destination"):
        out = machine.succeed("systemctl list-timers --all --no-legend")
        for t in ["backups-job-nightly", "backups-job-weekly", "backups-prune-disk", "backups-check-local"]:
            assert t in out, (t, out)
  '';
}
