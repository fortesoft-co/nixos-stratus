# services.stratus.gitea on nixos-firn. Served by nginx under its name
# (pushes bigger than nginx's default body limit, nothing shown to strangers), git over the host's sshd with
# the Gitea user held to its keys, and the whole sign-in: Gitea's login
# source and Authentik's client come from config, a full sign-in (Gitea →
# Authentik login → back with a code Gitea redeems with the client secret)
# creates a signed-in Gitea user, and someone outside requiredGroup gets no
# account. Then the provider switches the ID it sends (firn's directory ID,
# via a specialisation) and the same person still lands on the same account,
# linked through the subject map. Blocking and held names run through
# services.firn.accounts with this module's adapter.
#
# Sign-in runs over plain HTTP on loopback: there is no ACME here, and Gitea
# wouldn't trust the placeholder certificates.
{
  pkgs,
  self,
}:
let
  # A minimal browser: follows redirects with one cookie jar, and drives
  # Authentik's flow executor API whenever it lands on a flow page.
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
pkgs.testers.runNixOSTest {
  name = "stratus-gitea";

  nodes.machine =
    { config, lib, pkgs, ... }:
    {
      imports = [ self.nixosModules.default ];

      # Before: Authentik sends its hashed ID. The specialisation is the
      # switch to the directory's ID.
      services.firn.authentik.directorySource.idAttribute = lib.mkDefault null;
      specialisation.directory-ids.configuration = {
        services.firn.authentik.directorySource.idAttribute = "entryUUID";
      };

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
          "lldap.service"
          "firn-directory-provision.service"
          "authentik-directory-source-setup.service"
          "authentik-secrets.service"
          "authentik-provider-secret-setup.service"
          "gitea.service"
        ];
        serviceConfig.Type = "oneshot";
        script = ''
          install -d -m 0700 /run/test-secrets
          umask 077
          echo 'test-secret-key-0123456789abcdef0123456789abcdef' > /run/test-secrets/ak-secret
          echo 'akadmin-password-1' > /run/test-secrets/ak-admin
          echo 'test-api-token-0123456789' > /run/test-secrets/ak-token
          echo 'gitea-client-secret-0123456789' > /run/test-secrets/gitea-client
          echo 'lldap-admin-password-1' > /run/test-secrets/lldap-admin
          echo 'alice-password-123' > /run/test-secrets/alice
          echo 'bind-password-xyz' > /run/test-secrets/bind
        '';
      };
      systemd.services.lldap.requires = [ "test-secrets.service" ];

      services.firn.directory = {
        enable = true;
        baseDn = "dc=example,dc=com";
        adminPasswordFile = "/run/test-secrets/lldap-admin";
        groups.git-users = { };
        users.alice = {
          email = "alice@example.com";
          displayName = "Alice";
          groups = [ "git-users" ];
          initialPasswordFile = "/run/test-secrets/alice";
        };
      };
      systemd.services.authentik-secrets.requires = [ "test-secrets.service" ];
      systemd.services.gitea.requires = [ "test-secrets.service" ];

      services.firn.authentik = {
        enable = true;
        url = "http://127.0.0.1:9000";
        secrets.AUTHENTIK_SECRET_KEY = "/run/test-secrets/ak-secret";
        bootstrap = {
          email = "admin@example.com";
          passwordFile = "/run/test-secrets/ak-admin";
          tokenFile = "/run/test-secrets/ak-token";
        };
        directorySource = {
          enable = true;
          bindPasswordFile = "/run/test-secrets/bind";
        };
      };

      security.acme = {
        acceptTerms = true;
        defaults.email = "admin@example.com";
      };
      services.firn.web = {
        enable = true;
        acme.dnsCredentials.CLOUDFLARE_DNS_API_TOKEN = "/run/dns-token";
      };
      services.cloudflared = {
        enable = true;
        tunnels.machine = {
          credentialsFile = "/dev/null";
          default = "http_status:404";
        };
      };
      # It can't connect here; only its ingress is checked (below). A failed
      # unit would fail the switch to the specialisation.
      systemd.services.cloudflared-tunnel-machine.serviceConfig.ExecStart =
        lib.mkForce "${pkgs.coreutils}/bin/sleep infinity";
      services.openssh.enable = true;
      # Lands after the module's Match block; must stay global.
      services.openssh.extraConfig = lib.mkOrder 2000 "AllowTcpForwarding yes";

      services.stratus.gitea = {
        enable = true;
        domain = "git.example.com";
        public = true;
        sso = {
          clientSecretFile = "/run/test-secrets/gitea-client";
          # The first boot builds Authentik's DB; give discovery the max.
          discoveryWait = 150;
        };
      };
      services.gitea.settings = {
        server.ROOT_URL = "http://127.0.0.1:3000/";
        session.COOKIE_SECURE = lib.mkForce false;
      };
      # Subject map, members file and held names default from firn.
      services.firn.accounts.gitea.dryRun = false;
      systemd.services.gitea = {
        serviceConfig.TimeoutStartSec = lib.mkForce "10min";
      };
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
    gitea_cli = "sudo -u gitea gitea --work-path /var/lib/gitea --config /var/lib/gitea/custom/conf/app.ini"

    machine.wait_for_unit("authentik.service")
    machine.wait_for_open_port(9000, timeout=600)
    machine.wait_for_unit("authentik-provider-secret-setup.service", timeout=600)

    with subtest("Authentik has the client, with the secret from the file"):
        p = json.loads(machine.succeed(f"curl -sf {auth} '{api}/providers/oauth2/?name=gitea'"))["results"][0]
        assert p["client_id"] == "gitea", p
        assert p["client_secret"] == "gitea-client-secret-0123456789", "client secret not synced"
        assert [u["url"] for u in p["redirect_uris"]] == ["http://127.0.0.1:3000/user/oauth2/Authentik/callback"], p
        machine.succeed(f"curl -sf {auth} '{api}/core/applications/gitea/'")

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

    with subtest("signing in through Authentik lands signed in to Gitea"):
        machine.wait_until_succeeds(
            f"curl -sf {auth} '{api}/core/users/?username=alice' | jq -e '.results | length == 1'",
            timeout=300,
        )
        machine.succeed(f"{sign_in} alice alice-password-123 >&2")
        assert "alice" in gitea_users(), gitea_users()

    with subtest("someone outside requiredGroup gets no Gitea account"):
        pk = json.loads(machine.succeed(
            f"curl -sf {auth} -X POST -H 'Content-Type: application/json'"
            " -d '{\"username\": \"bob\", \"name\": \"Bob\", \"email\": \"bob@example.com\"}'"
            f" '{api}/core/users/'"
        ))["pk"]
        machine.succeed(
            f"curl -sf {auth} -X POST -H 'Content-Type: application/json'"
            f" -d '{{\"password\": \"bob-password-123\"}}' '{api}/core/users/{pk}/set_password/'"
        )
        machine.fail("${pkgs.python3}/bin/python3 -I ${signIn} http://127.0.0.1:3000 bob bob-password-123 >&2")
        out = machine.succeed(f"{gitea_cli} admin user list")
        assert "bob" not in out, out

    with subtest("Gitea's own sign-up form stays off"):
        page = machine.succeed("curl -s http://127.0.0.1:3000/user/sign_up")
        assert 'name="password"' not in page, "local sign-up form shown"

    with subtest("the provider switches to the directory ID: same person, same account"):
        before = gitea_users()
        alice_uid = json.loads(machine.succeed(f"curl -sf {auth} '{api}/core/users/?username=alice'"))["results"][0]["uid"]
        machine.succeed("/run/current-system/specialisation/directory-ids/bin/switch-to-configuration test >&2")
        machine.wait_for_open_port(9000, timeout=600)
        # Authentik now sends alice's directory ID.
        machine.wait_until_succeeds(
            f"curl -sf {auth} '{api}/core/users/?username=alice' | jq -e '.results[0].attributes.upn != null'",
            timeout=300,
        )
        machine.wait_until_succeeds(
            f"curl -sf {auth} '{api}/providers/oauth2/?name=gitea' | jq -e '.results[0].sub_mode == \"user_upn\"'",
            timeout=300,
        )
        machine.wait_until_succeeds(f"grep -qF '{alice_uid} ' /run/firn-authentik/subject-map", timeout=300)
        machine.wait_until_succeeds(
            "journalctl -u firn-accounts-gitea -o cat | grep -qF 'alice: linked to its new ID'", timeout=120
        )
        machine.wait_for_open_port(3000)
        machine.succeed(f"{sign_in} alice alice-password-123 >&2")
        assert gitea_users() == before, f"{before} -> {gitea_users()}"
        # The lock-out, comparing directory IDs, never took alice for gone.
        machine.succeed("systemctl start firn-accounts-gitea.service")
        machine.fail("journalctl -u firn-accounts-gitea -o cat | grep -F 'alice: not in the group'")

    with subtest("linking again changes nothing"):
        linked = lambda: machine.succeed("journalctl -u firn-accounts-gitea -o cat | grep -cF 'linked to its new ID' || true").strip()
        before = linked()
        machine.succeed("systemctl start firn-accounts-gitea.service")
        assert linked() == before, f"{before} -> {linked()}"

    with subtest("a new ID another account already has is left alone and reported"):
        # Gitea created alice's account under an ID (its login_name); a map line claiming that ID for another account's old
        # ID must not link it there.
        db = "/var/lib/gitea/data/gitea.db"
        sql = f"sudo -u gitea ${pkgs.sqlite}/bin/sqlite3 {db}"
        alice_id = machine.succeed(f"{sql} \"SELECT login_name FROM user WHERE lower_name = 'alice'\"").strip()
        machine.succeed(f"{gitea_cli} admin user create --username carol --email carol@example.com --random-password")
        machine.succeed(
            f"{sql} \"INSERT INTO external_login_user (external_id, user_id, login_source_id, provider)"
            " SELECT 'carol-old-id', id, 1, 'openidConnect' FROM user WHERE lower_name = 'carol'\""
        )
        machine.succeed(f"cp /run/firn-authentik/subject-map /tmp/map.bak && echo 'carol-old-id {alice_id}' >> /run/firn-authentik/subject-map")
        machine.wait_until_succeeds(
            "journalctl -u firn-accounts-gitea -o cat | grep -qF 'carol: its new ID already belongs to alice; left alone'",
            timeout=60,
        )
        stolen = machine.succeed(
            f"{sql} \"SELECT count(*) FROM external_login_user e JOIN user u ON u.id = e.user_id"
            f" WHERE u.lower_name = 'carol' AND e.external_id = '{alice_id}'\""
        ).strip()
        assert stolen == "0", "alice's ID was linked to carol"
        machine.succeed("cp /tmp/map.bak /run/firn-authentik/subject-map")
        machine.succeed(f"{sql} \"DELETE FROM external_login_user WHERE external_id = 'carol-old-id'\"")

    with subtest("every name Gitea holds is published, users and orgs"):
        machine.succeed(f"{gitea_cli} admin user create --username acme --email acme@example.com --random-password")
        machine.succeed("systemctl start firn-accounts-gitea.service")
        names = machine.succeed("cat /run/firn-directory/held-names/gitea").split()
        assert "alice" in names and "carol" in names and "acme" in names, names
        assert machine.succeed("stat -c '%a %U' /run/firn-directory/held-names/gitea").strip() == "644 root"
        machine.fail("ls -A /run/firn-directory/held-names | grep -F .tmp")

    def lldap_gql(query, check):
        login = json.dumps({"username": "admin", "password": "lldap-admin-password-1"})
        token = json.loads(machine.succeed(
            f"curl -sf -H 'Content-Type: application/json' -d {shlex.quote(login)}"
            " http://127.0.0.1:17170/auth/simple/login"
        ))["token"]
        return machine.succeed(
            f"curl -sf -H 'Authorization: Bearer {token}' -H 'Content-Type: application/json'"
            f" -d {shlex.quote(json.dumps({'query': query}))} http://127.0.0.1:17170/api/graphql | jq -ec '{check}'"
        )

    def api_status(token):
        return machine.succeed(
            f"curl -s -o /dev/null -w '%{{http_code}}' -H 'Authorization: token {token}' http://127.0.0.1:3000/api/v1/user"
        )

    def prohibited(user):
        return machine.succeed(
            f"sudo -u gitea ${pkgs.sqlite}/bin/sqlite3 /var/lib/gitea/data/gitea.db"
            f" \"SELECT prohibit_login FROM user WHERE lower_name = '{user}'\""
        ).strip() == "1"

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
        # With the right password: a local account's, and a directory user's.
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
        group_id = lldap_gql('{ groups { id displayName } }', '[.data.groups[] | select(.displayName == "git-users") | .id][0]').strip()
        lldap_gql(f'mutation {{ removeUserFromGroup(userId: "alice", groupId: {group_id}) {{ ok }} }}', ".data.removeUserFromGroup.ok")
        machine.succeed("systemctl start firn-directory-groups.service")
        machine.wait_until_succeeds(
            "journalctl -u firn-accounts-gitea -o cat | grep -qF 'alice: not in the group; sign-in blocked'", timeout=60
        )
        assert prohibited("alice")
        assert api_status(token) != "200", "the token still works"
        machine.fail(f"{sign_in} alice alice-password-123 >&2")
        # Accounts that don't sign in through the provider are never touched.
        assert not prohibited("acme")

        lldap_gql(f'mutation {{ addUserToGroup(userId: "alice", groupId: {group_id}) {{ ok }} }}', ".data.addUserToGroup.ok")
        machine.succeed("systemctl start firn-directory-groups.service")
        machine.wait_until_succeeds(
            "journalctl -u firn-accounts-gitea -o cat | grep -qF 'alice: back in the group; sign-in allowed again'", timeout=60
        )
        assert not prohibited("alice")
        assert api_status(token) == "200"
        machine.succeed(f"{sign_in} alice alice-password-123 >&2")

    with subtest("a block set by hand is not lifted"):
        machine.succeed(
            "sudo -u gitea ${pkgs.sqlite}/bin/sqlite3 /var/lib/gitea/data/gitea.db"
            " \"UPDATE user SET prohibit_login = 1 WHERE lower_name = 'alice'\""
        )
        machine.succeed("systemctl start firn-accounts-gitea.service")
        assert prohibited("alice"), "lockout lifted an admin's block"

    with subtest("no secret appears on a command line"):
        machine.fail("ps -eo args | grep -F -e gitea-client-secret | grep -v grep")
  '';
}
