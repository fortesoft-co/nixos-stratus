# monitoring: options reference

<!-- Generated from the modules by `nix run .#update-reference`. Don't edit. -->

Every option under `services.stratus.monitoring`, grouped by the file that declares it, with the systemd units and commands each file makes. How to use them: [monitoring](../monitoring.md).

| File | Options | Units and commands |
|---|---|---|
| [modules/monitoring](#modulesmonitoring) | 0 | 1 |
| [options](#options) | 22 | 0 |
| [watches](#watches) | 0 | 2 |

## modules/monitoring

[`modules/monitoring/default.nix`](../../modules/monitoring/default.nix)

Makes `stratus-monitoring-ntfy.service`.

## options

[`modules/monitoring/options.nix`](../../modules/monitoring/options.nix)

### `domain`

Name Grafana is served under, over HTTPS.

- Type: string
- Default: `"grafana.${services.stratus.domain}"`

### `enable`

Whether to enable monitoring: Prometheus collecting the host's and the apps' metrics,
alerts through Alertmanager to ntfy, and Grafana's dashboards, with
sign-in through Authentik.

- Type: boolean
- Default: `false`
- Example: `true`

### `ntfy.enable`

Send Prometheus's alerts to stratus's ntfy, as `stratus_alerts`
(services.stratus.ntfy.alerts), over loopback. Off: they stay in
Alertmanager, for a receiver of your own
(services.prometheus.alertmanager.configuration).

- Type: boolean
- Default: `services.stratus.ntfy.enable && services.stratus.ntfy.alerts.enable`

### `ntfy.priority`

ntfy priority for a firing alert, by its `severity` label. A
severity not listed gets `default`; a resolved alert gets `low`.

- Type: attribute set of (one of "min", "low", "default", "high", "urgent")
- Default:

  ```nix
  {
    critical = "urgent";
    info = "low";
    warning = "default";
  }
  ```

### `ntfy.topic`

Topic Prometheus's alerts go to: by default the host's own alerts
topic, so one subscription has everything.

- Type: string matching the pattern [-_A-Za-z0-9]{1,64}
- Default: `services.stratus.ntfy.topics.alerts`

### `ports.alertmanager`

Loopback port Alertmanager listens on.

- Type: 16 bit unsigned integer; between 0 and 65535 (both inclusive)
- Default: `9093`

### `ports.bridge`

Loopback port of the bridge that hands Alertmanager's alerts to ntfy.

- Type: 16 bit unsigned integer; between 0 and 65535 (both inclusive)
- Default: `9095`

### `ports.grafana`

Loopback port Grafana listens on.

- Type: 16 bit unsigned integer; between 0 and 65535 (both inclusive)
- Default: `3030`

### `ports.prometheus`

Loopback port Prometheus listens on.

- Type: 16 bit unsigned integer; between 0 and 65535 (both inclusive)
- Default: `9090`

### `public`

Grafana reachable from the internet under the same name, through the
tunnel. On the LAN it's reached directly either way. Prometheus and
Alertmanager are never served: they listen on loopback only.

- Type: boolean
- Default: `false`

### `retention.size`

Most disk Prometheus may use: past it, the oldest data is deleted
first, whatever `time` says. null = only `time` limits it.

- Type: null or string matching the pattern [0-9]+(B|KB|MB|GB|TB|PB|EB)
- Default: `null`
- Example: `"20GB"`

### `retention.time`

How long Prometheus keeps what it collects. Older data is deleted.

- Type: string matching the pattern [0-9]+(ms|s|m|h|d|w|y)
- Default: `"30d"`
- Example: `"90d"`

### `secretKeyFile`

Runtime path to a file holding Grafana's secret key, which encrypts
what Grafana stores (data source passwords, …), readable by root. It
can't be changed later without re-encrypting those. Made on the host
with `services.stratus.secrets.generate`; required otherwise.

- Type: null or absolute path to a runtime secret file (a string, outside the Nix store)
- Default: `"${services.stratus.secrets.dir}/grafana-secret-key" with secrets.generate, else null`

### `sso.adminsGroup`

Members may sign in too, as Grafana admins: dashboards, data
sources and Grafana's settings. Their role follows the group at
each sign-in.

- Type: string
- Default: `"stratus_monitoring_admins"`

### `sso.clientId`

OAuth2 client ID.

- Type: string
- Default: `"grafana"`

### `sso.clientSecretFile`

Runtime path to a file holding the client secret, readable by root.
Authentik and Grafana both read it; it reaches grafana.service as a
systemd credential. Made on the host with
`services.stratus.secrets.generate`; required otherwise.

- Type: null or absolute path to a runtime secret file (a string, outside the Nix store)
- Default: `"${services.stratus.secrets.dir}/grafana-oidc" with secrets.generate, else null`

### `sso.usersGroup`

Members may sign in to Grafana and see every dashboard (Grafana's
Viewer). `stratus_monitor` is in it.

- Type: string
- Default: `"stratus_monitoring_users"`

### `watch`

What's watched, one entry each: what Prometheus collects for it, its
alert rules, and its Grafana dashboard. Stratus brings `host`,
`disks`, `certificates` and `monitoring`, and each stratus app brings
its own (`gitea`, `ntfy`) when it's on. Turn any off, or add your own.

Unit failures aren't among the rules: firn's alerts
(services.firn.alerts) report those the moment they happen, also
when monitoring itself is down.

- Type: attribute set of (submodule)
- Default: `{ }`
- Example:

  ```nix
  {
    # Not this one.
    disks.enable = false;
    # Something of your own.
    router = {
      scrapeConfigs = [
        {
          job_name = "router";
          static_configs = [ { targets = [ "192.168.1.1:9100" ]; } ];
        }
      ];
      rules = [
        {
          alert = "RouterDown";
          expr = '''up{job="router"} == 0''';
          for = "5m";
          labels.severity = "warning";
          annotations.summary = "The router doesn't answer";
        }
      ];
      dashboard = ./router.json;
    };
  }
  ```

### `watch.<name>.dashboard`

Grafana dashboard, as a JSON file (Grafana's export, "Export
for sharing externally" off), in the Stratus folder.
null = none.

- Type: null or absolute path
- Default: `null`

### `watch.<name>.enable`

Collect it, alert on it and show its dashboard.

- Type: boolean
- Default: `true`

### `watch.<name>.rules`

Prometheus alerting and recording rules, as one rule group
named after this entry. Give alerts a `severity` label
(critical, warning or info): it sets the ntfy priority.

- Type: list of (attribute set)
- Default: `[ ]`

### `watch.<name>.scrapeConfigs`

Prometheus scrape configs
(services.prometheus.scrapeConfigs).

- Type: list of (attribute set)
- Default: `[ ]`

## watches

[`modules/monitoring/watches.nix`](../../modules/monitoring/watches.nix)

Makes `stratus-monitoring-certificates.service`, `stratus-monitoring-certificates.timer`.
