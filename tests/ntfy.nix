# services.stratus.ntfy on the foundation. Accounts and their access come
# from config, with passwords hashed on the host and tokens from files;
# nobody without an account gets in; the host's alerts are published over
# loopback by an account that may only write to the alerts topic, and a
# failing unit arrives there. Then a switch to a config that keeps ntfy in
# services.stratus.stateDir, drops an account and gives stratus_monitor a
# password.
{
  pkgs,
  self,
}:
let
  inherit (pkgs) lib;

  tokens = {
    bob = "tk_bobphone0123456789abcdefghijk";
  };

  base = {
    security.acme = {
      acceptTerms = true;
      defaults.email = "admin@example.com";
    };
    services.firn.dns.upstreamServers = [ "127.0.0.53" ];
    services.firn.tunnelConfig.cloudflare.dnsTokenFile = "/run/test-secrets/dns-token";
    services.stratus = {
      enable = true;
      domain = "example.com";
      address = "127.0.0.1";
      secrets.generate = true;
    };
    services.stratus.ntfy = {
      enable = true;
      users = {
        alice.passwordFile = "/run/test-secrets/alice";
        bob.tokens.phone = "/run/test-secrets/bob-phone";
        carol = {
          passwordFile = "/run/test-secrets/carol";
          admin = true;
        };
      };
    };
  };

  evalWith =
    extra:
    (import "${pkgs.path}/nixos/lib/eval-config.nix" {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        self.nixosModules.ntfy
        base
        {
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "/dev/null";
            fsType = "ext4";
          };
          system.stateVersion = "26.05";
        }
        extra
      ];
    }).config;
  failing = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);
  refuses = text: extra: lib.any (lib.hasInfix text) (failing (evalWith extra));

  plain = evalWith { };
  n = plain.services.ntfy-sh.settings;
in
# Named under the foundation's domain, closed to anyone without an account.
assert failing plain == [ ];
assert plain.services.firn.web.vhosts ? "ntfy.example.com";
assert n.base-url == "https://ntfy.example.com" && n.auth-default-access == "deny-all";
assert !n.enable-signup;
# Access from config; an admin gets none (it has every topic), the alerts
# account only writes, and stratus_monitor sleeps until it has a password.
assert
  lib.sort lib.lessThan n.auth-access == [
    "alice:alerts:read-only"
    "bob:alerts:read-only"
    "stratus_alerts:alerts-authentik:write-only"
    "stratus_alerts:alerts-host:write-only"
    "stratus_alerts:alerts-ntfy:write-only"
    "stratus_alerts:alerts:write-only"
  ];
# The host's alerts go to it, with a token made on the host: each to the
# topic with every alert, and its app's (Authentik's, ntfy's) or the host's.
assert plain.services.firn.alerts.enable;
assert lib.hasSuffix "alert.py" (lib.elemAt plain.services.firn.alerts.command 2);
assert plain.services.stratus.ntfy.alerts.routes.authentik.topic == "alerts-authentik";
assert lib.elem "ntfy-sh.service" plain.services.firn.alerts.units;
assert plain.services.stratus.secrets.generated ? ntfy-alerts-token;
assert lib.elem "ntfy-sh.service" plain.systemd.services.stratus-secrets.requiredBy;
assert plain.systemd.services."firn-alert-failed@".requires == [ "stratus-ntfy-alerts-token.service" ];
# Renaming the topic moves everyone's access.
assert lib.elem "alice:alarms:read-only" (evalWith { services.stratus.ntfy.topics.alerts = "alarms"; })
.services.ntfy-sh.settings.auth-access;
# A route's topic can be renamed; the alerts account may write to it.
assert lib.elem "stratus_alerts:sign-in:write-only" (evalWith {
  services.stratus.ntfy.alerts.routes.authentik.topic = "sign-in";
}).services.ntfy-sh.settings.auth-access;
# Your own alert command wins, and then nothing waits for ntfy's token;
# your own URLs go alongside.
assert
  let
    c = evalWith { services.firn.alerts.command = "/run/mine"; };
  in
  c.services.firn.alerts.command == [ "/run/mine" ] && c.systemd.services."firn-alert-failed@".requires == [ ];
