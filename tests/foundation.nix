# services.stratus: firn turned on with stratus's defaults, each still
# yours to override; the secrets nobody types made once and never replaced;
# what stratus ships, and the names only it may use. There is no network
# for ACME here; nginx serves the placeholder self-signed certificates
# NixOS creates before the first order.
{ pkgs, self }:
let
  inherit (pkgs) lib;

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
  };

  # A host's configuration, with this module on top of base.
  evalWith =
    extra:
    (import "${pkgs.path}/nixos/lib/eval-config.nix" {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        self.nixosModules.foundation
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
  ak = plain.services.firn.authentik;
  mine = evalWith {
    services.firn.authentik.secrets.AUTHENTIK_SECRET_KEY = "/run/mine";
    services.firn.authentik.mfa.enforce = false;
    services.firn.authentik.dashboard.domain = "sso.example.com";
  };
  envFile = evalWith { services.firn.authentik.environmentFile = "/run/mine.env"; };
  public = evalWith { services.stratus.publicApps = [ "wiki" ]; };
in
# What stratus turns on, and on what names.
assert failing plain == [ ];
assert plain.services.firn.dns.enable && plain.services.firn.dns.domain == "example.com";
assert ak.enable && ak.mfa.enforce && ak.dashboard.tls;
assert ak.dashboard.domain == "auth.example.com" && ak.dashboard.publicDomain == null;
assert ak.url == "https://auth.example.com";
# Anything set under services.firn wins.
assert !mine.services.firn.authentik.mfa.enforce;
assert mine.services.firn.authentik.dashboard.domain == "sso.example.com";
# A public app makes the login public, and needs a tunnel.
assert public.services.firn.authentik.dashboard.publicDomain == "auth.example.com";
assert refuses "wiki is public, which needs a tunnel" { services.stratus.publicApps = [ "wiki" ]; };
assert
  !refuses "needs a tunnel" {
    services.stratus.publicApps = [ "wiki" ];
    services.cloudflared.enable = true;
  };
# Certificates need a DNS host's token, any lego provider.
assert refuses "certificates need your DNS host's API token" {
  services.firn.tunnelConfig.cloudflare.dnsTokenFile = lib.mkForce null;
};
assert
  failing (evalWith {
    services.firn.tunnelConfig.cloudflare.dnsTokenFile = lib.mkForce null;
    services.firn.web.acme = {
      dnsProvider = "desec";
      dnsCredentials.DESEC_TOKEN = "/run/test-secrets/dns-token";
    };
  }) == [ ];
# Generated secrets: a choice that must be made, and your path wins.
assert refuses "secrets.generate must be chosen" { services.stratus.secrets.generate = lib.mkForce null; };
assert refuses "needs AUTHENTIK_SECRET_KEY" { services.stratus.secrets.generate = lib.mkForce false; };
assert ak.secrets.AUTHENTIK_SECRET_KEY == "/var/lib/stratus/secrets/authentik-secret-key";
assert
  plain.systemd.services.stratus-secrets.requiredBy == [ "firn-authentik-secrets.service" ];
assert
  mine.services.firn.authentik.secrets.AUTHENTIK_SECRET_KEY == "/run/mine"
  && !(mine.systemd.services ? stratus-secrets);
assert envFile.services.firn.authentik.secrets == { } && failing envFile == [ ];
# One folder for everything, when asked for; else the usual /var/lib places.
assert plain.services.firn.stateDir == null && ak.stateDir == "/var/lib/authentik";
assert
  let
    c = evalWith { services.stratus.stateDir = "/srv/stratus"; };
  in
  c.services.firn.stateDir == "/srv/stratus"
  && c.services.firn.authentik.stateDir == "/srv/stratus/authentik"
  && c.services.stratus.secrets.dir == "/srv/stratus/secrets"
  && c.services.firn.authentik.secrets.AUTHENTIK_SECRET_KEY == "/srv/stratus/secrets/authentik-secret-key";
assert
  (evalWith {
    services.stratus.stateDir = "/srv/stratus";
    services.firn.stateDir = "/srv/firn";
  }).services.firn.authentik.stateDir == "/srv/firn/authentik";
# What stratus ships, and the names only it may use.
assert plain.services.firn.authentik.reservedPrefixes == [ "firn" "stratus" ];
assert ak.users.stratus_monitor.uidNumber == 29500 && ak.users.stratus_monitor.builtIn;
assert refuses "stratus_monitor: uidNumber changed" {
  services.firn.authentik.users.stratus_monitor.uidNumber = lib.mkForce 29501;
};
assert refuses "starts with `firn`, `stratus`, which only accounts firn and stratus ship may use" {
  services.firn.authentik.users.Stratus-ops.uidNumber = 20001;
};
pkgs.testers.runNixOSTest {
  name = "stratus-foundation";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [
        self.nixosModules.foundation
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
        before = [ "firn-authentik-secrets.service" ];
        requiredBy = [ "firn-authentik-secrets.service" ];
        serviceConfig.Type = "oneshot";
        script = ''
          install -d -m 0700 /run/test-secrets
          umask 077
          echo 'akadmin-password-1' > /run/test-secrets/ak-admin
          echo 'test-api-token-0123456789' > /run/test-secrets/ak-token
          echo 'unused' > /run/test-secrets/dns-token
        '';
      };

      services.firn.authentik = {
        bootstrap = {
          email = "admin@example.com";
          passwordFile = "/run/test-secrets/ak-admin";
          tokenFile = "/run/test-secrets/ak-token";
        };
        outposts.proxy.enable = true;
      };
    };

  testScript = ''
    import json

    api = "http://127.0.0.1:9000/api/v3"
    auth = "-H 'Authorization: Bearer test-api-token-0123456789'"
    dir = "/var/lib/stratus/secrets"

    def get(path):
        return json.loads(machine.succeed(f"curl -sf {auth} '{api}{path}'"))

    def user(name):
        found = get(f"/core/users/?username={name}")["results"]
        return found[0] if found else None

    def users_run(ok=True):
        status, _ = machine.execute("systemctl start firn-users.service")
        assert (status == 0) == ok, machine.succeed("journalctl -u firn-users -n 30 --no-pager")
        return machine.succeed("journalctl _SYSTEMD_INVOCATION_ID=$(systemctl show -P InvocationID firn-users) -o cat | grep -v '^{' || true")

    machine.wait_for_unit("authentik.service")
    machine.wait_for_open_port(9000, timeout=600)
    machine.wait_for_unit("firn-authentik-outpost-setup.service")
    machine.wait_until_succeeds(f"curl -sf {auth} '{api}/core/users/?username=stratus_monitor' | jq -e '.results | length == 1'", timeout=600)

    with subtest("the secrets nobody types are made, for root only"):
        assert machine.succeed(f"stat -c '%a %U' {dir}").strip() == "700 root"
        listed = machine.succeed(f"ls {dir}").split()
        assert listed == ["authentik-proxy-token", "authentik-secret-key"], listed
        for name in listed:
            assert machine.succeed(f"stat -c '%a %U' {dir}/{name}").strip() == "600 root"
            value = machine.succeed(f"cat {dir}/{name}")
            assert len(value) == 64 and "\n" not in value, repr(value)
        key = machine.succeed(f"cat {dir}/authentik-secret-key")
        env = machine.succeed("cat /run/firn-authentik-secrets/env")
        assert f"AUTHENTIK_SECRET_KEY={key}\n" in env, "Authentik doesn't run on the generated key"

    with subtest("the outpost's token is the generated one"):
        token = machine.succeed(f"cat {dir}/authentik-proxy-token")
        machine.succeed(
            "ak shell -c \"from authentik.outposts.models import Outpost;"
            " o = Outpost.objects.get(name='authentik Embedded Proxy');"
            f" assert o.token.key == '{token}'\" >/dev/null 2>&1"
        )

    with subtest("what stratus ships: stratus_monitor, dormant"):
        m = user("stratus_monitor")
        assert m["attributes"]["upn"] == "470442a4-ca1d-4222-8acf-ab3e79dd2748", m
        assert m["attributes"]["uidNumber"] == "29500" and not m["is_superuser"], m
        # No password until one is set for it.
        machine.succeed(
            "ak shell -c \"from authentik.core.models import User;"
            " assert not User.objects.get(username='stratus_monitor').has_usable_password()\" >/dev/null 2>&1"
        )

    with subtest("names starting with stratus are stratus's alone"):
        machine.succeed(
            f"curl -sf -X POST {auth} -H 'Content-Type: application/json'"
            " -d '{\"username\": \"Stratus-ops\", \"name\": \"x\"}'"
            f" '{api}/core/users/'"
        )
        out = users_run(ok=False)
        assert "user Stratus-ops: names starting with firn, stratus are for accounts firn and stratus ship" in out, out
        machine.succeed(f"curl -sf -X DELETE {auth} '{api}/core/users/{user('Stratus-ops')['pk']}/'")
        users_run()
    with subtest("made once, never replaced; without one, what needs it doesn't start"):
        before = machine.succeed(f"sha256sum {dir}/*")
        pid = machine.succeed("systemctl show -P MainPID authentik.service")
        # What a rebuild does when the list changes: a reload, which leaves
        # Authentik running.
        machine.succeed("systemctl reload stratus-secrets.service")
        assert machine.succeed(f"sha256sum {dir}/*") == before
        assert machine.succeed("systemctl show -P MainPID authentik.service") == pid
        machine.succeed(f"cp {dir}/authentik-secret-key /tmp/key && : > {dir}/authentik-secret-key")
        machine.fail("systemctl reload stratus-secrets.service")
        out = machine.succeed("journalctl -u stratus-secrets -n 5 -o cat")
        assert f"{dir}/authentik-secret-key is empty. stratus never replaces a secret" in out, out
        assert machine.succeed(f"cat {dir}/authentik-secret-key") == ""
        # As at the next boot.
        machine.succeed("systemctl stop stratus-secrets.service")
        machine.fail("systemctl start authentik.service")
        assert machine.succeed(f"cat {dir}/authentik-secret-key") == ""
        machine.succeed(f"cp /tmp/key {dir}/authentik-secret-key")
        machine.succeed("systemctl start multi-user.target")
        machine.wait_for_open_port(9000, timeout=300)
        assert machine.succeed(f"sha256sum {dir}/*") == before
        assert f"AUTHENTIK_SECRET_KEY={key}\n" in machine.succeed("cat /run/firn-authentik-secrets/env")
  '';
}
