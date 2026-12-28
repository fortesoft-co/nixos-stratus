# What stratus backs up of itself and its apps (services.stratus.backups
# with the foundation, Gitea, ntfy and monitoring), proved with real data:
# each item backed up, its data lost, restored with stratus-restore, the
# app working on it again, and the restore undone from its safety backup.
# Then disaster recovery: everything on the host gone but its config, the
# recovery secret and the backup disk; one stratus-restore --all brings it
# all back.
{
  pkgs,
  self,
}:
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
      gitea.enable = true;
      ntfy.enable = true;
      monitoring.enable = true;
      backups = {
        enable = true;
        recoveryKeyFile = "/run/test-secrets/recovery";
        repositories.usb.path = "/mnt/usb/restic";
      };
    };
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
  itemsOf = c: lib.attrNames (lib.filterAttrs (_: i: i.enable) c.services.stratus.backups.items);
  plain = evalWith { };
  relocated = evalWith { services.stratus.stateDir = "/srv/stratus"; };
  items = relocated.services.stratus.backups.items;
in
# Every app's item, Prometheus's only when asked for.
assert
  itemsOf plain == [
    "alertmanager"
    "authentik"
    "gitea"
    "grafana"
    "ntfy"
    "stratus"
  ];
assert !(lib.elem "--web.enable-admin-api" plain.services.prometheus.extraFlags);
assert lib.elem "--web.enable-admin-api" (evalWith {
  services.stratus.backups.items.prometheus.enable = true;
}).services.prometheus.extraFlags;
# Left in /var/lib, DynamicUsers' folders are backed up where they really are.
assert plain.services.stratus.backups.items.authentik.paths == [ "/var/lib/private/authentik" ];
assert plain.services.stratus.backups.items.alertmanager.paths == [ "/var/lib/private/alertmanager" ];
# In stateDir, each app's folder.
assert items.gitea.paths == [ "/srv/stratus/gitea" ];
assert items.authentik.paths == [ "/srv/stratus/authentik" ];
assert
  items.stratus.paths == [
    "/srv/stratus/secrets"
    "/srv/stratus/app-access"
  ];
