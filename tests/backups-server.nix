# The private backup server (services.stratus.backups.server): a client
# backs up to its own repository there and sees no other; it can add, never
# delete; the server prunes by the client's retention, as the server's
# user; a client in a ZFS dataset of its own fails loudly at its quota and
# gets space back from the server's prune; a client whose dataset can't be
# set up doesn't keep the others out; passwords made on the server stay
# root's; the server's metrics say when each client last sent a snapshot,
# and what it stores of its quota.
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
          services.stratus.backups.server = {
            enable = true;
            clients.laptop = {
              repositoryPasswordFile = "/run/keys/laptop";
              zfs = {
                dataset = "tank/backups/laptop";
                quota = "500G";
              };
            };
            clients.phone = { };
          };
        }
        extra
      ];
    }).config;
  failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
  hasMessage = c: s: lib.any (lib.hasInfix s) (failed c);

  plain = evalWith { };
  prune = plain.systemd.services.backups-server-prune-laptop;
in
assert failed plain == [ ];
# Private, append-only repositories, behind the accounts setup writes.
assert plain.services.restic.server.privateRepos && plain.services.restic.server.appendOnly;
assert plain.services.restic.server.listenAddress == "127.0.0.1:8100";
# Pruned and checked as the server's user, with the password handed to the
# unit alone, and the quota lifted meanwhile.
assert prune.serviceConfig.User == "restic";
assert prune.serviceConfig.LoadCredential == "password:/run/keys/laptop";
assert lib.hasSuffix "zfs set quota=none tank/backups/laptop" prune.serviceConfig.ExecStartPre;
assert lib.hasSuffix "zfs set quota=500G tank/backups/laptop" prune.serviceConfig.ExecStopPost;
assert plain.systemd.timers ? backups-server-check-laptop;
# Nothing prunes a client without its repository's password: said.
assert !(plain.systemd.services ? backups-server-prune-phone);
assert lib.any (lib.hasInfix "phone\nhave no repositoryPasswordFile") plain.warnings;
# Nonsense refused.
assert hasMessage (evalWith {
  services.stratus.backups.server.clients.phone.zfs.quota = "1G";
}) "phone: zfs.quota and zfs.reservation need zfs.dataset";
assert hasMessage (evalWith {
  services.stratus.backups.server.clients.phone.zfs.dataset = "tank/backups/laptop";
}) "tank/backups/laptop hold more than one client";
assert hasMessage (evalWith {
  boot.supportedFilesystems.zfs = lib.mkForce false;
}) "laptop have ZFS datasets, but ZFS isn't enabled";
assert hasMessage (evalWith {
  services.stratus.backups.server.clients."Laptop" = { };
}) "names take lowercase letters, digits and -: Laptop";
pkgs.testers.runNixOSTest {
  name = "stratus-backups-server";

  nodes.server =
    { pkgs, ... }:
    {
      imports = [ self.nixosModules.backups ];

      boot.supportedFilesystems.zfs = true;
      networking.hostId = "8425e349";
      virtualisation.emptyDiskImages = [ 512 ];
      networking.firewall.allowedTCPPorts = [ 8100 ];
      environment.systemPackages = [ pkgs.restic ];

      environment.etc."alice-http".text = "alice-sign-in-123";
      environment.etc."alice-repo".text = "alice-repository-123";
      environment.etc."bob-repo".text = "bob-repository-123";

      services.stratus.backups = {
        metricsDir = "/var/lib/metrics";
        server = {
          enable = true;
          listenAddress = "8100";
          clients = {
            alice = {
              passwordFile = "/etc/alice-http";
              repositoryPasswordFile = "/etc/alice-repo";
              retention = {
                within = null;
                daily = 1;
                monthly = null;
                yearly = null;
              };
            };
            bob = {
              repositoryPasswordFile = "/etc/bob-repo";
              zfs = {
                dataset = "tank/backups/bob";
                quota = "40M";
                reservation = "10M";
              };
            };
            # Never backs up.
            carol.staleAfter = "1h";
            # Its dataset is mounted elsewhere.
            dave.zfs.dataset = "tank/elsewhere";
          };
        };
      };
    };

  nodes.client =
    { pkgs, ... }:
    {
      imports = [ self.nixosModules.backups ];

      environment.etc."backup-recovery".text = "recovery-secret-0123456789";
      environment.etc."alice-repo".text = "alice-repository-123";
      environment.etc."bob-repo".text = "bob-repository-123";
      environment.etc."alice.env" = {
        text = ''
          RESTIC_REST_USERNAME=alice
          RESTIC_REST_PASSWORD=alice-sign-in-123
        '';
        mode = "0400";
      };
      environment.systemPackages = [ pkgs.jq ];

      services.stratus.backups = {
        enable = true;
        recoveryKeyFile = "/etc/backup-recovery";
        repositories = {
          alice = {
            url = "rest:http://server:8100/alice/";
            environmentFile = "/etc/alice.env";
            passwordFile = "/etc/alice-repo";
            tiers = "all";
          };
          # Signed in with the password the server made, written here by
          # the test.
          bob = {
            url = "rest:http://server:8100/bob/";
            environmentFile = "/run/bob.env";
            passwordFile = "/etc/bob-repo";
            tiers = "all";
          };
        };
        items = {
          docs = {
            paths = [ "/srv/docs" ];
            repositories = [ "alice" ];
          };
          big = {
            paths = [ "/srv/big" ];
            repositories = [ "bob" ];
          };
        };
      };

      systemd.tmpfiles.rules = [
        "d /srv/docs 0755 root root -"
        "f /srv/docs/a 0644 root root - v1"
        "d /srv/big 0755 root root -"
      ];
    };

  testScript = ''
    import json

    repos = "/var/lib/stratus-backup-server/repositories"
    alice = "set -a; . /etc/alice.env; set +a; restic -p /etc/alice-repo"

    start_all()
    server.wait_for_unit("multi-user.target")
    client.wait_for_unit("multi-user.target")

    with subtest("a client whose dataset can't be set up doesn't keep the others out"):
        server.succeed(
            "zpool create -m none tank /dev/vdb",
            "zfs create -o mountpoint=none tank/backups",
            "zfs create -o mountpoint=/elsewhere tank/elsewhere",
        )
        server.fail("systemctl restart backups-server-setup.service")
        server.succeed(f"journalctl -u backups-server-setup.service -o cat | grep -F 'dave: the dataset tank/elsewhere is mounted at /elsewhere, not {repos}/dave'")
        # Placed: bob in a dataset of its own, limited; alice in a folder.
        assert server.succeed("zfs get -H -o value mountpoint,quota,reservation tank/backups/bob").split() == [f"{repos}/bob", "40M", "10M"]
        server.succeed(f"test \"$(stat -c '%U %a' {repos}/alice)\" = 'restic 700'")
        server.succeed(f"test \"$(stat -c '%U %a' {repos}/bob)\" = 'restic 700'")
        # Accounts for those that are ready, readable by the server alone.
        server.succeed("test \"$(stat -c '%U %a' /var/lib/stratus-backup-server/accounts)\" = 'restic 400'")
        accounts = server.succeed("cut -d: -f1 /var/lib/stratus-backup-server/accounts").split()
        assert accounts == ["alice", "bob", "carol"], accounts
        # Passwords made here: root's alone.
        server.succeed("test \"$(stat -c '%U %a' /var/lib/stratus-backup-server/keys/carol)\" = 'root 400'")

    with subtest("a client backs up to its own repository"):
        bob_pw = server.succeed("cat /var/lib/stratus-backup-server/keys/bob").strip()
        client.succeed(f"printf 'RESTIC_REST_USERNAME=bob\\nRESTIC_REST_PASSWORD=%s\\n' '{bob_pw}' >/run/bob.env && chmod 400 /run/bob.env")
        client.succeed("systemctl restart backups-init-alice.service backups-init-bob.service")
        client.succeed("systemctl start backup-docs.service")
        client.succeed(f"{alice} -r rest:http://server:8100/alice/ snapshots --json | jq -e 'length == 1'")
        server.succeed(f"test -e {repos}/alice/config")

    with subtest("and sees no other"):
        client.fail(f"{alice} -r rest:http://server:8100/bob/ cat config")
        client.fail(f"{alice} -r rest:http://server:8100/ cat config")
        client.fail("RESTIC_REST_USERNAME=alice RESTIC_REST_PASSWORD=wrong restic -p /etc/alice-repo -r rest:http://server:8100/alice/ cat config")

    with subtest("it can add, never delete"):
        snap = json.loads(client.succeed(f"{alice} -r rest:http://server:8100/alice/ snapshots --json"))[0]["id"]
        client.fail(f"{alice} -r rest:http://server:8100/alice/ forget {snap}")
        client.succeed(f"{alice} -r rest:http://server:8100/alice/ snapshots --json | jq -e 'length == 1'")

    with subtest("the server prunes by the client's retention, as its own user"):
        for v in ["v2", "v3"]:
            client.succeed(f"echo {v} >/srv/docs/a && systemctl start backup-docs.service")
        client.succeed(f"{alice} -r rest:http://server:8100/alice/ snapshots --json | jq -e 'length == 3'")
        server.succeed("systemctl start backups-server-prune-alice.service")
        client.succeed(f"{alice} -r rest:http://server:8100/alice/ snapshots --json | jq -e 'length == 1'")
        assert client.succeed(f"{alice} -r rest:http://server:8100/alice/ dump latest /srv/docs/a").strip() == "v3"
        # Everything still the server's: it reads and adds as before.
        server.succeed(f"test -z \"$(find {repos}/alice ! -user restic)\"")
        client.succeed("echo v4 >/srv/docs/a && systemctl start backup-docs.service")
        server.succeed("systemctl start backups-server-check-alice.service")

    with subtest("at its quota, a backup fails loudly; the server's prune gets the space back"):
        client.succeed("head -c 60M /dev/urandom >/srv/big/blob")
        client.fail("systemctl start backup-big.service")
        client.succeed("journalctl -u backup-big.service -o cat | grep -F 'big: failed for bob'")
        client.succeed("journalctl -u backup-big.service -o cat | grep -F '507 Insufficient Storage'")
        server.succeed("systemctl start backups-server-prune-bob.service")
        assert server.succeed("zfs get -H -o value quota tank/backups/bob").strip() == "40M"
        assert int(server.succeed("zfs get -H -p -o value used tank/backups/bob")) < 10 * 1024 * 1024
        client.succeed("rm /srv/big/blob && echo small >/srv/big/s && systemctl start backup-big.service")

    with subtest("its metrics: each client's last snapshot, and its quota"):
        server.succeed("systemctl start backups-server-metrics.service")
        m = server.succeed("cat /var/lib/metrics/stratus-backup-server-*.prom")
        assert 'stratus_backup_server_last_snapshot_timestamp_seconds{client="alice"}' in m, m
        assert 'stratus_backup_server_last_snapshot_timestamp_seconds{client="carol"}' not in m, m
        assert 'stratus_backup_server_declared_timestamp_seconds{client="carol"}' in m, m
        assert 'stratus_backup_server_stale_after_seconds{client="carol"} 3600' in m, m
        assert 'stratus_backup_server_quota_bytes{client="bob"} 41943040' in m, m
        assert 'stratus_backup_server_used_bytes{client="bob"}' in m, m
  '';
}