assert
  let
    c = evalWith { services.firn.alerts.urlsFile = "/run/mine"; };
  in
  c.services.firn.alerts.urlsFile == "/run/mine"
  && c.systemd.services."firn-alert-failed@".requires == [ "stratus-ntfy-alerts-token.service" ];
# Loopback, where the host's alerts come from, isn't rate limited; unless
# the tunnel's requests come from loopback too.
assert n.visitor-request-limit-exempt-hosts == "127.0.0.1/32,::1/128";
assert
  let
    c = evalWith {
      services.stratus.ntfy.public = true;
      services.firn.web.realIp.header = null;
    };
  in
  !(c.services.ntfy-sh.settings ? visitor-request-limit-exempt-hosts)
  && lib.any (lib.hasInfix "Loopback is left") c.warnings;
assert (evalWith { services.stratus.ntfy.public = true; }).services.ntfy-sh.settings ? visitor-request-limit-exempt-hosts;
# Public: through the tunnel.
assert lib.elem "ntfy" (evalWith { services.stratus.ntfy.public = true; }).services.stratus.publicApps;
# Its folder: ntfy/ in the foundation's stateDir, with a fixed user.
assert
  let
    c = evalWith { services.stratus.stateDir = "/srv/stratus"; };
  in
  c.services.ntfy-sh.settings.auth-file == "/srv/stratus/ntfy/user.db"
  && !c.systemd.services.ntfy-sh.serviceConfig.DynamicUser;
