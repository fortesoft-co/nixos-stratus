# Repositories reached over SSH, as on a Hetzner Storage Box (SSH on port
# 23): a host backs up over SFTP with its declared key, accepting only the
# server's declared host key, and a server answering with another key is
# refused; nothing of root's own SSH setup is used. A copy goes through
# `rclone serve restic` as the key's forced command, with --append-only:
# the host adds, and can neither forget nor delete there, not even with
# that key over plain SSH. An unreadable key is said.
{
  pkgs,
  self,
}:
let
  inherit (pkgs) lib;
  keys = import "${pkgs.path}/nixos/tests/ssh-keys.nix" pkgs;

  # The box's host key, and another one (the client's own) to impersonate.
  hostKey = keys.snakeOilEd25519PublicKey;
  otherKey = keys.snakeOilPublicKey;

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
            items.docs.paths = [ "/srv/docs" ];
            repositories.local.path = "/srv/backup";
          };
        }
        extra
      ];
    }).config;
  failed = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
  hasMessage = c: s: lib.any (lib.hasInfix s) (failed c);
  ssh = {
    keyFile = "/run/keys/box";
    hostKeys = [ hostKey ];
  };

  sftp = evalWith {
    services.stratus.backups.repositories.box = {
      url = "sftp://backup@box.example.com:23//restic";
      inherit ssh;
    };
  };
  served = evalWith {
    services.stratus.backups.repositories.box = {
      url = "rclone:";
      ssh = ssh // {
        rcloneServe = "ssh://backup@box.example.com:23";
      };
      copyFrom = "local";
    };
  };