assert lib.all (n: items.${n}.tier == "critical") [
  "stratus"
  "authentik"
  "gitea"
  "ntfy"
  "grafana"
];
assert items.alertmanager.tier == "standard" && items.prometheus.tier == "bulk";
# A database stratus didn't make isn't backed up, and says so.
assert lib.any (lib.hasInfix "Authentik's database isn't local") (evalWith {
  services.firn.authentik.database.create = false;
}).warnings;
pkgs.testers.runNixOSTest {
  name = "stratus-backups-apps";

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
      virtualisation.diskSize = 6144;
      # The backup disk: what survives the host.
      virtualisation.emptyDiskImages = [ 2048 ];

      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
        pkgs.sqlite
        config.services.gitea.package
      ];

      systemd.services.test-secrets = {
        wantedBy = [ "multi-user.target" ];
        before = [
          "firn-authentik-secrets.service"
          "firn-users.service"
          "ntfy-sh.service"
          "stratus-backups-init-usb.service"
        ];
        requiredBy = [
          "firn-authentik-secrets.service"
          "stratus-backups-init-usb.service"
        ];
        serviceConfig.Type = "oneshot";
        serviceConfig.RemainAfterExit = true;
        script = ''
          install -d -m 0700 /run/test-secrets
          umask 077
          echo 'akadmin-password-1' > /run/test-secrets/ak-admin
          echo 'test-api-token-0123456789' > /run/test-secrets/ak-token
          echo 'unused' > /run/test-secrets/dns-token
          echo 'reader-password-123' > /run/test-secrets/reader
          echo 'the-recovery-secret' > /run/test-secrets/recovery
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
      };

      services.stratus.ntfy.users.reader = {
        passwordFile = "/run/test-secrets/reader";
        access."alerts*" = "read-only";
      };

      services.stratus.backups.items.prometheus.enable = true;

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
        mount "authentik"
        // mount "firn-app-access"
        // {
          "/mnt/usb" = {
            device = "/dev/vdb";
            fsType = "ext4";
            autoFormat = true;
          };
        };
    };

  testScript = ''
    import json, re, time

    state = "/srv/stratus"
    token = "-H 'Authorization: Bearer test-api-token-0123456789'"
    ak = "http://127.0.0.1:9000/api/v3"
    gitea_cli = f"sudo -u gitea gitea --work-path {state}/gitea --config {state}/gitea/custom/conf/app.ini"
    gitea_api = "http://127.0.0.1:3000/api/v1"
    tester = ""  # set once the account and its token exist
    ntfy = "http://127.0.0.1:2586"
    am = "http://127.0.0.1:9093/api/v2"
    prom = "http://127.0.0.1:9090/api/v1"
    grafana_db = f"sudo -u grafana sqlite3 -cmd '.timeout 5000' {state}/grafana/data/grafana.db"

    def back_up(item):
        machine.succeed(f"systemctl start stratus-backup-{item}.service")

    def restore(item, *args):
        out = machine.succeed(f"stratus-restore {item} --yes {' '.join(args)} 2>&1")
        print(out)
        return out

    def undo_of(out):
        m = re.search(r"undo with: (stratus-restore \S+ --snapshot \S+ --no-safety-backup)", out)
        assert m, out
        return m.group(1) + " --yes"

    def wait_authentik():
        machine.wait_for_unit("authentik.service", timeout=600)
        machine.wait_until_succeeds(f"curl -sf {token} {ak}/core/users/?username=akadmin | jq -e '.results | length == 1'", timeout=600)

    def ak_user(name):
        return json.loads(machine.succeed(f"curl -sf {token} '{ak}/core/users/?username={name}'"))["results"]

    def repos():
        out = machine.succeed(f"curl -sf {tester} '{gitea_api}/user/repos'")
        return sorted(r["name"] for r in json.loads(out))

    def wait_gitea():
        machine.wait_for_unit("gitea.service")
        machine.wait_until_succeeds("curl -sf http://127.0.0.1:3000/api/healthz", timeout=120)

    def ntfy_token():
        out = machine.succeed(f"curl -sf -u reader:reader-password-123 -XPOST {ntfy}/v1/account/token")
        return json.loads(out)["token"]

    def token_works(tk):
        machine.wait_until_succeeds(f"curl -sf {ntfy}/v1/health", timeout=60)
        code = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -H 'Authorization: Bearer {tk}' {ntfy}/v1/account")
        return code == "200"

    def kv(key):
        return machine.succeed(f"{grafana_db} \"select value from kv_store where namespace='stratus-test' and key='{key}'\"").strip()

    def silences(comment):
        machine.wait_until_succeeds(f"curl -sf {am}/status", timeout=60)
        out = json.loads(machine.succeed(f"curl -sf {am}/silences"))
        return [s["status"]["state"] for s in out if s["comment"] == comment]

    def add_silence(comment):
        now = time.time()
        body = json.dumps({
            "matchers": [{"name": "alertname", "value": "Nothing", "isRegex": False, "isEqual": True}],
            "startsAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - 60)),
            "endsAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now + 86400)),
            "createdBy": "test",
            "comment": comment,
        })
        return json.loads(machine.succeed(f"curl -sf -XPOST -H 'Content-Type: application/json' -d '{body}' {am}/silences"))["silenceID"]

    machine.wait_for_unit("multi-user.target")
    wait_authentik()
    wait_gitea()
    machine.wait_for_unit("stratus-backups-init-usb.service")

    with subtest("Authentik: a deleted user comes back with the database, and the undo takes it away again"):
        machine.succeed(f"curl -sf {token} -XPOST -H 'Content-Type: application/json' -d '{{\"username\": \"dora\", \"name\": \"Dora\"}}' {ak}/core/users/")
        back_up("authentik")
        pk = ak_user("dora")[0]["pk"]
        machine.succeed(f"curl -sf {token} -XDELETE {ak}/core/users/{pk}/")
        assert ak_user("dora") == []
        out = restore("authentik")
        wait_authentik()
        assert len(ak_user("dora")) == 1
        machine.succeed(undo_of(out))
        wait_authentik()
        assert ak_user("dora") == []

    with subtest("Gitea: its database and repositories come back as they were, and the undo goes back"):
        machine.succeed(f"{gitea_cli} admin user create --username tester --email tester@example.com --random-password --must-change-password=false")
        gitea_token = machine.succeed(f"{gitea_cli} admin user generate-access-token --username tester --token-name test --scopes all --raw").strip()
        tester = f"-H 'Authorization: token {gitea_token}'"
        machine.succeed(f"curl -sf {tester} -XPOST -H 'Content-Type: application/json' -d '{{\"name\": \"kept\", \"auto_init\": true}}' {gitea_api}/user/repos")
        back_up("gitea")
        machine.succeed(f"curl -sf {tester} -XDELETE {gitea_api}/repos/tester/kept")
        machine.succeed(f"curl -sf {tester} -XPOST -H 'Content-Type: application/json' -d '{{\"name\": \"later\"}}' {gitea_api}/user/repos")
        assert repos() == ["later"]
        out = restore("gitea")
        wait_gitea()
        assert repos() == ["kept"], repos()
        # The repository's files, not just its row.
        machine.succeed(f"curl -sf {tester} {gitea_api}/repos/tester/kept/contents/README.md")
        machine.succeed(f"test ! -e {state}/gitea/repositories/tester/later.git")
        assert machine.succeed(f"stat -c %U {state}/gitea/data/gitea.db").strip() == "gitea"
        machine.succeed(undo_of(out))
        wait_gitea()
        assert repos() == ["later"], repos()

    with subtest("ntfy: a token made by signing in survives losing user.db"):
        tk = ntfy_token()
        assert token_works(tk)
        back_up("ntfy")
        machine.succeed(f"systemctl stop ntfy-sh.service && rm {state}/ntfy/user.db* && systemctl start ntfy-sh.service")
        assert not token_works(tk)
        # The declared accounts are back by themselves; the token isn't.
        machine.succeed(f"curl -sf -u reader:reader-password-123 {ntfy}/v1/account")
        out = restore("ntfy")
        assert token_works(tk)
        machine.succeed(undo_of(out))
        assert not token_works(tk)

    with subtest("Grafana: its database comes back, copied consistently while it ran"):
        machine.wait_until_succeeds("curl -sf http://127.0.0.1:3030/api/health", timeout=120)
        machine.succeed(f"{grafana_db} \"insert into kv_store (org_id, namespace, key, value, created, updated) values (0, 'stratus-test', 'marker', 'before', datetime('now'), datetime('now'))\"")
        back_up("grafana")
        machine.succeed(f"{grafana_db} \"update kv_store set value = 'after' where namespace = 'stratus-test'\"")
        out = restore("grafana")
        assert kv("marker") == "before"
        machine.wait_until_succeeds("curl -sf http://127.0.0.1:3030/api/health | jq -e '.database == \"ok\"'", timeout=120)
        machine.succeed(undo_of(out))
        assert kv("marker") == "after"

    with subtest("Alertmanager: an expired silence is active again; the backup is current, not its last write"):
        sid = add_silence("kept")
        back_up("alertmanager")
        # Stopped for its backup, and started again.
        machine.wait_until_succeeds(f"curl -sf {am}/status", timeout=60)
        machine.succeed(f"curl -sf -XDELETE {am}/silence/{sid}")
        assert silences("kept") == ["expired"]
        out = restore("alertmanager")
        assert silences("kept") == ["active"], silences("kept")
        machine.succeed(undo_of(out))
        assert silences("kept") == ["expired"]

    with subtest("Prometheus (turned on): lost history comes back from its snapshot"):
        machine.wait_until_succeeds(f"curl -sfG {prom}/query --data-urlencode 'query=up' | jq -e '.data.result | length > 0'", timeout=120)
        then = time.time()
        before = f"curl -sfG {prom}/query --data-urlencode 'query=up' --data-urlencode 'time={then}' | jq -e '.data.result | length > 0'"
        machine.succeed(before)
        back_up("prometheus")
        machine.succeed(f"systemctl stop prometheus.service && rm -rf {state}/prometheus/data/* && systemctl start prometheus.service")
        machine.wait_until_succeeds(f"curl -sf {prom}/status/runtimeinfo", timeout=60)
        machine.fail(before)
        restore("prometheus")
        machine.wait_until_succeeds(before, timeout=120)

    with subtest("the generated secrets are an item of their own"):
        back_up("stratus")
        out = machine.succeed("restic -r /mnt/usb/restic -p /var/lib/stratus-backups/keys/usb ls latest --tag item:stratus")
        assert f"{state}/secrets/authentik-secret-key" in out, out

    # ── Disaster recovery ─────────────────────────────────────────────────
    with subtest("disaster recovery: the backup of everything"):
        machine.succeed(f"curl -sf {token} -XPOST -H 'Content-Type: application/json' -d '{{\"username\": \"erin\", \"name\": \"Erin\"}}' {ak}/core/users/")
        machine.succeed(f"curl -sf {tester} -XPOST -H 'Content-Type: application/json' -d '{{\"name\": \"precious\", \"auto_init\": true}}' {gitea_api}/user/repos")
        dr_token = ntfy_token()
        machine.succeed(f"{grafana_db} \"update kv_store set value = 'disaster' where namespace = 'stratus-test'\"")
        add_silence("disaster")
        secrets = machine.succeed(f"cd {state}/secrets && sha256sum *")
        machine.succeed("systemctl start stratus-backups-job-nightly.service")
        machine.wait_until_succeeds("! systemctl list-jobs --no-legend | grep -q backup-", timeout=600)
        for item in ["alertmanager", "authentik", "gitea", "grafana", "ntfy", "prometheus", "stratus"]:
            out = machine.succeed(f"journalctl -u stratus-backup-{item}.service -o cat")
            assert out.count(f"Finished Back up {item}.") >= 2, (item, out)

    with subtest("disaster recovery: the host loses everything but the backup disk"):
        for unit in ["stratus-backups-job-nightly.timer", "authentik.service", "authentik-worker.service", "gitea.service",
                     "ntfy-sh.service", "grafana.service", "prometheus.service", "alertmanager.service",
                     "postgresql.target", "postgresql.service"]:
            machine.execute(f"systemctl stop {unit}")
        machine.fail("systemctl is-active --quiet postgresql.service")
        machine.succeed(f"rm -rf {state} /var/lib/postgresql /var/lib/stratus-backups /var/lib/stratus-ntfy")
        machine.shutdown()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        wait_authentik()
        wait_gitea()
        # A new host: new secrets, empty apps.
        assert ak_user("erin") == []
        assert machine.succeed(f"cd {state}/secrets && sha256sum *") != secrets

    with subtest("disaster recovery: the recovery secret opens the backups again"):
        machine.wait_for_unit("stratus-backups-init-usb.service")
        out = machine.succeed("journalctl -u stratus-backups-init-usb.service -o cat")
        assert "added with the recovery secret" in out, out
        machine.succeed("test -s /var/lib/stratus-backups/keys/usb")

    with subtest("disaster recovery: stratus-restore --all brings every app back"):
        out = machine.succeed("stratus-restore --all --yes 2>&1")
        print(out)
        assert machine.succeed(f"cd {state}/secrets && sha256sum *") == secrets
        wait_authentik()
        assert len(ak_user("erin")) == 1
        wait_gitea()
        assert "precious" in repos(), repos()
        machine.succeed(f"curl -sf {tester} {gitea_api}/repos/tester/precious/contents/README.md")
        assert token_works(dr_token)
        assert kv("marker") == "disaster"
        assert silences("disaster") == ["active"]
        # Everything using the restored secrets is running on them.
        machine.wait_until_succeeds("systemctl is-active authentik.service gitea.service grafana.service ntfy-sh.service", timeout=300)
        machine.fail("systemctl is-failed --quiet authentik.service authentik-worker.service gitea.service grafana.service ntfy-sh.service")
  '';
}
