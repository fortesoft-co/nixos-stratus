# Copies out (services.stratus.backups.repositories.<name>.copyFrom): a
# host backs up to its local repository once, and copies the snapshots of
# the tiers an off-site repository takes to it, on a second machine
# running restic's REST server (append-only, private repositories,
# passwords). Only the selected tiers arrive, plus the inventory of a
# bulk item; the copy shares the local repository's chunking; a second
# copy sends nothing again; the host never prunes there and can't delete;
# an item comes back from the copy; the recovery secret opens it too.
{
  pkgs,
  self,
}:
let
  inherit (pkgs) lib;

  # The generic part on its own.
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
          services.stratus.backups = {
            enable = true;
            recoveryKeyFile = "/etc/backup-recovery";
            repositories.usb.path = "/mnt/backup/restic";
            items.docs = {
              paths = [ "/srv/docs" ];
              tier = "critical";
            };
            items.music = {
              paths = [ "/srv/music" ];
              tier = "bulk";
            };
          };
        }
        extra
      ];
    }).config;
  failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
  hasMessage = c: s: lib.any (lib.hasInfix s) (failed c);

  localOnly = evalWith { };
  withCopy = evalWith {
    services.stratus.backups.repositories.away = {
      url = "rest:https://backups.example.com/host/";
      copyFrom = "usb";
    };
  };
  away = withCopy.services.stratus.backups.repositories.away;
  usb = withCopy.services.stratus.backups.repositories.usb;
  direct = evalWith {
    services.stratus.backups.repositories.away.url = "sftp:backup@nas:/srv/restic";
  };
in
# Nothing off the host: a warning; a repository off it: none.
assert lib.any (lib.hasInfix "no repository is off the host") localOnly.warnings;
assert !lib.any (lib.hasInfix "no repository is off the host") withCopy.warnings;
# Off the host, the off-site defaults; on it, the local ones.
assert away.offsite && away.appendOnly && away.tiers == [ "critical" ];
assert away.retention.within == "90d" && away.retention.monthly == 12 && away.retention.yearly == 2;
assert away.prune.maxUnused == "10%";
assert !usb.offsite && !usb.appendOnly && usb.tiers == "all" && usb.retention.within == "30d";
# A copy gets items through its source: they back up once, locally.
assert withCopy.services.stratus.backups.items.docs.repositories == [ "usb" ];
assert withCopy.systemd.timers ? "stratus-backups-copy-away";
# Append-only: the host never forgets or prunes there.
assert !(withCopy.systemd.services ? "stratus-backups-prune-away");
assert withCopy.systemd.services ? "stratus-backups-prune-usb";
# A repository taking some tiers directly gets only those items.
assert
  direct.services.stratus.backups.items.docs.repositories == [
    "away"
    "usb"
  ];