in
assert failed sftp == [ ];
assert failed served == [ ];
# ssh is there for both; rclone only where rclone runs here.
assert lib.elem pkgs.openssh sftp.systemd.services.stratus-backup-docs.path;
assert lib.elem pkgs.openssh served.systemd.services.stratus-backups-copy-box.path;
assert !lib.elem pkgs.rclone served.systemd.services.stratus-backups-copy-box.path;
# Off the host: append-only, so never pruned from here.
assert !(served.systemd.services ? stratus-backups-prune-box);
# Nonsense refused.
assert hasMessage (evalWith {
  services.stratus.backups.repositories.box.url = "sftp://backup@box.example.com:23//restic";
}) "box sign in over SSH: set ssh.keyFile and ssh.hostKeys";
assert hasMessage (evalWith {
  services.stratus.backups.repositories.box = {
    url = "sftp://backup@box.example.com:23//restic";
    ssh.keyFile = "/run/keys/box";
  };
}) "box sign in over SSH";
assert hasMessage (evalWith {
  services.stratus.backups.repositories.box = {
    url = "rest:https://backups.example.com/host/";
    inherit ssh;
  };
}) "box: ssh.keyFile and ssh.hostKeys are for an sftp: url or ssh.rcloneServe";
assert hasMessage (evalWith {
  services.stratus.backups.repositories.box = {
    url = "sftp://backup@box.example.com:23//restic";
    ssh = ssh // {
      rcloneServe = "ssh://backup@box.example.com:23";
    };
  };
}) "box: with ssh.rcloneServe, url is rclone:";
assert hasMessage (evalWith {
  services.stratus.backups.repositories.box = {
    url = "rclone:";
    ssh = ssh // {
      rcloneServe = "backup@box.example.com";
    };
  };
}) "box: ssh.rcloneServe is ssh://user@host:port";
pkgs.testers.runNixOSTest {
  name = "stratus-backups-sftp";

  nodes.box =
    { pkgs, ... }:
    {
      services.openssh = {
        enable = true;
        ports = [ 23 ];
        hostKeys = [
          {
            type = "ed25519";
            path = "/etc/ssh/ssh_host_ed25519_key";
          }
        ];
      };
      environment.etc."ssh/ssh_host_ed25519_key" = {
        source = keys.snakeOilEd25519PrivateKey;
        mode = "0600";
      };
      # What the forced command runs.
      environment.systemPackages = [ pkgs.rclone ];
      users.users = {
        backup = {
          isNormalUser = true;
          openssh.authorizedKeys.keys = [ keys.snakeOilPublicKey ];
        };
        # Only rclone serve restic, append-only, whatever the client asks.
        served = {
          isNormalUser = true;
          openssh.authorizedKeys.keys = [
            ''command="rclone serve restic --stdio --append-only /home/served/restic",restrict ${keys.snakeOilPublicKey}''
          ];
        };
      };
    };

  nodes.host =
    { pkgs, ... }:
    {
      imports = [ self.nixosModules.backups ];

      environment.systemPackages = [ pkgs.jq ];
      environment.etc."box-key" = {
        source = keys.snakeOilPrivateKey;
        mode = "0400";
      };
      environment.etc."backup-recovery".text = "recovery-secret-0123456789";
      # root's own SSH setup, which must not be used: it sends box
      # somewhere that doesn't exist.
      programs.ssh.extraConfig = ''
        Host box
          HostName nowhere.invalid
      '';

      services.stratus.backups =
        let
          ssh = {
            keyFile = "/etc/box-key";
            hostKeys = [ hostKey ];
          };
        in
        {
          enable = true;
          recoveryKeyFile = "/etc/backup-recovery";
          repositories = {
            local.path = "/srv/backup";
            box = {
              url = "sftp://backup@box:23//home/backup/restic";
              inherit ssh;
              tiers = "all";
            };
            served = {
              url = "rclone:";
              ssh = ssh // {
                rcloneServe = "ssh://served@box:23";
              };
              copyFrom = "local";
              tiers = "all";
            };
            # Answered by a server with another host key.
            impostor = {
              url = "sftp://backup@box:23//home/backup/impostor";
              ssh = ssh // {
                hostKeys = [ otherKey ];
              };
              tiers = "all";
            };
          };
          items = {
            docs = {
              paths = [ "/srv/docs" ];
              repositories = [
                "local"
                "box"
              ];
            };
            other = {
              paths = [ "/srv/docs" ];
              repositories = [ "impostor" ];
            };
          };
        };

      systemd.tmpfiles.rules = [
        "d /srv/docs 0755 root root -"
        "f /srv/docs/a 0644 root root - v1"
      ];
    };

  testScript = ''
    keys = "/var/lib/stratus-backups/keys"

    def sftp_restic(args):
        return (
            f"restic -p {keys}/box -r sftp://backup@box:23//home/backup/restic"
            " -o sftp.args='-i /etc/box-key -F /dev/null -o StrictHostKeyChecking=no' " + args
        )

    def served_restic(args):
        return (
            f"restic -p {keys}/served -r rclone:"
            " -o rclone.program='ssh -i /etc/box-key -F /dev/null -o StrictHostKeyChecking=no ssh://served@box:23 x' " + args
        )

    box.start()
    box.wait_for_unit("sshd.service")
    box.wait_for_open_port(23)
    host.start()
    host.wait_for_unit("multi-user.target")

    with subtest("backs up over SFTP, to the server whose host key it knows"):
        host.succeed("systemctl restart stratus-backups-init-local.service stratus-backups-init-box.service")
        host.succeed("systemctl start stratus-backup-docs.service")
        box.succeed("test -e /home/backup/restic/config")
        host.succeed(sftp_restic("snapshots --json") + " | jq -e 'length == 1'")
        assert host.succeed(sftp_restic("dump latest /srv/docs/a")).strip() == "v1"

    with subtest("root's own SSH setup isn't used"):
        host.fail("ssh -o BatchMode=yes -p 23 backup@box true")

    with subtest("a server answering with another host key is refused"):
        host.fail("systemctl restart stratus-backups-init-impostor.service")
        host.succeed("journalctl -u stratus-backups-init-impostor.service -o cat | grep -F 'Host key verification failed'")
        box.fail("test -e /home/backup/impostor")

    with subtest("a copy through rclone serve restic: append-only, enforced by the server"):
        host.succeed("systemctl restart stratus-backups-init-served.service")
        host.succeed("systemctl start stratus-backups-copy-served.service")
        box.succeed("test -e /home/served/restic/config")
        host.succeed(served_restic("snapshots --json") + " | jq -e 'length == 1'")
        # The host can't forget there, nor delete with that key over SSH.
        host.fail(served_restic("forget latest"))
        # Whatever is asked, the forced command runs instead.
        host.execute("timeout 30 ssh -i /etc/box-key -F /dev/null -o StrictHostKeyChecking=no -p 23 served@box rm -rf /home/served/restic </dev/null")
        host.execute("echo 'rm /home/served/restic/config' | timeout 30 sftp -i /etc/box-key -F /dev/null -o StrictHostKeyChecking=no -P 23 served@box")
        box.succeed("test -e /home/served/restic/config")
        host.succeed(served_restic("snapshots --json") + " | jq -e 'length == 1'")
        # And it keeps adding.
        host.succeed("echo v2 >/srv/docs/a && systemctl start stratus-backup-docs.service")
        host.succeed("systemctl start stratus-backups-copy-served.service")
        host.succeed(served_restic("snapshots --json") + " | jq -e 'length == 2'")

    with subtest("an unreadable key is said"):
        host.succeed("mv /etc/box-key /etc/box-key.away")
        host.fail("systemctl start stratus-backup-docs.service")
        host.succeed("journalctl -u stratus-backup-docs.service -o cat | grep -F 'box: its SSH key /etc/box-key can'")
        host.succeed("mv /etc/box-key.away /etc/box-key")
  '';
}
