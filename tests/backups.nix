# services.stratus.backups, its generic part. It evaluates alone, with
# nothing of stratus around it. On a machine: each item is its own unit and
# a job runs them one after another, a failing one not stopping the next;
# filters (exclude, include-only, size, marker files) and a prepare step
# shape the snapshot; an item goes to each of its repositories, one failing
# not stopping the others; passwords are made once and never replaced, and
# the recovery secret opens every repository; nothing touches a repository
# whose disk isn't mounted, so no repository is made under a bare mount
# point (what happened to two of ultracore's on 2026-07-11); results are
# written as metrics; prune and check run. stratus-restore puts an item
# back: it shows what would change and won't go ahead unasked, takes a
# safety backup first, stops the item's units, swaps the data in, runs the
# restore step, starts the units, and the safety backup undoes it; files
# can come back into a folder instead; a filtered item is laid over what's
# there; --all restores every item it can.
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
            repositories.usb.path = "/mnt/backup/restic";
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
assert alone.config.systemd.services ? "stratus-backup-documents";
assert alone.config.systemd.services ? "stratus-backups-init-usb";
assert alone.config.systemd.timers ? "stratus-backups-job-nightly";
assert alone.config.services.stratus.backups.repositories.usb.mountPoint == "/mnt/backup";
assert lib.any (lib.hasInfix "recoveryKeyFile is not set") alone.config.warnings;
assert hasMessage (standalone {
  services.stratus.backups.items.documents.repositories = [ "nas" ];
}) "no such repository: nas";
assert hasMessage (standalone {
  services.stratus.backups.items.documents.job = "weekly";
}) "no such job: weekly";
assert hasMessage (standalone {
  services.stratus.backups.items.empty = { };
}) "empty have no paths";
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

        repositories = {
          # On its own disk: found through fileSystems.
          disk.path = "/mnt/disk/restic";
          # On the root filesystem.
          local.path = "/var/lib/backup-local";
          # A disk fileSystems doesn't know (like a ZFS dataset), never
          # mounted here.
          pool = {
            path = "/srv/pool/restic";
            mountPoint = "/srv/pool";
          };
        };

        # Run by name: broken, db, docs, music.
        items = {
          broken = {
            prepare = "echo 'the database is down' >&2; exit 3";
            repositories = [ "local" ];
          };
          db = {
            prepare = ''echo dump-content >"$BACKUP_STAGING/db.dump"'';
            repositories = [ "local" ];
          };
          docs = {
            paths = [ "/srv/data/docs" ];
            tier = "critical";
            exclude = [ "*.tmp" ];
            maxFileSize = "1M";
            excludeIfPresent = [ ".nobackup" ];
            repositories = [
              "disk"
              "local"
            ];
          };
          music = {
            paths = [ "/srv/data/music" ];
            tier = "bulk";
            include = [ "*.flac" ];
            repositories = [ "disk" ];
          };
          # An app's data: files, a "database" dumped and loaded back, and
          # the service using them.
          app = {
            paths = [ "/srv/app/files" ];
            # Slow while /srv/app/slow exists, to overlap with a restore.
            prepare = ''
              [ ! -e /srv/app/slow ] || sleep 6
              cp /srv/app/db/value "$BACKUP_STAGING/db"
            '';
            restore = ''cp "$BACKUP_STAGING/db" /srv/app/db/value'';
            units = [ "fake-app.service" ];
            repositories = [ "local" ];
            job = "weekly";
          };
          # Its own job: one repository missing, the other fine.
          split = {
            paths = [ "/srv/data/docs" ];
            repositories = [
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
        "d /srv/app/files 0755 root root -"
        "d /srv/app/db 0755 root root -"
      ];
      systemd.services.fake-app = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
          ExecStartPost = "${pkgs.bash}/bin/sh -c 'echo started >>/srv/app/starts'";
        };
      };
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
        machine.succeed("systemctl start stratus-backups-job-nightly.service")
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
        machine.wait_for_unit("stratus-backups-init-disk.service")
        machine.wait_for_unit("stratus-backups-init-local.service")
        machine.succeed("test -f /mnt/disk/restic/config && test -f /var/lib/backup-local/config")
        assert machine.succeed(f"stat -c '%a %U' {keys}").strip() == "700 root"
        assert machine.succeed(f"stat -c '%a %U' {keys}/disk").strip() == "600 root"

    with subtest("the recovery secret opens every repository"):
        for dest, repo in [("disk", "/mnt/disk/restic"), ("local", "/var/lib/backup-local")]:
            restic(dest, repo, "cat config", password="/etc/backup-recovery")

    with subtest("a disk that isn't mounted gets no repository"):
        assert machine.succeed("systemctl is-failed stratus-backups-init-pool.service").strip() == "failed"
        machine.succeed("mkdir -p /srv/pool")
        machine.fail("systemctl restart stratus-backups-init-pool.service")
        assert machine.succeed("ls -A /srv/pool").strip() == ""
        out = machine.succeed("journalctl -u stratus-backups-init-pool.service")
        assert "/srv/pool isn't mounted" in out, out
        # Its metric names its own disk, not the one under the mount point.
        machine.succeed("systemctl restart stratus-backups-metrics.service")
        out = machine.succeed("cat /var/lib/metrics/backups-repo-pool.prom")
        assert 'stratus_backup_storage_info{repository="pool",mountpoint="/srv/pool"} 1' in out, out
        out = machine.succeed("cat /var/lib/metrics/backups-repo-local.prom")
        assert 'stratus_backup_storage_info{repository="local",mountpoint="/"} 1' in out, out

    with subtest("a job runs every item, past one that fails"):
        run_job()
        assert outcome("stratus-backup-broken.service", "Back up broken") == "failed"
        for u in ["db", "docs", "music"]:
            assert outcome(f"stratus-backup-{u}.service", f"Back up {u}") == "success", u
        out = machine.succeed("journalctl -u stratus-backup-broken.service")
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
            assert f'stratus_backup_last_success_timestamp_seconds{{item="docs",tier="critical",repository="{dest}"}}' in out, out
            assert f'stratus_backup_last_run_success{{item="docs",tier="critical",repository="{dest}"}} 1' in out, out
        out = machine.succeed("cat /var/lib/metrics/backup-broken.prom")
        assert 'stratus_backup_last_run_success{item="broken",tier="standard",repository="local"} 0' in out, out
        assert not any(l.startswith("stratus_backup_last_success_timestamp_seconds{") for l in out.splitlines()), out
        assert machine.succeed("stat -c %a /var/lib/metrics/backup-docs.prom").strip() == "644"

    with subtest("one repository failing doesn't stop the others"):
        machine.fail("systemctl start stratus-backup-split.service")
        assert len(snapshots("local", "/var/lib/backup-local", "split")) == 1
        out = machine.succeed("journalctl -u stratus-backup-split.service")
        assert "failed for pool" in out, out

    with subtest("a backup whose disk fails to mount writes nothing under the mount point"):
        machine.succeed("umount /mnt/disk && systemctl mask --runtime mnt-disk.mount")
        machine.fail("systemctl start stratus-backup-music.service")
        assert machine.succeed("ls -A /mnt/disk").strip() == ""
        machine.fail("systemctl restart stratus-backups-init-disk.service")
        assert machine.succeed("ls -A /mnt/disk").strip() == ""
        machine.succeed("systemctl unmask --runtime mnt-disk.mount && systemctl start mnt-disk.mount")
        machine.succeed("systemctl restart stratus-backups-init-disk.service")
        machine.succeed("systemctl start stratus-backup-music.service")
        assert len(snapshots("disk", "/mnt/disk/restic", "music")) == 2

    with subtest("a password is never replaced; a lost one is made again with the recovery secret"):
        machine.succeed(f"cp {keys}/local /root/local-key")
        machine.succeed(f": >{keys}/local")
        machine.fail("systemctl restart stratus-backups-init-local.service")
        assert "is empty" in machine.succeed("journalctl -u stratus-backups-init-local.service")
        # Gone, as on a rebuilt host: a new one, added with the recovery secret.
        machine.succeed(f"rm {keys}/local")
        machine.succeed("systemctl restart stratus-backups-init-local.service")
        assert "added with the recovery secret" in machine.succeed("journalctl -u stratus-backups-init-local.service")
        assert machine.succeed(f"stat -c '%a %U' {keys}/local").strip() == "600 root"
        machine.fail(f"cmp -s {keys}/local /root/local-key")
        restic("local", "/var/lib/backup-local", "cat config")
        # The old password still opens it: nothing was replaced.
        restic("local", "/var/lib/backup-local", "cat config", password="/root/local-key")
        machine.succeed(f"cp /root/local-key {keys}/local")
        machine.succeed("systemctl restart stratus-backups-init-local.service")

    with subtest("prune and check run"):
        machine.succeed("systemctl start stratus-backups-prune-local.service")
        machine.succeed("systemctl start stratus-backups-check-local.service")
        assert len(snapshots("local", "/var/lib/backup-local", "docs")) == 1

    def read(path):
        return machine.succeed(f"cat {path}").strip()

    def starts():
        return len(read("/srv/app/starts").splitlines())

    with subtest("restore: nothing replaced without --yes"):
        machine.succeed("echo v1 >/srv/app/files/a && echo keep >/srv/app/files/b && echo v1 >/srv/app/db/value")
        machine.succeed("systemctl start stratus-backup-app.service")
        machine.succeed("cp -p /srv/app/files/a /tmp/a.ref")
        machine.succeed("echo v2 >/srv/app/files/a && rm /srv/app/files/b && echo new >/srv/app/files/c && echo v2 >/srv/app/db/value")
        # Changed at the same size, its time set back to the backed-up
        # file's: still found, and put back.
        machine.succeed("touch -r /tmp/a.ref /srv/app/files/a")
        out = machine.fail("stratus-restore app </dev/null 2>&1")
        assert "--yes" in out, out
        assert read("/srv/app/files/a") == "v2" and read("/srv/app/db/value") == "v2"
        # Showing what would change creates nothing either: a folder that's
        # gone stays gone (a root-owned folder would lock the app out of it).
        machine.succeed("mv /srv/app/files /srv/app/files.away")
        out = machine.fail("stratus-restore app </dev/null 2>&1")
        assert "/srv/app/files: + a" in out, out
        machine.fail("test -e /srv/app/files")
        machine.succeed("mv /srv/app/files.away /srv/app/files")

    with subtest("restore: a safety backup first, the units stopped and started, the data and dump back"):
        before = starts()
        out = machine.succeed("stratus-restore app --yes 2>&1")
        assert "deleting" in out and "safety backup" in out, out
        assert read("/srv/app/files/a") == "v1" and read("/srv/app/files/b") == "keep"
        machine.fail("test -e /srv/app/files/c")
        assert read("/srv/app/db/value") == "v1"
        machine.succeed("systemctl is-active fake-app.service")
        assert starts() == before + 1, (before, starts())
        safety = [s for s in snapshots("local", "/var/lib/backup-local", "app") if "pre-restore" in s["tags"]]
        assert len(safety) == 1, safety
        undo = out.split("undo with: stratus-restore app --snapshot ")[1].split()[0]
        assert safety[0]["short_id"] == undo, (safety, undo)

    with subtest("restore: the safety backup undoes it, and latest means the latest scheduled backup"):
        machine.succeed(f"stratus-restore app --snapshot {undo} --no-safety-backup --yes")
        assert read("/srv/app/files/a") == "v2" and read("/srv/app/db/value") == "v2"
        machine.succeed("test -e /srv/app/files/c")
        machine.fail("test -e /srv/app/files/b")
        machine.succeed("stratus-restore app --no-safety-backup --yes")
        assert read("/srv/app/files/a") == "v1" and read("/srv/app/db/value") == "v1"

    with subtest("restore: files into a folder, nothing live touched"):
        machine.succeed("echo changed >/srv/data/docs/a.txt")
        machine.succeed("stratus-restore docs --path /srv/data/docs/a.txt --target /tmp/out")
        assert read("/tmp/out/srv/data/docs/a.txt") == "kept"
        assert read("/srv/data/docs/a.txt") == "changed"
        machine.succeed("stratus-restore docs --from disk --target /tmp/out2")
        machine.succeed("test -f /tmp/out2/srv/data/docs/a.txt")

    with subtest("restore: a filtered item is laid over what's there"):
        machine.succeed("echo changed >/srv/data/music/a.flac && echo new >/srv/data/music/new.mp3")
        machine.succeed("stratus-restore music --yes --no-safety-backup")
        assert read("/srv/data/music/a.flac") == "flac"
        machine.succeed("test -e /srv/data/music/new.mp3 && test -e /srv/data/music/b.mp3")

    with subtest("restore --all: every item it can, and says which it couldn't"):
        machine.succeed("echo v3 >/srv/app/files/a")
        out = machine.fail("stratus-restore --all --yes --no-safety-backup 2>&1")
        assert "not restored: broken" in out, out
        assert read("/srv/app/files/a") == "v1"
        assert read("/srv/data/docs/a.txt") == "kept"

    def latest_scheduled(item):
        snaps = [s for s in snapshots("local", "/var/lib/backup-local", item) if "scheduled" in s["tags"]]
        return sorted(snaps, key=lambda s: s["time"])[-1]

    def dumped(snap, path):
        return restic("local", "/var/lib/backup-local", "dump", snap["id"], path).strip()

    staged_db = "/var/lib/stratus-backups/staging/app/db"

    with subtest("a restore started during the item's backup waits, and restores what was latest when asked"):
        # Live data now v1; latest scheduled backup has v1. Change it, and
        # back it up slowly.
        asked_for = latest_scheduled("app")
        machine.succeed("echo v4 >/srv/app/files/a && echo v4 >/srv/app/db/value && touch /srv/app/slow")
        machine.succeed("systemctl start --no-block stratus-backup-app.service")
        machine.wait_until_succeeds("grep -q stratus-backup-app.service /var/lib/stratus-backups/locks/app.lock")
        out = machine.succeed("stratus-restore app --yes 2>&1")
        assert "waiting for stratus-backup-app.service" in out, out
        assert f"restoring backup {asked_for['short_id']}" in out, out
        assert read("/srv/app/files/a") == "v1" and read("/srv/app/db/value") == "v1"
        # The backup it waited for finished whole: v4, dump included.
        taken = latest_scheduled("app")
        assert taken["id"] != asked_for["id"]
        assert dumped(taken, "/srv/app/files/a") == "v4" and dumped(taken, staged_db) == "v4"

    with subtest("a backup started during a restore waits, and backs up the restored data"):
        machine.succeed("echo v5 >/srv/app/files/a && echo v5 >/srv/app/db/value")
        machine.succeed(
            "systemd-run --no-block --unit=test-restore sh -c"
            " '/run/current-system/sw/bin/stratus-restore app --snapshot " + taken["short_id"]
            + " --yes >/tmp/restore.log 2>&1; echo $? >/tmp/restore.rc'"
        )
        machine.wait_until_succeeds(
            "grep -q stratus-restore /var/lib/stratus-backups/locks/app.lock || test -f /tmp/restore.rc", timeout=60
        )
        machine.fail("test -f /tmp/restore.rc")
        machine.succeed("systemctl start stratus-backup-app.service")
        machine.wait_until_succeeds("test -f /tmp/restore.rc")
        assert read("/tmp/restore.rc") == "0", read("/tmp/restore.log")
        assert "waiting for stratus-restore" in machine.succeed("journalctl -u stratus-backup-app.service")
        assert read("/srv/app/files/a") == "v4" and read("/srv/app/db/value") == "v4"
        after = latest_scheduled("app")
        assert dumped(after, "/srv/app/files/a") == "v4" and dumped(after, staged_db) == "v4"
        machine.succeed("rm /srv/app/slow")

    with subtest("prune keeps the safety backup by its own retention"):
        machine.succeed("systemctl start stratus-backups-prune-local.service")
        assert any("pre-restore" in s["tags"] for s in snapshots("local", "/var/lib/backup-local", "app"))

    with subtest("timers: one per job with items, prune and check per repository"):
        out = machine.succeed("systemctl list-timers --all --no-legend")
        for t in ["stratus-backups-job-nightly", "stratus-backups-job-weekly", "stratus-backups-prune-disk", "stratus-backups-check-local"]:
            assert t in out, (t, out)
  '';
}
