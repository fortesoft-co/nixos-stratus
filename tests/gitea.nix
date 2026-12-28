# services.stratus.gitea on the foundation. Served by nginx under its name
# (pushes bigger than nginx's default body limit, nothing shown to
# strangers), git over the host's sshd with the Gitea user held to its keys,
# and the whole sign-in: Gitea's login source and Authentik's client come
# from config, with a client secret made on the host; a full sign-in (Gitea
# → Authentik login → back with a code Gitea redeems with the client
# secret) creates a Gitea account under the person's declared ID, and
# someone outside the group gets none. Blocking and held names run through
# services.firn.appAccess with this module's adapter.
#
# The machine keeps everything in one folder (services.stratus.stateDir), as
# the foundation's test doesn't: Authentik relocated, Gitea and the secrets
# under it.
#
# Sign-in runs over plain HTTP on loopback: there is no ACME here, and Gitea
# wouldn't trust the placeholder certificates.
{
  pkgs,
  self,
}:
let
  inherit (pkgs) lib;

  ids = {
    alice = "aaaaaaaa-0000-4000-8000-00000000000a";
    bob = "bbbbbbbb-0000-4000-8000-00000000000b";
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
    services.stratus.gitea.enable = true;
  };

  evalWith =
    extra:
    (import "${pkgs.path}/nixos/lib/eval-config.nix" {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        self.nixosModules.gitea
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

  plain = evalWith { };
  g = plain.services.stratus.gitea;
  ak = plain.services.firn.authentik;
  mine = evalWith { services.stratus.gitea.sso.clientSecretFile = "/run/mine"; };
  public = evalWith { services.stratus.gitea.public = true; };
  noGenerate = evalWith { services.stratus.secrets.generate = lib.mkForce false; };

  signIn = pkgs.writeText "sign-in.py" ''
    import http.cookiejar, json, sys, urllib.parse, urllib.request

    gitea, user, password = sys.argv[1:4]
    jar = http.cookiejar.CookieJar()

    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, *a, **k):
            return None

    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), NoRedirect)

    def request(url, data=None):
        csrf = next((c.value for c in jar if c.name == "authentik_csrf"), None)
        headers = {"Content-Type": "application/json"} if data is not None else {}
        if csrf:
            headers["X-authentik-CSRF"] = csrf
        body = json.dumps(data).encode() if data is not None else None
        try:
            r = opener.open(urllib.request.Request(url, data=body, headers=headers))
        except urllib.error.HTTPError as e:
            r = e
        return r.status, r.headers, r.read()

    def run_flow(origin, slug, query):
        api = f"{origin}/api/v3/flows/executor/{slug}/?query={urllib.parse.quote(query)}"

        def step(data=None):
            status, headers, body = request(api, data)
            # A submitted stage answers with a redirect to the next challenge.
            while status in (301, 302, 303, 307, 308):
                status, headers, body = request(urllib.parse.urljoin(api, headers["Location"]))
            if status != 200:
                raise SystemExit(f"flow {slug}: HTTP {status}: {body[:300]!r}")
            return status, headers, body

        status, _, body = step()
        for _ in range(10):
            ch = json.loads(body)
            comp = ch.get("component")
            print("flow", slug, comp, file=sys.stderr)
            if comp == "xak-flow-redirect":
                return urllib.parse.urljoin(origin, ch["to"])
            if comp == "ak-stage-identification":
                status, _, body = step({"component": comp, "uid_field": user})
            elif comp == "ak-stage-password":
                status, _, body = step({"component": comp, "password": password})
            elif comp == "ak-stage-consent":
                status, _, body = step({"component": comp, "token": ch.get("token", "")})
            else:
                raise SystemExit(f"unexpected flow stage: {ch}")
        raise SystemExit("flow did not finish")

    url = f"{gitea}/user/oauth2/Authentik"
    for _ in range(30):
        print("GET", url.split("?")[0], file=sys.stderr)
        parts = urllib.parse.urlsplit(url)
        if parts.path.startswith("/if/flow/"):
            slug = parts.path.split("/")[3]
            qs = urllib.parse.parse_qs(parts.query).get("query", [parts.query])[0]
            url = run_flow(f"{parts.scheme}://{parts.netloc}", slug, qs)
            continue
        status, headers, _ = request(url)
        if status in (301, 302, 303, 307, 308):
            url = urllib.parse.urljoin(url, headers["Location"])
            continue
        break
    final = urllib.parse.urlsplit(url)
    print("landed", status, url, file=sys.stderr)
    if not url.startswith(gitea) or "/user/login" in final.path:
        raise SystemExit(f"did not end signed in to Gitea: {status} {url}")
    status, _, body = request(f"{gitea}/user/settings")
    if status != 200:
        raise SystemExit(f"/user/settings returned {status}: not signed in")
    # A blocked account gets Gitea's prohibit-login page, with a 200.
    if b'class="page-content user activate"' in body:
        raise SystemExit("signed in, but Gitea prohibits this account's login")
    print("signed in")
  '';