# What the build refuses.
assert refuses "names starting with firn or stratus are for accounts stratus ships, not: Stratus-ops" {
  services.stratus.ntfy.users.Stratus-ops.passwordFile = "/run/x";
};
assert refuses "dave need a passwordFile, tokens, or both" { services.stratus.ntfy.users.dave = { }; };
assert refuses "token labels take letters" {
  services.stratus.ntfy.users.alice.tokens."a:b" = "/run/x";
};
assert refuses "stratus_monitor reads; it can't be an admin" {
  services.stratus.ntfy.users.stratus_monitor.admin = true;
};
assert refuses "services.stratus.ntfy.alerts.tokenFile: set it" {
  services.stratus.secrets.generate = lib.mkForce false;
  services.firn.authentik.secrets.AUTHENTIK_SECRET_KEY = "/run/x";
};
pkgs.testers.runNixOSTest {
  name = "stratus-ntfy";

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [
        self.nixosModules.ntfy
        base
      ];

      virtualisation.memorySize = 6144;
      virtualisation.cores = 4;
      virtualisation.diskSize = 4096;

      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
      ];

      systemd.services.test-secrets = {
        wantedBy = [ "multi-user.target" ];
        before = [
          "firn-authentik-secrets.service"
          "ntfy-sh.service"
        ];
        requiredBy = [
          "firn-authentik-secrets.service"
          "ntfy-sh.service"
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          install -d -m 0700 /run/test-secrets
          umask 077
          echo 'akadmin-password-1' > /run/test-secrets/ak-admin
          echo 'unused' > /run/test-secrets/dns-token
          echo 'alice-password-1' > /run/test-secrets/alice
          echo 'carol-password-1' > /run/test-secrets/carol
          echo 'monitor-password-1' > /run/test-secrets/monitor
          echo '${tokens.bob}' > /run/test-secrets/bob-phone
        '';
      };

      services.firn.authentik.bootstrap = {
        email = "admin@example.com";
        passwordFile = "/run/test-secrets/ak-admin";
      };

      # A unit that fails when asked, watched by the host's alerts.
      systemd.services.boom = {
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.coreutils}/bin/false";
        };
      };
      # And one an app claims: its alerts go to that app's topic.
      systemd.services.boomapp = {
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.coreutils}/bin/false";
        };
      };
      services.firn.alerts.units = [
        "boom.service"
        "boomapp.service"
      ];
      services.stratus.ntfy.alerts.routes.boomapp.units = [ "boomapp*" ];

      # ntfy kept in stratus's folder, bob gone, stratus_monitor awake.
      # firn's own state stays put: test VMs don't carry its bind mounts.
      specialisation.relocated.configuration = {
        services.stratus.stateDir = "/srv/stratus";
        services.firn.stateDir = lib.mkForce null;
        services.stratus.secrets.dir = lib.mkForce "/var/lib/stratus/secrets";
        services.stratus.ntfy.users = lib.mkForce {
          alice.passwordFile = "/run/test-secrets/alice";
          carol = {
            passwordFile = "/run/test-secrets/carol";
            admin = true;
          };
          stratus_monitor.passwordFile = "/run/test-secrets/monitor";
        };
      };
    };

  testScript = ''
    import json

    url = "http://127.0.0.1:2586"
    env_file = "/run/stratus-ntfy/env"

    def code(args):
        return machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {args}").strip()

    def can_read(auth, topic="alerts"):
        return code(f"{auth} '{url}/{topic}/json?poll=1'") == "200"

    def can_write(auth, topic="alerts"):
        return code(f"{auth} -d hello '{url}/{topic}'") == "200"

    alice = "-u alice:alice-password-1"
    carol = "-u carol:carol-password-1"
    bob = "-H 'Authorization: Bearer ${tokens.bob}'"
    nobody = ""

    machine.wait_for_unit("ntfy-sh.service")
    machine.wait_for_open_port(2586)

    with subtest("the declared accounts, and nobody else"):
        listed = machine.succeed("ntfy user list 2>&1")
        for name in ["alice", "bob", "carol", "stratus_alerts"]:
            assert f"user {name}" in listed, listed
        assert "stratus_monitor" not in listed, listed
        assert "user carol (role: admin" in listed, listed

    with subtest("each account gets what config gives it"):
        assert can_read(alice) and not can_write(alice)
        assert can_read(bob) and not can_write(bob)
        assert can_read(carol) and can_write(carol, "anything")
        assert not can_read(alice, "other")
        assert not can_read(nobody) and not can_write(nobody)
        assert not can_read("-u alice:wrong")

    with subtest("the alerts account only publishes, to the alert topics"):
        key = machine.succeed("cat /var/lib/stratus/secrets/ntfy-alerts-token")
        alerts = f"-H 'Authorization: Bearer tk_{key[:29]}'"
        assert can_write(alerts) and not can_read(alerts)
        for topic in ["alerts-host", "alerts-authentik", "alerts-ntfy", "alerts-boomapp"]:
            assert can_write(alerts, topic), topic
        assert not can_write(alerts, "other")
        # Its token, for the alert units: root's alone.
        machine.wait_for_unit("stratus-ntfy-alerts-token.service")
        assert machine.succeed("cat /run/stratus-ntfy-alerts/token").strip() == f"tk_{key[:29]}"
        assert machine.succeed("stat -c '%a %U' /run/stratus-ntfy-alerts/token").strip() == "600 root"

    def titles(topic):
        out = machine.succeed(f"curl -sf {carol} '{url}/{topic}/json?poll=1'")
        return [json.loads(l).get("title", "") for l in out.splitlines()]

    with subtest("a failing unit is an alert on the topic with all, and on the host's"):
        machine.fail("systemctl start boom.service")
        machine.wait_until_succeeds(
            f"curl -sf {alice} '{url}/alerts/json?poll=1' | grep -q 'boom.service failed'", timeout=180
        )
        machine.wait_until_succeeds(
            f"curl -sf {carol} '{url}/alerts-host/json?poll=1' | grep -q 'boom.service failed'", timeout=60
        )
        m = [json.loads(l) for l in machine.succeed(f"curl -sf {alice} '{url}/alerts/json?poll=1'").splitlines()]
        boom = next(x for x in m if "boom.service failed" in x.get("title", ""))
        assert boom["priority"] == 4 and "boom.service failed (exit-code)" in boom["message"], boom

    with subtest("an app's failing unit goes to its own topic instead of the host's"):
        machine.fail("systemctl start boomapp.service")
        machine.wait_until_succeeds(
            f"curl -sf {carol} '{url}/alerts-boomapp/json?poll=1' | grep -q 'boomapp.service failed'", timeout=180
        )
        assert any("boomapp.service failed" in t for t in titles("alerts")), titles("alerts")
        assert not any("boomapp" in t for t in titles("alerts-host")), titles("alerts-host")
        assert not any("boom.service" in t for t in titles("alerts-boomapp")), titles("alerts-boomapp")

    with subtest("served under its name, through nginx"):
        out = machine.succeed(
            "curl -sk --resolve ntfy.example.com:443:127.0.0.1 https://ntfy.example.com/v1/health"
        )
        assert json.loads(out)["healthy"], out

    with subtest("guessing passwords for a token is slowed down"):
        guess = (
            "curl -sk -o /dev/null -w '%{http_code}' -X POST -u bob:wrong"
            " -H 'CF-Connecting-IP: 203.0.113.60'"
            " --resolve ntfy.example.com:443:127.0.0.1 https://ntfy.example.com/v1/account/token"
        )
        codes = [machine.succeed(guess) for _ in range(22)]
        assert codes[:21] == ["401"] * 21 and codes[21] == "429", codes
        machine.succeed("journalctl -u nginx | grep -q 'limiting requests.*client: 203.0.113.60'")

    with subtest("loopback isn't rate limited, and nobody else can claim it"):
        # ntfy lets an address 60 requests at once, then one every 5s.
        poll = f"{alice} -o /dev/null -w '%{{http_code}}\\n' '{url}/alerts/json?poll=1'"
        out = machine.succeed(f"for i in $(seq 80); do curl -s {poll}; done")
        assert out.split() == ["200"] * 80, out
        # Through nginx, from a LAN address (firn web doesn't limit the
        # LAN, so any 429 is ntfy's), saying it's loopback.
        poll = (
            f"{alice} -o /dev/null -w '%{{http_code}}\\n'"
            " -H 'CF-Connecting-IP: 10.0.0.7' -H 'X-Forwarded-For: 127.0.0.1'"
            " --resolve ntfy.example.com:443:127.0.0.1 'https://ntfy.example.com/alerts/json?poll=1'"
        )
        out = machine.succeed(f"for i in $(seq 80); do curl -sk {poll}; done").split()
        assert out[:55] == ["200"] * 55 and out[-1] == "429", out
        # ntfy's own refusal (42901, too many requests), not nginx's.
        body = machine.succeed("curl -sk " + poll.replace("-o /dev/null", ""))
        assert '"code":42901' in body, body

    with subtest("passwords reach ntfy only as hashes, in a root-only file"):
        assert machine.succeed(f"stat -c '%a %U' {env_file}").strip() == "600 root"
        assert machine.succeed("stat -c '%a %U' /run/stratus-ntfy").strip() == "700 root"
        env = machine.succeed(f"cat {env_file}")
        assert "alice-password-1" not in env and "carol-password-1" not in env, env
        assert "${tokens.bob}" in env
        machine.fail(f"sudo -u nobody cat {env_file}")

    with subtest("a restart keeps the same hashes"):
        before = machine.succeed("cat /var/lib/stratus-ntfy/hashes.json")
        machine.succeed("systemctl restart ntfy-sh.service")
        machine.wait_for_unit("ntfy-sh.service")
        machine.wait_for_open_port(2586)
        assert machine.succeed("cat /var/lib/stratus-ntfy/hashes.json") == before
        assert can_read(alice)

    with subtest("an unreadable secret stops ntfy, and says which"):
        machine.succeed("mv /run/test-secrets/alice /run/test-secrets/alice.away")
        machine.fail("systemctl restart ntfy-sh.service")
        out = machine.succeed("journalctl -u ntfy-sh -n 5 -o cat")
        assert "user alice: can't read /run/test-secrets/alice" in out, out
        machine.succeed("mv /run/test-secrets/alice.away /run/test-secrets/alice")
        machine.succeed("systemctl start ntfy-sh.service")
        machine.wait_for_open_port(2586)

    with subtest("in stratus's folder, bob gone, stratus_monitor awake"):
        machine.succeed("/run/current-system/specialisation/relocated/bin/switch-to-configuration test")
        machine.wait_for_unit("ntfy-sh.service")
        machine.wait_for_open_port(2586)
        assert machine.succeed("stat -c '%U' /srv/stratus/ntfy/user.db").strip() == "ntfy-sh"
        listed = machine.succeed("ntfy user list 2>&1")
        assert "user bob" not in listed and "user stratus_monitor" in listed, listed
        assert not can_read(bob)
        assert can_read("-u stratus_monitor:monitor-password-1")
        assert can_read(alice) and not can_write(alice)
  '';
}
