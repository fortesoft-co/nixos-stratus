# services.stratus.monitoring on the foundation, with ntfy and Gitea.
# Prometheus collects every entry in `watch` (the host, its disks and
# certificates, monitoring itself, and each app's own), with the rules
# loaded and checked; a firing alert reaches ntfy's alerts topic as an
# urgent message, published by stratus_alerts over loopback; Grafana
# signs in through Authentik only, as Viewer or admin by group, and
# nobody outside them gets in; the dashboards are there; and everything is
# kept in the one stateDir folder.
#
# Sign-in runs over plain HTTP on loopback: there is no ACME here.
{
  pkgs,
  self,
}:
let
  inherit (pkgs) lib;

  ids = {
    alice = "aaaaaaaa-0000-4000-8000-00000000000a";
    bob = "bbbbbbbb-0000-4000-8000-00000000000b";
    carol = "cccccccc-0000-4000-8000-00000000000c";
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
    services.stratus.ntfy.enable = true;
    services.stratus.monitoring.enable = true;
  };

  evalWith =
    extra:
    (import "${pkgs.path}/nixos/lib/eval-config.nix" {
      system = pkgs.stdenv.hostPlatform.system;
      modules = [
        self.nixosModules.default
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
  jobs = c: map (s: s.job_name) c.services.prometheus.scrapeConfigs;

  plain = evalWith { };
  ak = plain.services.firn.authentik;
  withGitea = evalWith { services.stratus.gitea.enable = true; };
  noDisks = evalWith { services.stratus.monitoring.watch.disks.enable = false; };
  noGenerate = evalWith { services.stratus.secrets.generate = lib.mkForce false; };
  public = evalWith { services.stratus.monitoring.public = true; };
  noNtfy = evalWith { services.stratus.ntfy.enable = lib.mkForce false; };
  relocated = evalWith { services.stratus.stateDir = "/srv/stratus"; };
  withBackups = evalWith {
    services.stratus.backups = {
      enable = true;
      repositories.usb.path = "/mnt/backup/restic";
    };
  };
  # A backup server alone, no backups of its own.
  withServer = evalWith {
    services.stratus.backups.server = {
      enable = true;
      clients.laptop.repositoryPasswordFile = "/run/keys/laptop";
    };
  };
  serverRules = map (r: r.alert) withServer.services.stratus.monitoring.watch.backups.rules;

  signIn = pkgs.writeText "sign-in.py" ''
    import http.cookiejar, json, sys, urllib.parse, urllib.request

    grafana, user, password = sys.argv[1:4]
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
                raise SystemExit(f"stopped at flow stage: {comp}")
        raise SystemExit("flow did not finish")

    url = f"{grafana}/login/generic_oauth"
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
    print("landed", url.split("?")[0], file=sys.stderr)
    status, _, body = request(f"{grafana}/api/user")
    if status != 200:
        raise SystemExit(f"not signed in to Grafana: /api/user {status} {body[:200]!r}")
    me = json.loads(body)
    _, _, body = request(f"{grafana}/api/user/orgs")
    me["orgs"] = json.loads(body)
    _, _, body = request(f"{grafana}/api/search?type=dash-db")
    me["dashboards"] = sorted(d["title"] for d in json.loads(body))
    print(json.dumps(me))
  '';
in
# Everything stratus watches, and each app's own when it's on.
assert failing plain == [ ];
assert
  lib.sort lib.lessThan (jobs plain) == [
    "alertmanager"
    "grafana"
    "node"
    "ntfy"
    "prometheus"
    "smartctl"
  ];
assert lib.elem "gitea" (jobs withGitea);
assert withGitea.services.gitea.settings.metrics.ENABLED;
assert
  withGitea.services.firn.web.vhosts."git.example.com".extraLocations."= /metrics".extraConfig
  == "return 404;";
# One off: not collected, no exporter, no rules.
assert !(lib.elem "smartctl" (jobs noDisks));
assert !noDisks.services.prometheus.exporters.smartctl.enable;
# Grafana's groups are stratus's, and stratus_monitor reads.
assert ak.groups.stratus_monitoring_users.gidNumber == 29503;
assert ak.groups.stratus_monitoring_admins.gidNumber == 29504;
assert
  ak.oidcClients.grafana.groups == [
    "stratus_monitoring_users"
    "stratus_monitoring_admins"
  ];
assert ak.oidcClients.grafana.redirectUris == [ "https://grafana.example.com/login/generic_oauth" ];
assert lib.elem "stratus_monitoring_users" ak.users.stratus_monitor.groups;
# Its secrets are made on the host, or required.
assert lib.all (n: plain.services.stratus.secrets.generated ? ${n}) [
  "grafana-oidc"
  "grafana-secret-key"
];
assert lib.any (lib.hasInfix "monitoring.sso.clientSecretFile: set it") (failing noGenerate);
assert lib.any (lib.hasInfix "monitoring.secretKeyFile: set it") (failing noGenerate);
# LAN-only unless public; Prometheus and Alertmanager are never served.
assert !plain.services.firn.web.vhosts."grafana.example.com".public;
assert public.services.firn.web.vhosts."grafana.example.com".public;
assert lib.elem "grafana" public.services.stratus.publicApps;
assert plain.services.prometheus.listenAddress == "127.0.0.1";
assert plain.services.prometheus.alertmanager.listenAddress == "127.0.0.1";
assert plain.services.prometheus.alertmanager.extraFlags == [ "--cluster.listen-address=" ];
# 30 days by default; a size cap only when asked.
assert plain.services.prometheus.retentionTime == "30d";
assert plain.services.prometheus.extraFlags == [ ];
assert
  (evalWith { services.stratus.monitoring.retention.size = "20GB"; }).services.prometheus.extraFlags
  == [ "--storage.tsdb.retention.size=20GB" ];
# Each alert twice: to the topic with all, and to its entry's app's topic
# (monitoring's own entry is monitoring's) or the host's.
assert
  plain.services.prometheus.alertmanager-ntfy.settings.ntfy.notification.topic
  == ''payload.receiver == "ntfy-all" ? "alerts" : (labels.watch == "monitoring" ? "alerts-monitoring" : (labels.watch == "ntfy" ? "alerts-ntfy" : ("alerts-host")))'';
assert lib.elem "stratus_alerts:alerts-monitoring:write-only"
  plain.services.ntfy-sh.settings.auth-access;
assert lib.elem "gitea" withGitea.services.stratus.ntfy.alerts.routes.gitea.watch;
# Without ntfy they stay in Alertmanager.
assert failing noNtfy == [ ];
assert !noNtfy.services.prometheus.alertmanager-ntfy.enable;
assert noNtfy.services.prometheus.alertmanager.configuration.route.receiver == "none";
# firn's alerts watch monitoring itself.
assert lib.all (u: lib.elem u plain.services.firn.alerts.units) [
  "prometheus.service"
  "alertmanager.service"
  "alertmanager-ntfy.service"
  "grafana.service"
];
# Backups watched: their units alert, their metrics are collected, their
# own topic.
assert !(plain.services.stratus.monitoring.watch ? backups);
assert withBackups.services.stratus.monitoring.watch.backups.rules != [ ];
assert lib.all (u: lib.elem u withBackups.services.firn.alerts.units) [
  "backup-ntfy.service"
  "backup-grafana.service"
  "backups-init-usb.service"
  "backups-check-usb.service"
  "backups-prune-usb.service"
];
assert withBackups.services.stratus.backups.metricsDir == "/run/stratus-monitoring/textfile";
assert withBackups.services.stratus.ntfy.alerts.routes.backups.topic == "alerts-backups";
# A backup server: served under its name, LAN-only, with TLS; its units
# alert on the backups topic; its own rules, none of the backups'.
assert withServer.services.firn.web.vhosts ? "backups.example.com";
assert withServer.services.firn.web.vhosts."backups.example.com".port == 8100;
assert !withServer.services.firn.web.vhosts."backups.example.com".public;
assert lib.all (u: lib.elem u withServer.services.firn.alerts.units) [
  "restic-rest-server.service"
  "backups-server-setup.service"
  "backups-server-metrics.service"
  "backups-server-prune-laptop.service"
  "backups-server-check-laptop.service"
];
assert
  serverRules == [
    "BackupSpaceLow"
    "BackupClientSilent"
  ];
assert lib.elem "restic-rest-server.service"
  withServer.services.stratus.ntfy.alerts.routes.backups.units;
assert withServer.services.stratus.backups.metricsDir == "/run/stratus-monitoring/textfile";
# Its folders: in stateDir, bind-mounted inside the units.
assert relocated.services.grafana.dataDir == "/srv/stratus/grafana";
assert
  relocated.systemd.services.prometheus.serviceConfig.BindPaths == [
    "/srv/stratus/prometheus:/var/lib/prometheus2"
  ];
assert
  relocated.systemd.services.alertmanager.serviceConfig.BindPaths == [
    "/srv/stratus/alertmanager:/var/lib/alertmanager"
  ];
pkgs.testers.runNixOSTest {
  name = "stratus-monitoring";

  nodes.machine =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    {
      imports = [
        self.nixosModules.default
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
          "authentik-secrets.service"
          "firn-users.service"
          "ntfy-sh.service"
        ];
        requiredBy = [ "authentik-secrets.service" ];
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
          echo 'carol-password-123' > /run/test-secrets/carol
          echo 'reader-password-123' > /run/test-secrets/reader
        '';
      };

      services.firn.authentik = {
        url = "http://127.0.0.1:9000";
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
              "stratus_monitoring_users"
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
          carol = {
            id = ids.carol;
            email = "carol@example.com";
            uidNumber = 20003;
            groups = [
              "firn_members"
              "stratus_monitoring_admins"
            ];
            initialPasswordFile = "/run/test-secrets/carol";
          };
        };
      };

      services.stratus.stateDir = "/srv/stratus";
      virtualisation.fileSystems =
        let
          state = import "${self.inputs.nixos-firn}/lib/state.nix" { inherit lib pkgs; };
          mount =
            name:
            (state.relocate {
              inherit name;
              source = "/srv/stratus/${lib.removePrefix "firn-" name}";
              target = "/var/lib/${name}";
            }).fileSystems;
        in
        mount "authentik";

      # Backups: an item that fails, one that never runs and goes stale
      # (the test backdates its declaration), and a repository whose budget
      # anything exceeds.
      environment.etc."backup-recovery".text = "recovery-secret-0123456789";
      services.stratus.backups = {
        enable = true;
        recoveryKeyFile = "/etc/backup-recovery";
        repositories.local = {
          path = "/var/lib/backup-test";
          budget = "1";
        };
        jobs.quick.staleAfter = "1h";
        items = {
          fails = {
            prepare = "echo 'the database is down' >&2; exit 3";
            job = "quick";
          };
          never = {
            paths = [ "/etc/hostname" ];
            job = "quick";
          };
          small.paths = [ "/etc/hostname" ];
        };
      };

      # Someone reading every alert topic.
      services.stratus.ntfy.users.reader = {
        passwordFile = "/run/test-secrets/reader";
        access."alerts*" = "read-only";
      };
      # The test alert's entry belongs to an app.
      services.stratus.ntfy.alerts.routes.testapp.watch = [ "test" ];

      services.stratus.monitoring.watch.test.rules = [
        {
          alert = "AlwaysFiring";
          expr = "vector(1)";
          labels.severity = "critical";
          annotations = {
            summary = "The test alert fires";
            description = "It always does.";
          };
        }
      ];

      services.grafana.settings = {
        server.root_url = "http://127.0.0.1:3030/";
        security.cookie_secure = lib.mkForce false;
      };
    };

  testScript = ''
    import json

    state = "/srv/stratus"
    prom = "http://127.0.0.1:9090/api/v1"
    reader = "-u reader:reader-password-123"
    sign_in = "${pkgs.python3}/bin/python3 -I ${signIn} http://127.0.0.1:3030"

    def query(q):
        out = json.loads(machine.succeed(f"curl -sfG {prom}/query --data-urlencode 'query={q}'"))
        return out["data"]["result"]

    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("prometheus.service")
    machine.wait_for_unit("alertmanager.service")
    machine.wait_for_unit("alertmanager-ntfy.service")
    machine.wait_for_unit("ntfy-sh.service")

    with subtest("Prometheus collects every entry, and all answer"):
        machine.succeed("systemctl start stratus-monitoring-certificates.service")
        machine.wait_until_succeeds(
            f"curl -sf {prom}/targets | jq -e '[.data.activeTargets[] | .health] | length == 6 and all(. == \"up\")'",
            timeout=300,
        )
        jobs = sorted(t["labels"]["job"] for t in json.loads(machine.succeed(f"curl -sf {prom}/targets"))["data"]["activeTargets"])
        assert jobs == ["alertmanager", "grafana", "node", "ntfy", "prometheus", "smartctl"], jobs

    with subtest("the rules are loaded, one group per entry"):
        groups = sorted(g["name"] for g in json.loads(machine.succeed(f"curl -sf {prom}/rules"))["data"]["groups"])
        assert groups == ["backups", "certificates", "disks", "host", "monitoring", "test"], groups

    with subtest("the certificates' expiry is collected"):
        machine.wait_until_succeeds(
            f"curl -sfG {prom}/query --data-urlencode 'query=stratus_certificate_expiry_timestamp_seconds' | jq -e '.data.result | length > 0'",
            timeout=120,
        )

    with subtest("failed units show, from the host's exporter"):
        assert query("node_systemd_unit_state{name=\"prometheus.service\",state=\"active\"}")[0]["value"][1] == "1"

    # Every poll waits first: ntfy limits requests per address, and the
    # alerts published over loopback share this one's.
    def titles(topic):
        out = machine.succeed(f"sleep 4; curl -sf {reader} 'http://127.0.0.1:2586/{topic}/json?poll=1'")
        return [json.loads(l) for l in out.splitlines()]

    with subtest("a firing alert reaches the topic with all, urgent, and its app's"):
        machine.wait_until_succeeds(
            f"sleep 4; curl -sf {reader} 'http://127.0.0.1:2586/alerts/json?poll=1' | grep -F 'The test alert fires'",
            timeout=300,
        )
        m = next(m for m in titles("alerts") if m.get("title") == "The test alert fires")
        assert m["priority"] == 5, m
        assert m["message"] == "It always does.", m
        machine.wait_until_succeeds(
            f"sleep 4; curl -sf {reader} 'http://127.0.0.1:2586/alerts-testapp/json?poll=1' | grep -F 'The test alert fires'",
            timeout=60,
        )
        assert not any(m.get("title") == "The test alert fires" for m in titles("alerts-host"))

    with subtest("an alert no app claims goes to the host's topic, low for info"):
        # The VM has just started: HostRebooted fires.
        machine.wait_until_succeeds(
            f"sleep 4; curl -sf {reader} 'http://127.0.0.1:2586/alerts-host/json?poll=1' | grep -F 'The host restarted'",
            timeout=300,
        )
        m = next(m for m in titles("alerts-host") if m.get("title") == "The host restarted")
        assert m["priority"] == 2, m
        assert any(m.get("title") == "The host restarted" for m in titles("alerts"))
        # The bridge's token file is root's alone.
        assert machine.succeed("stat -c '%a %U' /run/stratus-monitoring-ntfy/auth.yml").strip() == "600 root"

    with subtest("a failing backup alerts at once, on its own topic"):
        machine.wait_for_unit("backups-init-local.service")
        machine.fail("systemctl start backup-fails.service")
        machine.wait_until_succeeds(
            f"sleep 4; curl -sf {reader} 'http://127.0.0.1:2586/alerts-backups/json?poll=1' | grep -F 'backup-fails.service failed'",
            timeout=120,
        )
        m = next(m for m in titles("alerts-backups") if "backup-fails.service failed" in m.get("title", ""))
        assert "the database is down" in m["message"], m
        # Not the host's topic: the app's.
        assert not any("backup-fails" in m.get("title", "") for m in titles("alerts-host"))

    with subtest("an item that never ran goes stale, from when it was declared"):
        machine.wait_until_succeeds(
            f"curl -sfG {prom}/query --data-urlencode 'query=stratus_backup_declared_timestamp_seconds{{item=\"never\"}}' | jq -e '.data.result | length == 1'",
            timeout=120,
        )
        # Declared two hours ago, stale after one.
        machine.succeed(
            "jq '.local.firstSeen -= 7200' /var/lib/stratus-backups/items/never.json > /tmp/never.json"
            " && mv /tmp/never.json /var/lib/stratus-backups/items/never.json"
            " && systemctl restart backups-metrics.service"
        )
        out = machine.wait_until_succeeds(
            f"sleep 4; curl -sf {reader} 'http://127.0.0.1:2586/alerts-backups/json?poll=1' | grep -F 'isn'",
            timeout=300,
        )
        assert "never isn" in out, out
        # A nightly item isn't stale yet.
        assert "ntfy isn" not in out, out

    with subtest("a repository over its budget alerts; the backup still works"):
        machine.succeed("systemctl start backup-small.service")
        machine.wait_until_succeeds(
            f"sleep 4; curl -sf {reader} 'http://127.0.0.1:2586/alerts-backups/json?poll=1' | grep -F 'local is over its budget'",
            timeout=300,
        )
        out = machine.succeed("cat /run/stratus-monitoring/textfile/backups-repo-local.prom")
        assert 'stratus_backup_repository_budget_bytes{repository="local"} 1' in out, out
        # Its disk, for BackupSpaceLow: the repository joined to the free
        # space of the filesystem holding it.
        assert 'stratus_backup_storage_info{repository="local",mountpoint="/"} 1' in out, out
        machine.wait_until_succeeds(
            f"curl -sfG {prom}/query --data-urlencode 'query=max by (mountpoint) (node_filesystem_avail_bytes / node_filesystem_size_bytes) * on(mountpoint) group_right() stratus_backup_storage_info' | jq -e '.data.result | map(.metric.repository) == [\"local\"]'",
            timeout=120,
        )

    with subtest("Grafana has no password sign-in and no admin of its own"):
        machine.wait_for_unit("grafana.service")
        machine.wait_for_open_port(3030)
        machine.succeed("curl -sf http://127.0.0.1:3030/api/health")
        # Nothing fetched from grafana.com: no plugins downloaded, no keys.
        machine.fail("journalctl -u grafana -b --no-pager | grep -F grafana.com")
        code = machine.succeed("curl -s -o /dev/null -w '%{http_code}' -u admin:admin http://127.0.0.1:3030/api/user")
        assert code == "401", code
        loc = machine.succeed("curl -s -o /dev/null -w '%{redirect_url}' http://127.0.0.1:3030/login/generic_oauth")
        assert loc.startswith("http://127.0.0.1:9000/application/o/authorize/"), loc

    machine.wait_for_unit("authentik.service")
    machine.wait_for_open_port(9000, timeout=600)
    machine.wait_for_unit("authentik-provider-secret-setup.service", timeout=600)
    machine.wait_until_succeeds(
        "curl -sf -H 'Authorization: Bearer test-api-token-0123456789' 'http://127.0.0.1:9000/api/v3/core/users/?username=carol' | jq -e '.results | length == 1'",
        timeout=300,
    )

    with subtest("a member of the users group signs in as Viewer, and sees the dashboards"):
        me = json.loads(machine.succeed(f"{sign_in} alice alice-password-123"))
        assert me["login"] == "alice", me
        assert me["orgs"][0]["role"] == "Viewer", me
        assert not me["isGrafanaAdmin"], me
        assert me["dashboards"] == ["Backups", "Certificates", "Disks", "Host", "Monitoring", "ntfy"], me

    with subtest("a member of the admins group signs in as Grafana's admin"):
        me = json.loads(machine.succeed(f"{sign_in} carol carol-password-123"))
        assert me["orgs"][0]["role"] == "Admin", me
        assert me["isGrafanaAdmin"], me

    with subtest("someone in neither group doesn't get in: Authentik stops them"):
        out = machine.fail(f"{sign_in} bob bob-password-123 2>&1")
        assert "landed http://127.0.0.1:9000/application/o/authorize/" in out, out

    with subtest("nginx serves Grafana under its name, but not its metrics"):
        web = "curl -sk --resolve grafana.example.com:443:127.0.0.1"
        assert machine.succeed(f"{web} -o /dev/null -w '%{{http_code}}' https://grafana.example.com/api/health") == "200"
        assert machine.succeed(f"{web} -o /dev/null -w '%{{http_code}}' https://grafana.example.com/metrics") == "404"
        # Prometheus and Alertmanager are on loopback only.
        machine.fail("ss -Hltn 'sport = :9090' | grep -vF 127.0.0.1:9090")
        machine.fail("ss -Hltn 'sport = :9093' | grep -vF 127.0.0.1:9093")
        # One Alertmanager: nothing listens for cluster peers.
        machine.fail("ss -Hltn 'sport = :9094' | grep -q .")

    with subtest("everything is kept in stratus's one folder"):
        listed = machine.succeed(f"ls {state}").split()
        for d in ["alertmanager", "grafana", "ntfy", "prometheus", "secrets"]:
            assert d in listed, listed
        machine.succeed(f"test -d {state}/prometheus/data/wal")
        assert machine.succeed(f"stat -c '%U' {state}/prometheus").strip() == "prometheus"
        machine.succeed(f"test -f {state}/grafana/data/grafana.db")
        assert machine.succeed(f"stat -c '%U' {state}/alertmanager").strip() == "alertmanager"
        # Bind-mounted inside the units only: the host's /var/lib copies stay empty.
        machine.succeed("test -z \"$(ls -A /var/lib/prometheus2)\"")
  '';
}