assert direct.services.stratus.backups.items.music.repositories == [ "usb" ];
assert lib.elem pkgs.openssh direct.systemd.services.stratus-backup-docs.path;
# Nonsense refused.
assert hasMessage (evalWith {
  services.stratus.backups.repositories.both = {
    path = "/srv/r";
    url = "rest:https://x/";
  };
}) "set either path";
assert hasMessage (evalWith {
  services.stratus.backups.repositories.away = {
    url = "rest:https://x/";
    copyFrom = "nowhere";
  };
}) "copyFrom names a local repository";
assert hasMessage (evalWith {
  services.stratus.backups.repositories.away = {
    url = "rest:https://x/";
    copyFrom = "usb";
  };
  services.stratus.backups.items.docs.repositories = [ "away" ];
}) "docs list away, which copy another repository";
pkgs.testers.runNixOSTest {
  name = "stratus-backups-copies";

  nodes.server =
    { pkgs, ... }:
    {
      services.restic.server = {
        enable = true;
        listenAddress = "8000";
        appendOnly = true;
        privateRepos = true;
        htpasswd-file = "/var/lib/restic-htpasswd";
      };
      # Written before the server starts, however it's started (a
      # connection to its socket starts it).
      systemd.services.test-htpasswd = {
        requiredBy = [ "restic-rest-server.service" ];
        before = [ "restic-rest-server.service" ];
        serviceConfig.Type = "oneshot";
        serviceConfig.RemainAfterExit = true;
        script = ''
          ${pkgs.apacheHttpd}/bin/htpasswd -Bbc /var/lib/restic-htpasswd machine offsite-password-123
          chown restic /var/lib/restic-htpasswd
        '';
      };
      networking.firewall.allowedTCPPorts = [ 8000 ];
    };

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ self.nixosModules.backups ];

      environment.etc."backup-recovery".text = "recovery-secret-0123456789";
      environment.etc."offsite.env" = {
        text = ''
          RESTIC_REST_USERNAME=machine
          RESTIC_REST_PASSWORD="offsite-password-123"
        '';
        mode = "0400";
      };
      environment.systemPackages = [ pkgs.jq ];

      services.stratus.backups = {
        enable = true;
        recoveryKeyFile = "/etc/backup-recovery";
        metricsDir = "/var/lib/metrics";

        repositories = {
          usb.path = "/var/lib/backup-local";
          offsite = {
            url = "rest:http://server:8000/machine/";
            environmentFile = "/etc/offsite.env";
            copyFrom = "usb";
            limitUpload = 4096;
          };
        };

        items = {
          docs = {
            paths = [ "/srv/docs" ];
            tier = "critical";
          };
          photos = {
            paths = [ "/srv/photos" ];
            tier = "standard";
          };
          music = {
            paths = [ "/srv/music" ];
            tier = "bulk";
            inventory = true;
          };
        };
      };

      systemd.tmpfiles.rules = [
        "d /srv/docs 0755 root root -"
        "f /srv/docs/report.txt 0644 root root - v1"
        "d /srv/photos 0755 root root -"
        "f /srv/photos/cat.jpg 0644 root root - meow"
        "d /srv/music 0755 root root -"
        "f /srv/music/a.flac 0644 root root - flac"
      ];
    };

  testScript = ''
    import json

    keys = "/var/lib/stratus-backups/keys"
    local = f"restic -r /var/lib/backup-local -p {keys}/usb"
    remote = "rest:http://server:8000/machine/"
    creds = "set -a; . /etc/offsite.env; set +a;"

    def offsite(args, password=f"{keys}/offsite"):
        return machine.succeed(f"{creds} restic -r {remote} -p {password} {args}")

    def tags(snaps):
        return sorted(t for s in snaps for t in s["tags"] if t.startswith(("item:", "inventory:")))

    start_all()
    server.wait_for_open_port(8000)
    machine.wait_for_unit("multi-user.target")

    with subtest("the copy is created on the server, chunked like the local repository"):
        machine.wait_until_succeeds(
            "systemctl is-active stratus-backups-init-offsite.service || systemctl restart stratus-backups-init-offsite.service",
            timeout=120,
        )
        here = json.loads(machine.succeed(f"{local} cat config"))
        there = json.loads(offsite("cat config"))
        assert here["chunker_polynomial"] == there["chunker_polynomial"], (here, there)
        out = machine.succeed("journalctl -u stratus-backups-init-offsite.service -o cat")
        assert "chunked like usb" in out, out

    with subtest("items back up once, locally; nothing is sent until the copy runs"):
        machine.succeed("systemctl start stratus-backups-job-nightly.service")
        machine.wait_until_succeeds("! systemctl list-jobs --no-legend | grep -q backup-", timeout=120)
        assert tags(json.loads(machine.succeed(f"{local} snapshots --json"))) == [
            "inventory:music", "item:docs", "item:music", "item:photos"
        ]
        assert json.loads(offsite("snapshots --json")) == []

    with subtest("the copy takes only its tiers, and the bulk item's inventory"):
        machine.succeed("systemctl start stratus-backups-copy-offsite.service")
        assert tags(json.loads(offsite("snapshots --json"))) == ["inventory:music", "item:docs"]
        inv = offsite("dump latest /music.inventory.jsonl --tag inventory:music")
        rows = [json.loads(l) for l in inv.splitlines()]
        assert rows[0]["item"] == "music", rows
        assert [r["path"] for r in rows[1:]] == ["/srv/music/a.flac"], rows
        out = machine.succeed("journalctl -u stratus-backups-copy-offsite.service -o cat")
        assert "2 new snapshots copied from usb (critical)" in out, out

    with subtest("a second copy sends only what's new"):
        machine.succeed("systemctl start stratus-backups-copy-offsite.service")
        out = machine.succeed("journalctl -u stratus-backups-copy-offsite.service -o cat")
        assert "0 new snapshots copied" in out, out
        assert len(json.loads(offsite("snapshots --json"))) == 2

    with subtest("results are written as metrics"):
        out = machine.succeed("cat /var/lib/metrics/backups-copy-offsite.prom")
        assert 'stratus_backup_copy_last_run_success{repository="offsite",from="usb"} 1' in out, out

    with subtest("the host never prunes the copy, and the server refuses deletions"):
        machine.fail("systemctl cat stratus-backups-prune-offsite.service")
        snap = json.loads(offsite("snapshots --json"))[0]["id"]
        machine.fail(f"{creds} restic -r {remote} -p {keys}/offsite forget {snap}")
        assert len(json.loads(offsite("snapshots --json"))) == 2

    with subtest("the server's password is needed, and each host sees only its own"):
        machine.fail(f"restic -r {remote} -p {keys}/offsite snapshots")
        machine.fail(f"{creds} restic -r rest:http://server:8000/other/ -p {keys}/offsite init")

    with subtest("the recovery secret opens the copy"):
        offsite("snapshots", password="/etc/backup-recovery")

    with subtest("an item comes back from the copy"):
        machine.succeed("echo v2 >/srv/docs/report.txt")
        out = machine.succeed("stratus-restore docs --from offsite --yes 2>&1")
        assert "from offsite" in out, out
        assert machine.succeed("cat /srv/docs/report.txt").strip() == "v1"
        # Its safety backup went there too: the server takes additions.
        assert "pre-restore" in {t for s in json.loads(offsite("snapshots --json")) for t in s["tags"]}
        # Photos never went there.
        out = machine.fail("stratus-restore photos --from offsite --yes 2>&1")
        assert "isn't in offsite" in out, out
  '';
}
