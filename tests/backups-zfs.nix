# ZFS snapshots: an item backed up from a snapshot of its datasets (taken
# at once, the paths as they were, nothing stopped, the snapshot gone
# after), and a repository's own dataset snapshotted by sanoid, never its
# sibling (a replica) or the pool. A repository whose dataset isn't
# mounted is never touched; a damaged repository reads back from a
# dataset snapshot.
{
  pkgs,
  self,
}:
let
  inherit (pkgs) lib;

  evalWith =
    extra:
    (import "${pkgs.path}/nixos/lib/eval-config.nix" {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        ../modules/backups/generic
        {
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "/dev/sda";
            fsType = "ext4";
          };
          system.stateVersion = "26.05";
          boot.supportedFilesystems.zfs = true;
          networking.hostId = "8425e349";
          services.stratus.backups = {
            enable = true;
            recoveryKeyFile = "/etc/backup-recovery";
            repositories.usb = {
              path = "/mnt/backup/restic";
              zfs.dataset = "backup/restic";
            };
            items.docs = {
              paths = [ "/srv/docs" ];
              zfsSnapshot = true;
            };
          };
        }
        extra
      ];
    }).config;
  failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
  hasMessage = c: s: lib.any (lib.hasInfix s) (failed c);

  plain = evalWith { };
  sanoid = plain.services.sanoid.datasets."backup/restic";