in
# Named under the foundation's domain, with the groups stratus ships.
assert failing plain == [ ];
assert g.domain == "git.example.com" && g.ssh.domain == "git.example.com";
assert plain.services.gitea.settings.server.ROOT_URL == "https://git.example.com/";
assert ak.groups.stratus_git_users.gidNumber == 29501;
assert ak.groups.stratus_git_admins.gidNumber == 29502;
assert ak.oidcClients.gitea.groups == [ "stratus_git_users" ];
assert ak.joining.offeredGroups == [ "stratus_git_users" ];
assert plain.services.firn.appAccess.gitea.groups == [ "stratus_git_users" ];
# Its folder: gitea/ in the foundation's stateDir, else nixpkgs' own; yours wins.
assert plain.services.gitea.stateDir == "/var/lib/gitea";
assert
  let
    c = evalWith { services.stratus.stateDir = "/srv/stratus"; };
  in
  c.services.gitea.stateDir == "/srv/stratus/gitea"
  && c.systemd.services.gitea.unitConfig.RequiresMountsFor == [ "/srv/stratus/gitea" ];
assert
  (evalWith {
    services.stratus.stateDir = "/srv/stratus";
    services.gitea.stateDir = "/srv/gitea";
  }).services.gitea.stateDir == "/srv/gitea";
# Its client secret is made on the host, unless it's yours.
assert g.sso.clientSecretFile == "/var/lib/stratus/secrets/gitea-oidc";
assert ak.oidcClients.gitea.clientSecretFile == g.sso.clientSecretFile;
assert
  lib.attrNames plain.services.stratus.secrets.generated == [
    "authentik-secret-key"
    "gitea-oidc"
  ];
assert
  lib.sort lib.lessThan plain.systemd.services.stratus-secrets.requiredBy == [
    "firn-authentik-provider-secret-setup.service"
    "firn-authentik-secrets.service"
    "gitea.service"
  ];
assert
  !(mine.services.stratus.secrets.generated ? gitea-oidc)
  && mine.services.firn.authentik.oidcClients.gitea.clientSecretFile == "/run/mine";
assert lib.any (lib.hasInfix "gitea.sso.clientSecretFile: set it") (failing noGenerate);
# Public: through the tunnel, with Authentik's login public too.
assert lib.any (lib.hasInfix "gitea is public, which needs a tunnel") (failing public);
assert public.services.firn.web.vhosts."git.example.com".public;
assert public.services.firn.authentik.dashboard.publicDomain == "auth.example.com";
# Its groups are stratus's: fixed, and the names nobody else may use.
assert lib.any (lib.hasInfix "stratus_git_users: gidNumber changed") (
  failing (evalWith {
    services.firn.authentik.groups.stratus_git_users.gidNumber = lib.mkForce 20500;
  })
);
assert
  failing (evalWith {
    services.stratus.gitea.sso.requiredGroup = "developers";
    services.firn.authentik.groups.developers.gidNumber = 20500;
  }) == [ ];
