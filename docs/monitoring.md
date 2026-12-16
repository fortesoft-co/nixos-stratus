# Monitoring

`nixosModules.monitoring` · options under `services.stratus.monitoring` ·
[options reference](reference/monitoring.md)

[Prometheus](https://prometheus.io) collecting the host's and the apps'
metrics, [Alertmanager](https://prometheus.io/docs/alerting/latest/alertmanager/)
sending its alerts to [ntfy](ntfy.md), and [Grafana](https://grafana.com)
showing the dashboards at `grafana.<domain>`, signed in through Authentik.

```nix
services.stratus.ntfy.enable = true;
services.stratus.monitoring.enable = true;
```

Then add yourself to `stratus_monitoring_admins`, or anyone who should look to
`stratus_monitoring_users`, and open `https://grafana.example.com`.

## What's watched

Each entry in `watch` is one thing watched: what Prometheus collects for it,
its alert rules, and its Grafana dashboard. stratus brings these:

| Entry | What it collects | It alerts when |
|---|---|---|
| `host` | CPU, memory, disks, network, units ([node exporter](https://github.com/prometheus/node_exporter)) | a disk is over 90% full, or 95%; a disk fills up within a day at its current rate; memory is under 10% for 10 minutes; the kernel killed a process for memory; the load is twice the CPUs for 30 minutes; the host restarted |
| `disks` | the drives' health ([smartctl exporter](https://github.com/prometheus-community/smartctl_exporter)) | SMART says a drive is failing; an NVMe drive raises a critical warning; a drive has used 90% of its rated life; a drive runs over 65°C |
| `certificates` | when each of the host's certificates expires | one expires within 14 days, or 3 |
| `monitoring` | Prometheus, Alertmanager and Grafana themselves | something Prometheus collects from doesn't answer for 5 minutes; rules fail to run; alerts fail to get out |

Each stratus app brings its own entry when it's on: `gitea` (people,
repositories, issues, Gitea's memory and CPU), `ntfy` (subscribers, messages
published and refused) and `backups` (see [watching
backups](backups.md#watched)). Their metrics are collected on loopback, never
served through nginx.

Turn any entry off, or add your own:

```nix
services.stratus.monitoring.watch = {
  disks.enable = false; # a VM, no drives of its own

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
        expr = ''up{job="router"} == 0'';
        for = "5m";
        labels.severity = "warning";
        annotations.summary = "The router doesn't answer";
      }
    ];
    dashboard = ./router.json;
  };
};
```

- **`watch.<name>.enable`:** collect it, alert on it and show its dashboard.
- **`watch.<name>.scrapeConfigs`:** Prometheus scrape configs.
- **`watch.<name>.rules`:** alerting and recording rules, as one rule group
  named after the entry. Give each alert a `severity` label: `critical`,
  `warning` or `info`.
- **`watch.<name>.dashboard`:** a dashboard as a JSON file, Grafana's export
  with "Export for sharing externally" off.

`certificates` is read through `host`'s exporter, so it needs `host` on.

## Alerts

A firing alert goes to ntfy like the host's own: to `alerts`, with every alert,
and to its entry's app's topic, or else `alerts-host` (see [ntfy's
alerts](ntfy.md#alerts)). `gitea`'s alerts go to `alerts-gitea`,
`monitoring`'s to `alerts-monitoring`, `backups`' to `alerts-backups`, and
`host`'s, `disks`' and `certificates`' to `alerts-host`; an entry of yours goes to `alerts-host`
unless a route claims it. It's sent over loopback as `stratus_alerts`. Alerts
of the same kind on the same thing come together, a firing one again every 12
hours, and a last message when it clears.

`ntfy.priority` sets ntfy's priority by severity: `critical` is urgent,
`warning` default and `info` low. A cleared alert is low.

With `ntfy.enable = false`, or without stratus's ntfy, the alerts stay in
Alertmanager. Give it a receiver of your own through
`services.prometheus.alertmanager.configuration`, which then replaces
stratus's.

**Failed units aren't among the rules.** [firn's
alerts](https://github.com/fortesoft-co/nixos-firn) report those the moment
systemd marks one failed, with nothing else running, while Prometheus only
looks every 30 seconds. So the two don't send the same thing twice: firn
reports units, Prometheus everything firn can't see. Failed units still show on
the Host dashboard. Monitoring's own units are among the ones firn watches, so
if monitoring stops, you hear about that too.

## Who gets in

Grafana has no passwords of its own and no local admin: signing in is only
through Authentik, and the groups decide, at every sign-in:

| Group | In Grafana |
|---|---|
| `stratus_monitoring_users` | Sees every dashboard (Viewer). |
| `stratus_monitoring_admins` | Grafana's admin: dashboards, data sources, settings. |

Anyone in neither doesn't get in. Use groups of your own with `sso.usersGroup`
and `sso.adminsGroup`. `stratus_monitor` is in the users group.

The client secret (`sso.clientSecretFile`, client `sso.clientId`) and
Grafana's secret key (`secretKeyFile`), which encrypts what Grafana stores,
are made on the host with [`secrets.generate`](foundation.md#secrets);
otherwise set both. The secret key can't be changed later without
re-encrypting what it protects.

Grafana is reachable on the LAN; `public = true` puts it on the tunnel too.
Prometheus and Alertmanager are never served: they listen on loopback only.
Nothing is reported to or fetched from grafana.com: Grafana's plugins come from
Nix (`services.grafana.declarativePlugins`), never downloaded at startup.

## Dashboards

Each entry's dashboard is in Grafana's Stratus folder: Host, Disks,
Certificates, Monitoring, and each app's. They're kept as config says, so
editing one in Grafana doesn't stick; save a copy under another name instead,
or add yours to `watch`. Prometheus and Alertmanager are set up as data
sources.

## Data

Prometheus keeps what it collects for `retention.time`, 30 days by default.
For a single host that's in the hundreds of megabytes. `retention.size` caps
the disk it may use too: past it, the oldest data goes first.

Their folders are `prometheus/`, `alertmanager/` and `grafana/` in the
foundation's [`stateDir`](foundation.md#where-state-is-kept) when that's set,
else under `/var/lib`. Prometheus's and Alertmanager's are bind-mounted to
their usual place inside their own units only. Their own settings stay on
`services.prometheus` and `services.grafana`.

With [backups](backups.md#what-stratus-backs-up) on, Grafana's database (the
`grafana` item) and Alertmanager's silences (`alertmanager`) are backed up.
The metrics history isn't, unless `services.stratus.backups.items.prometheus.enable
= true`.

## Options

| Option | Default | |
|---|---|---|
| `enable` | `false` | Turn monitoring on. |
| `domain` | `grafana.<domain>` | Name Grafana is served under. |
| `public` | `false` | Grafana reachable from the internet, through the tunnel. |
| `ports.grafana` | `3030` | Grafana's loopback port. |
| `ports.prometheus` | `9090` | Prometheus's loopback port. |
| `ports.alertmanager` | `9093` | Alertmanager's loopback port. |
| `ports.bridge` | `9095` | Loopback port of the bridge from Alertmanager to ntfy. |
| `retention.time` | `30d` | How long Prometheus keeps data. |
| `retention.size` | `null` | Most disk it may use. |
| `ntfy.enable` | with ntfy's alerts | Send alerts to ntfy. |
| `ntfy.priority` | critical urgent, warning default, info low | ntfy priority by severity. |
| `sso.clientId` | `grafana` | OAuth2 client ID. |
| `sso.clientSecretFile` | generated, with `secrets.generate` | Its client secret. |
| `sso.usersGroup` | `stratus_monitoring_users` | Who sees the dashboards. |
| `sso.adminsGroup` | `stratus_monitoring_admins` | Grafana's admins. |
| `secretKeyFile` | generated, with `secrets.generate` | Grafana's secret key. |
| `watch.<name>.enable` | `true` | Watch it. |
| `watch.<name>.scrapeConfigs` | `[ ]` | What Prometheus collects. |
| `watch.<name>.rules` | `[ ]` | Its alert rules. |
| `watch.<name>.dashboard` | `null` | Its dashboard. |