in
# The repository's dataset alone, with its own retention and none of
# sanoid's defaults.
assert plain.services.sanoid.enable;
assert lib.attrNames plain.services.sanoid.datasets == [ "backup/restic" ];
assert !sanoid.recursive && sanoid.autosnap && sanoid.autoprune;
assert sanoid.hourly == 24 && sanoid.daily == 14 && sanoid.monthly == 3;
assert sanoid.frequently == 0 && sanoid.weekly == 0 && sanoid.yearly == 0;
# After ZFS's mounts, with its tools.
assert lib.elem "zfs-mount.service" plain.systemd.services.stratus-backup-docs.after;
assert lib.elem "zfs-mount.service" plain.systemd.services.stratus-backups-init-usb.after;
assert lib.elem plain.boot.zfs.package plain.systemd.services.stratus-backup-docs.path;
assert plain.assertions != [ ] && failed plain == [ ];
# Nonsense refused.
assert hasMessage (evalWith {
  boot.supportedFilesystems.zfs = lib.mkForce false;
}) "ZFS isn't enabled";
assert hasMessage (evalWith {
  services.stratus.backups.repositories.away = {
    url = "rest:https://x/";
    zfs.dataset = "backup/away";
  };
}) "away: zfs.dataset is for a repository on this host";
assert hasMessage (evalWith {
  services.stratus.backups.repositories.second = {
    path = "/mnt/backup/second";
    zfs.dataset = "backup/restic";
  };
}) "backup/restic hold more than one repository";
pkgs.testers.runNixOSTest {
  name = "stratus-backups-zfs";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ self.nixosModules.backups ];

      boot.supportedFilesystems.zfs = true;
      networking.hostId = "8425e349";
      virtualisation.emptyDiskImages = [ 1024 ];

      environment.etc."backup-recovery".text = "recovery-secret-0123456789";
      environment.systemPackages = [ pkgs.jq ];

      services.stratus.backups = {
        enable = true;
        recoveryKeyFile = "/etc/backup-recovery";
        # restic, changing a file on the live filesystem first when asked
        # (through PID 1's view, outside the backup's own): what's backed
        # up must be the file as it was when the snapshot was taken.
        package = pkgs.writeShellScriptBin "restic" ''
          if [ -e /run/change-during-backup ] && [[ " $* " == *" backup "* ]]; then
            echo after > /proc/1/root/srv/app/marker
          fi
          exec ${pkgs.restic}/bin/restic "$@"
        '';

        repositories = {
          zrepo = {
            path = "/mnt/restic";
            zfs.dataset = "tank/restic";
          };
          # A dataset mounted by mount(8), as fileSystems does.
          legacy = {
            path = "/mnt/legacy/restic";
            zfs.dataset = "tank/legacy";
            tiers = [ "critical" ];
          };
          # A dataset that doesn't hold the repository.
          wrong = {
            path = "/var/lib/wrong";
            zfs.dataset = "tank/elsewhere";
            tiers = [ "critical" ];
          };
        };

        items = {
          app = {
            paths = [ "/srv/app" ];
            zfsSnapshot = true;
            prepare = "echo dump >\"$BACKUP_STAGING/app.dump\"";
            repositories = [ "zrepo" ];
          };
          inside = {
            paths = [ "/srv/other/docs" ];
            zfsSnapshot = true;
            repositories = [ "zrepo" ];
          };
          notzfs = {
            paths = [ "/srv/plain" ];
            zfsSnapshot = true;
            repositories = [ "zrepo" ];
          };
          mixed = {
            paths = [ "/srv/mixed" ];
            zfsSnapshot = true;
            repositories = [ "zrepo" ];
          };
        };
      };

      systemd.tmpfiles.rules = [
        "d /srv/plain 0755 root root -"
        "f /srv/plain/p 0644 root root - plain"
      ];
    };

  testScript = ''
    keys = "/var/lib/stratus-backups/keys"
    repo = f"restic -r /mnt/restic -p {keys}/zrepo"

    machine.wait_for_unit("multi-user.target")

    with subtest("a pool, made after boot"):
        machine.succeed(
            "zpool create -m none tank /dev/vdb",
            "zfs create -o mountpoint=/srv/app tank/app",
            "zfs create tank/app/child",
            "zfs create -o mountpoint=/srv/other tank/other",
            "zfs create -o mountpoint=/srv/mixed tank/mixed",
            "mkdir -p /srv/mixed/tmp && mount -t tmpfs none /srv/mixed/tmp",
            "zfs create -o mountpoint=/mnt/restic tank/restic",
            "zfs create -o mountpoint=/tank/elsewhere tank/elsewhere",
            # Received from another machine: no snapshots but its own.
            "zfs create -o mountpoint=/tank/replica tank/replica",
            "echo replica >/tank/replica/r",
            "echo before >/srv/app/marker",
            "echo child >/srv/app/child/c",
            "mkdir /srv/other/docs && echo doc >/srv/other/docs/d.txt",
            "echo secret >/srv/other/secret",
        )

    with subtest("a repository whose dataset isn't mounted is never touched"):
        machine.succeed("zfs unmount tank/restic")
        machine.fail("systemctl restart stratus-backups-init-zrepo.service")
        machine.succeed("journalctl -u stratus-backups-init-zrepo.service -o cat | grep -F \"the dataset tank/restic isn't mounted\"")
        machine.succeed("test -z \"$(ls -A /mnt/restic)\"")
        machine.succeed("zfs mount tank/restic")
        machine.succeed("systemctl restart stratus-backups-init-zrepo.service")
        machine.succeed(f"{repo} cat config")

    with subtest("a dataset that doesn't hold the repository is refused"):
        machine.fail("systemctl restart stratus-backups-init-wrong.service")
        machine.succeed("journalctl -u stratus-backups-init-wrong.service -o cat | grep -F \"/var/lib/wrong isn't in the dataset tank/elsewhere\"")
        machine.fail("test -e /var/lib/wrong/config")

    with subtest("a legacy dataset is found where it's mounted"):
        machine.succeed("zfs create -o mountpoint=legacy tank/legacy", "mkdir -p /mnt/legacy /mnt/aside")
        machine.fail("systemctl restart stratus-backups-init-legacy.service")
        machine.succeed("journalctl -u stratus-backups-init-legacy.service -o cat | grep -F \"the dataset tank/legacy isn't mounted\"")
        machine.succeed("test -z \"$(ls -A /mnt/legacy)\"")
        # Mounted somewhere else: still not where the repository is.
        machine.succeed("mount -t zfs tank/legacy /mnt/aside")
        machine.fail("systemctl restart stratus-backups-init-legacy.service")
        machine.succeed("journalctl -u stratus-backups-init-legacy.service -o cat | grep -F \"/mnt/legacy/restic isn't in the dataset tank/legacy (mounted at /mnt/aside)\"")
        machine.succeed("test -z \"$(ls -A /mnt/legacy)\"")
        machine.succeed("umount /mnt/aside", "mount -t zfs tank/legacy /mnt/legacy")
        machine.succeed("systemctl restart stratus-backups-init-legacy.service")
        machine.succeed(f"restic -r /mnt/legacy/restic -p {keys}/legacy cat config")

    with subtest("an item backs up from a snapshot of its datasets"):
        machine.succeed("touch /run/change-during-backup")
        machine.succeed("systemctl start stratus-backup-app.service")
        machine.succeed("rm /run/change-during-backup")
        # Changed while restic ran; backed up as it was.
        machine.succeed("grep -qx after /srv/app/marker")
        assert machine.succeed(f"{repo} dump latest --tag item:app /srv/app/marker").strip() == "before"
        # Its child dataset in the same snapshot, and the prepare step's output.
        assert machine.succeed(f"{repo} dump latest --tag item:app /srv/app/child/c").strip() == "child"
        machine.succeed(f"{repo} ls latest --tag item:app | grep -F /staging/app/app.dump")
        machine.succeed("journalctl -u stratus-backup-app.service -o cat | grep -F 'from the ZFS snapshot tank/app@stratus-backup-app, tank/app/child@stratus-backup-app'")
        # Gone after, and the host never saw it mounted.
        machine.fail("zfs list -H -t snapshot -o name | grep stratus-backup")
        machine.fail("findmnt -n -o OPTIONS /srv/app | grep -w ro")
        machine.succeed("echo live >/srv/app/marker")

    with subtest("a path inside a dataset: only that path"):
        machine.succeed("systemctl start stratus-backup-inside.service")
        files = machine.succeed(f"{repo} ls latest --tag item:inside")
        assert "/srv/other/docs/d.txt" in files and "/srv/other/secret" not in files, files

    with subtest("what can't be snapshotted fails, loudly"):
        machine.fail("systemctl start stratus-backup-notzfs.service")
        machine.succeed("journalctl -u stratus-backup-notzfs.service -o cat | grep -F \"/srv/plain isn't on ZFS\"")
        machine.fail("systemctl start stratus-backup-mixed.service")
        machine.succeed("journalctl -u stratus-backup-mixed.service -o cat | grep -F \"/srv/mixed/tmp (tmpfs) is mounted under /srv/mixed and isn't ZFS\"")
        machine.fail("zfs list -H -t snapshot -o name | grep stratus-backup")

    with subtest("restore puts the snapshot's files back, after a safety backup from a snapshot"):
        machine.succeed("stratus-restore app --yes")
        machine.succeed("grep -qx before /srv/app/marker")
        machine.succeed(f"{repo} snapshots --tag pre-restore --json | jq -e 'length == 1'")
        assert machine.succeed(f"{repo} dump latest --tag pre-restore /srv/app/marker").strip() == "live"
        machine.fail("zfs list -H -t snapshot -o name | grep stratus-backup")

    with subtest("sanoid snapshots the repository's dataset, and nothing else"):
        machine.succeed("systemctl start sanoid.service")
        machine.wait_until_succeeds("zfs list -H -t snapshot -o name | grep -F tank/restic@autosnap_", timeout=60)
        machine.wait_until_fails("systemctl is-active sanoid.service", timeout=60)
        snaps = machine.succeed("zfs list -H -t snapshot -o name")
        for other in ["tank/replica@", "tank@", "tank/app@", "tank/other@"]:
            assert other not in snaps, snaps

    with subtest("a damaged repository reads back from a dataset snapshot"):
        snap = machine.succeed("zfs list -H -t snapshot -o name -s creation tank/restic | tail -1").strip().split("@")[1]
        machine.succeed("rm -rf /mnt/restic/snapshots /mnt/restic/index")
        machine.fail(f"{repo} snapshots --tag item:app --json | jq -e 'length > 0'")
        old = f"restic -r /mnt/restic/.zfs/snapshot/{snap} -p {keys}/zrepo --no-lock"
        machine.succeed(f"{old} snapshots --tag item:app --json | jq -e 'length > 0'")
        assert machine.succeed(f"{old} dump latest --tag item:app,scheduled /srv/app/marker").strip() == "before"
  '';
}