pkgs.testers.runNixOSTest {
  name = "stratus-gitea";

  nodes.machine =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    {
      imports = [
        self.nixosModules.gitea
        base
      ];

      virtualisation.memorySize = 6144;
      virtualisation.cores = 4;
      virtualisation.diskSize = 4096;

      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
        pkgs.git
        config.services.gitea.package
      ];

      systemd.services.test-secrets = {
        wantedBy = [ "multi-user.target" ];
        before = [
          "firn-authentik-secrets.service"
          "firn-users.service"
        ];
        requiredBy = [ "firn-authentik-secrets.service" ];
        serviceConfig.Type = "oneshot";
        serviceConfig.RemainAfterExit = true;
        script = ''
          install -d -m 0700 /run/test-secrets
          umask 077
          echo 'akadmin-password-1' > /run/test-secrets/ak-admin
          echo 'test-api-token-0123456789' > /run/test-secrets/ak-token
          echo 'unused' > /run/test-secrets/dns-token
          echo 'alice-password-123' > /run/test-secrets/alice
          echo 'bob-password-123' > /run/test-secrets/bob
        '';
      };
      # The test changes groups in Authentik's UI and keeps them so: the
      # declared groups aren't put back.
      systemd.timers.firn-users-recheck.enable = false;

      services.firn.authentik = {
        # Over plain HTTP on loopback, for the test's own browser.
        url = "http://127.0.0.1:9000";
        # The test's browser has no second factor.
        mfa.enforce = false;
        bootstrap = {
          email = "admin@example.com";
          passwordFile = "/run/test-secrets/ak-admin";
          tokenFile = "/run/test-secrets/ak-token";
        };
        users = {
          alice = {
            id = ids.alice;
            email = "alice@example.com";
            uidNumber = 20001;
            groups = [
              "firn_members"
              "stratus_git_users"
            ];
            initialPasswordFile = "/run/test-secrets/alice";
          };
          bob = {
            id = ids.bob;
            email = "bob@example.com";
            uidNumber = 20002;
            groups = [ "firn_members" ];
            initialPasswordFile = "/run/test-secrets/bob";
          };
        };
      };

      services.cloudflared = {
        enable = true;
        tunnels.machine = {
          credentialsFile = "/dev/null";
          default = "http_status:404";
        };
      };
      # It can't connect here; only its ingress is checked (below).
      systemd.services.cloudflared-tunnel-machine.serviceConfig.ExecStart =
        lib.mkForce "${pkgs.coreutils}/bin/sleep infinity";
      services.openssh.enable = true;
      # Lands after the module's Match block; must stay global.
      services.openssh.extraConfig = lib.mkOrder 2000 "AllowTcpForwarding yes";

      services.stratus.stateDir = "/srv/stratus";
      # Test VMs replace fileSystems with their own disks; hand them firn's
      # bind mounts back (the helper firn builds them with).
      virtualisation.fileSystems =
        let
          state = import "${self.inputs.nixos-firn}/lib/state.nix" { inherit lib pkgs; };
          mount = name: (state.relocate {
            inherit name;
            source = "/srv/stratus/${lib.removePrefix "firn-" name}";
            target = "/var/lib/${name}";
          }).fileSystems;
        in
        mount "authentik" // mount "firn-app-access";

      services.stratus.gitea = {
        public = true;
        # The first boot builds Authentik's DB; give discovery the max.
        sso.discoveryWait = 150;
      };
      services.gitea.settings = {
        server.ROOT_URL = "http://127.0.0.1:3000/";
        session.COOKIE_SECURE = lib.mkForce false;
      };
      services.firn.appAccess.gitea.dryRun = false;
      systemd.services.gitea.serviceConfig.TimeoutStartSec = lib.mkForce "10min";
    };

  testScript =
    { nodes, ... }:
    let
      ingress = nodes.machine.services.cloudflared.tunnels.machine.ingress."git.example.com";
    in
    assert ingress.service == "https://127.0.0.1:443";
    ''
      import json
      import shlex

      api = "http://127.0.0.1:9000/api/v3"
      auth = "-H 'Authorization: Bearer test-api-token-0123456789'"
      state = "/srv/stratus"
      gitea_cli = f"sudo -u gitea gitea --work-path {state}/gitea --config {state}/gitea/custom/conf/app.ini"
      # Gitea writes the same file: wait for its locks.
      sql = "sudo -u gitea ${pkgs.sqlite}/bin/sqlite3 -cmd '.timeout 5000' /srv/stratus/gitea/data/gitea.db"
      secret_file = f"{state}/secrets/gitea-oidc"

      def get(path):
          return json.loads(machine.succeed(f"curl -sf {auth} '{api}{path}'"))

      def post(path, body):
          out = machine.succeed(
              f"curl -sf {auth} -X POST -H 'Content-Type: application/json'"
              f" -d {shlex.quote(json.dumps(body))} '{api}{path}'"
          )
          return json.loads(out) if out.strip() else None

      def user(name):
          return get(f"/core/users/?username={name}")["results"][0]

      def group(name):
          return get(f"/core/groups/?include_users=false&name={name}")["results"][0]

      machine.wait_for_unit("authentik.service")
      machine.wait_for_open_port(9000, timeout=600)
      machine.wait_for_unit("firn-authentik-provider-secret-setup.service", timeout=600)

      with subtest("everything is kept in stratus's one folder"):
          machine.wait_for_unit("gitea.service", timeout=600)
          listed = machine.succeed(f"ls {state}").split()
          assert listed == ["app-access", "authentik", "gitea", "secrets"], listed
          assert machine.succeed(f"stat -c '%a %U' {state}/secrets").strip() == "700 root"
          assert machine.succeed(f"stat -c '%U' {state}/gitea/data/gitea.db").strip() == "gitea"
          # Authentik's files reach it at its usual path, bind-mounted.
          machine.succeed(f"findmnt -n -o SOURCE /var/lib/authentik | grep -q '{state}/authentik'")

      with subtest("Authentik has the client, with the secret made on the host"):
          secret = machine.succeed(f"cat {secret_file}")
          assert len(secret) == 64, repr(secret)
          p = get("/providers/oauth2/?name=gitea")["results"][0]
          assert p["client_id"] == "gitea", p
          assert p["client_secret"] == secret, "client secret not the generated one"
          assert [u["url"] for u in p["redirect_uris"]] == ["http://127.0.0.1:3000/user/oauth2/Authentik/callback"], p
          machine.succeed(f"curl -sf {auth} '{api}/core/applications/gitea/'")

      with subtest("the groups stratus ships, with their numbers"):
          machine.wait_until_succeeds(
              f"curl -sf {auth} '{api}/core/groups/?name=stratus_git_admins' | jq -e '.results | length == 1'",
              timeout=300,
          )
          assert group("stratus_git_users")["attributes"]["gidNumber"] == "29501"
          assert group("stratus_git_admins")["attributes"]["gidNumber"] == "29502"

      # Gitea may have started before Authentik answered; a restart is what a
      # host would see on its next boot, with Authentik already up.
      machine.wait_until_succeeds("curl -sf http://127.0.0.1:9000/application/o/gitea/.well-known/openid-configuration", timeout=300)
      machine.systemctl("restart gitea.service")
      machine.wait_for_unit("gitea.service")
      machine.wait_for_open_port(3000)

      with subtest("Gitea's login source comes from config"):
          out = machine.succeed(f"{gitea_cli} admin auth list")
          assert "Authentik" in out and "OAuth2" in out, out
          print(machine.succeed("journalctl -u gitea -b --no-pager | grep -F 'login source Authentik'"))

      with subtest("password sign-in is off, the provider button is on"):
          page = machine.succeed("curl -sf http://127.0.0.1:3000/user/login")
          assert 'name="password"' not in page, "password form still shown"
          assert "/user/oauth2/Authentik" in page, "no Authentik sign-in link"

      sign_in = "${pkgs.python3}/bin/python3 -I ${signIn} http://127.0.0.1:3000"

      def gitea_users():
          return [l.split()[1] for l in machine.succeed(f"{gitea_cli} admin user list").splitlines()[1:] if l.strip()]

      with subtest("signing in through Authentik makes the account, under the declared ID"):
          machine.wait_until_succeeds(
              f"curl -sf {auth} '{api}/core/users/?username=alice' | jq -e '.results | length == 1'",
              timeout=300,
          )
          machine.succeed(f"{sign_in} alice alice-password-123 >&2")
          assert "alice" in gitea_users(), gitea_users()
          login = machine.succeed(f"{sql} \"SELECT login_name FROM user WHERE lower_name = 'alice'\"").strip()
          assert login == "${ids.alice}", login

      with subtest("someone outside the group gets no Gitea account"):
          machine.fail(f"{sign_in} bob bob-password-123 >&2")
          assert "bob" not in gitea_users(), gitea_users()

      with subtest("Gitea's own sign-up form stays off"):
          page = machine.succeed("curl -s http://127.0.0.1:3000/user/sign_up")
          assert 'name="password"' not in page, "local sign-up form shown"

      with subtest("every name Gitea holds is published, users and orgs"):
          machine.succeed(f"{gitea_cli} admin user create --username acme --email acme@example.com --random-password")
          machine.succeed("systemctl start firn-app-access-gitea.service")
          names = machine.succeed("cat /run/firn-held-names/gitea").split()
          assert "alice" in names and "acme" in names, names

      def api_status(token):
          return machine.succeed(
              f"curl -s -o /dev/null -w '%{{http_code}}' -H 'Authorization: token {token}' http://127.0.0.1:3000/api/v1/user"
          )

      def prohibited(name):
          return machine.succeed(f"{sql} \"SELECT prohibit_login FROM user WHERE lower_name = '{name}'\"").strip() == "1"

      web = "curl -sk --resolve git.example.com:443:127.0.0.1"
      token = machine.succeed(f"{gitea_cli} admin user generate-access-token --username alice --scopes all --raw").strip().splitlines()[-1]

      with subtest("nginx serves it under its name; nothing shows without signing in"):
          out = machine.succeed(f"{web} -o /dev/null -w '%{{http_code}} %{{redirect_url}}' https://git.example.com/explore/repos")
          assert out.startswith("303 ") and "/user/login" in out, out
          out = machine.succeed("curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --resolve git.example.com:80:127.0.0.1 http://git.example.com/")
          assert out == "301 https://git.example.com/", out
          # Gitea itself is on loopback only.
          machine.fail("ss -Hltn 'sport = :3000' | grep -vF 127.0.0.1:3000")

      with subtest("a push over HTTPS bigger than nginx's default limit, with a token"):
          machine.succeed(
              f"{web} -f -H 'Authorization: token {token}' -H 'Content-Type: application/json'"
              " -d '{\"name\": \"big\"}' https://git.example.com/api/v1/user/repos"
          )
          machine.succeed("echo '127.0.0.1 git.example.com' > /tmp/hosts && cat /etc/hosts >> /tmp/hosts && mount --bind /tmp/hosts /etc/hosts")
          machine.succeed(
              "git init -q -b main /tmp/big && cd /tmp/big && head -c 20M /dev/urandom > blob && git add blob"
              " && git -c user.name=a -c user.email=a@example.com commit -qm big"
              f" && git -c http.sslVerify=false push -q https://alice:{token}@git.example.com/alice/big.git main >&2"
          )

      with subtest("password basic auth is off"):
          # With the right password: a local account's, and a person's.
          machine.succeed(f"{gitea_cli} admin user create --username local --email local@example.com --password local-password-123 --must-change-password=false")
          for login in ["local:local-password-123", "alice:alice-password-123"]:
              code = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -u {login} http://127.0.0.1:3000/api/v1/user")
              assert code in ["401", "403"], f"{login}: {code}"
              # The same answer from git over HTTP.
              machine.fail(f"git ls-remote http://{login}@127.0.0.1:3000/alice/big.git >&2")

      with subtest("git over sshd; the Gitea user gets no terminal, forwarding or password"):
          machine.succeed("ssh-keygen -q -t ed25519 -N \"\" -f /root/.ssh/id_ed25519")
          key = json.dumps({"title": "k", "key": machine.succeed("cat /root/.ssh/id_ed25519.pub").strip()})
          machine.succeed(
              f"curl -sf -H 'Authorization: token {token}' -H 'Content-Type: application/json'"
              f" -d {shlex.quote(key)} http://127.0.0.1:3000/api/v1/user/keys"
          )
          machine.succeed(
              "GIT_SSH_COMMAND='ssh -o StrictHostKeyChecking=no' git clone -q ssh://gitea@127.0.0.1/alice/big.git /tmp/clone >&2"
              " && cmp /tmp/big/blob /tmp/clone/blob"
          )
          conf = machine.succeed("sshd -T -f /etc/ssh/sshd_config -C user=gitea,host=x,addr=127.0.0.1").lower()
          for line in ["passwordauthentication no", "allowtcpforwarding no", "permittty no"]:
              assert line in conf, conf
          conf = machine.succeed("sshd -T -f /etc/ssh/sshd_config -C user=root,host=x,addr=127.0.0.1").lower()
          assert "permittty yes" in conf and "allowtcpforwarding yes" in conf, conf

      with subtest("leaving the group blocks sign-in, tokens included; coming back lifts it"):
          assert api_status(token) == "200"
          users_group = group("stratus_git_users")["pk"]
          post(f"/core/groups/{users_group}/remove_user/", {"pk": user("alice")["pk"]})
          machine.succeed("systemctl start firn-member-lists.service")
          machine.wait_until_succeeds(
              "journalctl -u firn-app-access-gitea -o cat | grep -qF 'alice: no longer allowed; sign-in blocked'", timeout=120
          )
          assert prohibited("alice")
          assert api_status(token) != "200", "the token still works"
          machine.fail(f"{sign_in} alice alice-password-123 >&2")
          # Accounts that don't sign in through the provider are never touched.
          assert not prohibited("acme")

          post(f"/core/groups/{users_group}/add_user/", {"pk": user("alice")["pk"]})
          machine.succeed("systemctl start firn-member-lists.service")
          machine.wait_until_succeeds(
              "journalctl -u firn-app-access-gitea -o cat | grep -qF 'alice: allowed again; sign-in allowed'", timeout=120
          )
          assert not prohibited("alice")
          assert api_status(token) == "200"
          machine.succeed(f"{sign_in} alice alice-password-123 >&2")

      with subtest("a block set by hand is not lifted"):
          machine.succeed(f"{sql} \"UPDATE user SET prohibit_login = 1 WHERE lower_name = 'alice'\"")
          machine.succeed("systemctl start firn-app-access-gitea.service")
          assert prohibited("alice"), "app access lifted an admin's block"

      with subtest("no secret appears on a command line"):
          machine.fail(f"ps -eo args | grep -F -e {shlex.quote(secret)} | grep -v grep")
    '';
}
