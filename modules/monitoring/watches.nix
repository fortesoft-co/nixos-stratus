# What stratus watches itself: the host (node exporter), its disks' health
# (smartctl exporter), its certificates, and monitoring's own parts. Each
# app's module brings its own entry.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.stratus.monitoring;
  exporters = config.services.prometheus.exporters;
  d = import ./dashboards.nix { inherit lib pkgs; };

  inherit (cfg) textfileDir;

  local = job: port: {
    job_name = job;
    static_configs = [ { targets = [ "127.0.0.1:${toString port}" ]; } ];
  };

  # Real filesystems: not memory-backed, not the store (read-only by
  # design), not /boot (small and full by design).
  fs = ''fstype!~"tmpfs|ramfs|devtmpfs|overlay|squashfs|nsfs|fuse.*",mountpoint!~"/nix/store|/boot.*"'';
  fsFree = "node_filesystem_avail_bytes{${fs}} / node_filesystem_size_bytes{${fs}}";

  rule =
    alert: severity: expr: for: summary: description:
    {
      inherit alert expr;
      labels.severity = severity;
      annotations = { inherit summary description; };
    }
    // optionalAttrs (for != null) { inherit for; };

  certificates = pkgs.writeShellScript "stratus-monitoring-certificates" ''
    set -eu
    out=${textfileDir}/certificates.prom
    {
      echo "# HELP stratus_certificate_expiry_timestamp_seconds When the certificate stops being valid."
      echo "# TYPE stratus_certificate_expiry_timestamp_seconds gauge"
      for cert in /var/lib/acme/*/cert.pem; do
        [ -e "$cert" ] || continue
        name=$(basename "$(dirname "$cert")")
        end=$(${pkgs.openssl}/bin/openssl x509 -enddate -noout -in "$cert" | cut -d= -f2)
        echo "stratus_certificate_expiry_timestamp_seconds{name=\"$name\"} $(date -d "$end" +%s)"
      done
    } > "$out.new"
    mv "$out.new" "$out"
  '';
in
{
  config = mkIf cfg.enable (mkMerge [
    {
      services.stratus.monitoring.watch = {
        host = {
          scrapeConfigs = [ (local "node" exporters.node.port) ];
          rules = [
            (rule "DiskSpaceLow" "warning" "${fsFree} < 0.10" "10m" "{{ $labels.mountpoint }} is over 90% full"
              "{{ $labels.mountpoint }} on {{ $labels.instance }} has {{ $value | humanizePercentage }} free."
            )
            (rule "DiskSpaceCritical" "critical" "${fsFree} < 0.05" "5m"
              "{{ $labels.mountpoint }} is nearly full"
              "{{ $labels.mountpoint }} on {{ $labels.instance }} has {{ $value | humanizePercentage }} free."
            )
            (rule "DiskFillingUp" "warning"
              "predict_linear(node_filesystem_avail_bytes{${fs}}[6h], 86400) < 0 and ${fsFree} < 0.25"
              "1h"
              "{{ $labels.mountpoint }} fills up within a day"
              "At the last six hours' rate, {{ $labels.mountpoint }} on {{ $labels.instance }} is full within 24 hours."
            )
            (rule "MemoryLow" "warning" "node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes < 0.10"
              "10m"
              "Memory is running out"
              "{{ $labels.instance }} has {{ $value | humanizePercentage }} of its memory available."
            )
            (rule "OutOfMemoryKill" "warning" "increase(node_vmstat_oom_kill[10m]) > 0" null
              "A process was killed for memory"
              "The kernel on {{ $labels.instance }} ran out of memory and killed a process."
            )
            (rule "HighLoad" "warning"
              ''node_load15 / on(instance) count by (instance) (node_cpu_seconds_total{mode="idle"}) > 2''
              "30m"
              "The host is overloaded"
              "{{ $labels.instance }} has had twice as much work as CPUs for half an hour."
            )
            (rule "HostRebooted" "info" "node_time_seconds - node_boot_time_seconds < 600" null
              "The host restarted"
              "{{ $labels.instance }} started {{ $value | humanizeDuration }} ago."
            )
          ];
          dashboard = d.dashboard {
            uid = "stratus-host";
            title = "Host";
            panels = [
              (d.stat {
                title = "Up for";
                unit = "s";
                queries = [ { expr = "node_time_seconds - node_boot_time_seconds"; } ];
              })
              (d.stat {
                title = "CPU";
                unit = "percentunit";
                thresholds = [
                  {
                    color = "orange";
                    value = 0.8;
                  }
                ];
                queries = [ { expr = ''1 - avg(rate(node_cpu_seconds_total{mode="idle"}[5m]))''; } ];
              })
              (d.stat {
                title = "Memory used";
                unit = "percentunit";
                thresholds = [
                  {
                    color = "orange";
                    value = 0.9;
                  }
                ];
                queries = [ { expr = "1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes"; } ];
              })
              (d.stat {
                title = "Root disk used";
                unit = "percentunit";
                thresholds = [
                  {
                    color = "orange";
                    value = 0.9;
                  }
                ];
                queries = [
                  {
                    expr = ''1 - node_filesystem_avail_bytes{mountpoint="/"} / node_filesystem_size_bytes{mountpoint="/"}'';
                  }
                ];
              })
              (d.stat {
                title = "Failed units";
                description = "Reported by firn's alerts as they happen; the list is below.";
                thresholds = [
                  {
                    color = "red";
                    value = 1;
                  }
                ];
                queries = [ { expr = ''count(node_systemd_unit_state{state="failed"} == 1) or vector(0)''; } ];
              })
              (d.stat {
                title = "Alerts firing";
                thresholds = [
                  {
                    color = "red";
                    value = 1;
                  }
                ];
                queries = [ { expr = ''count(ALERTS{alertstate="firing"}) or vector(0)''; } ];
              })
              (d.timeseries {
                title = "CPU";
                unit = "percentunit";
                width = 12;
                queries = [
                  {
                    expr = ''sum by (mode) (rate(node_cpu_seconds_total{mode!="idle"}[5m])) / scalar(count(node_cpu_seconds_total{mode="idle"}))'';
                    legend = "{{mode}}";
                  }
                ];
              })
              (d.timeseries {
                title = "Memory";
                unit = "bytes";
                width = 12;
                queries = [
                  {
                    expr = "node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes";
                    legend = "used";
                  }
                  {
                    expr = "node_memory_MemAvailable_bytes";
                    legend = "available";
                  }
                ];
              })
              (d.bars {
                title = "Disk space used";
                unit = "percentunit";
                min = 0;
                max = 1;
                width = 12;
                thresholds = [
                  {
                    color = "orange";
                    value = 0.9;
                  }
                  {
                    color = "red";
                    value = 0.95;
                  }
                ];
                queries = [
                  {
                    expr = "1 - ${fsFree}";
                    legend = "{{mountpoint}}";
                  }
                ];
              })
              (d.timeseries {
                title = "Disk reads and writes";
                unit = "Bps";
                width = 12;
                queries = [
                  {
                    expr = "sum by (device) (rate(node_disk_read_bytes_total[5m]))";
                    legend = "{{device}} read";
                  }
                  {
                    expr = "-sum by (device) (rate(node_disk_written_bytes_total[5m]))";
                    legend = "{{device}} written";
                  }
                ];
              })
              (d.timeseries {
                title = "Network";
                unit = "bps";
                width = 12;
                queries = [
                  {
                    expr = ''sum by (device) (rate(node_network_receive_bytes_total{device!~"lo|veth.*|docker.*|br-.*"}[5m])) * 8'';
                    legend = "{{device}} in";
                  }
                  {
                    expr = ''-sum by (device) (rate(node_network_transmit_bytes_total{device!~"lo|veth.*|docker.*|br-.*"}[5m])) * 8'';
                    legend = "{{device}} out";
                  }
                ];
              })
              (d.timeseries {
                title = "Load";
                width = 12;
                queries = [
                  {
                    expr = "node_load1";
                    legend = "1 min";
                  }
                  {
                    expr = "node_load15";
                    legend = "15 min";
                  }
                  {
                    expr = ''count(node_cpu_seconds_total{mode="idle"})'';
                    legend = "CPUs";
                  }
                ];
              })
              (d.table {
                title = "Failed units";
                width = 12;
                height = 6;
                queries = [
                  {
                    expr = ''node_systemd_unit_state{state="failed"} == 1'';
                    instant = true;
                  }
                ];
              })
              (d.table {
                title = "Alerts firing";
                width = 12;
                height = 6;
                queries = [
                  {
                    expr = ''ALERTS{alertstate="firing"}'';
                    instant = true;
                  }
                ];
              })
            ];
          };
        };

        disks = {
          scrapeConfigs = [ (local "smartctl" exporters.smartctl.port) ];
          rules = [
            (rule "DiskFailing" "critical" "smartctl_device_smart_status == 0" null
              "Disk {{ $labels.device }} is failing"
              "SMART on {{ $labels.instance }} reports {{ $labels.device }} ({{ $labels.model_name }}) as failing. Replace it and check the backups."
            )
            (rule "DiskCriticalWarning" "critical" "smartctl_device_critical_warning > 0" null
              "Disk {{ $labels.device }} reports a critical warning"
              "The NVMe drive {{ $labels.device }} on {{ $labels.instance }} raised a critical warning."
            )
            (rule "DiskWornOut" "warning" "smartctl_device_percentage_used >= 90" null
              "Disk {{ $labels.device }} is nearly worn out"
              "{{ $labels.device }} on {{ $labels.instance }} has used {{ $value }}% of its rated life."
            )
            (rule "DiskHot" "warning" ''smartctl_device_temperature{temperature_type="current"} > 65'' "15m"
              "Disk {{ $labels.device }} runs hot"
              "{{ $labels.device }} on {{ $labels.instance }} is at {{ $value }}°C."
            )
          ];
          dashboard = d.dashboard {
            uid = "stratus-disks";
            title = "Disks";
            panels = [
              (d.table {
                title = "Disks";
                width = 24;
                height = 6;
                queries = [
                  {
                    expr = "smartctl_device";
                    instant = true;
                  }
                ];
              })
              (d.stat {
                title = "SMART";
                description = "1 = passed, 0 = failing.";
                width = 8;
                thresholds = [ ];
                extra.fieldConfig.defaults = {
                  color.mode = "thresholds";
                  thresholds = {
                    mode = "absolute";
                    steps = [
                      {
                        color = "red";
                        value = null;
                      }
                      {
                        color = "green";
                        value = 1;
                      }
                    ];
                  };
                };
                queries = [
                  {
                    expr = "smartctl_device_smart_status";
                    legend = "{{device}}";
                  }
                ];
              })
              (d.timeseries {
                title = "Temperature";
                unit = "celsius";
                width = 8;
                queries = [
                  {
                    expr = ''smartctl_device_temperature{temperature_type="current"}'';
                    legend = "{{device}}";
                  }
                ];
              })
              (d.bars {
                title = "Life used";
                unit = "percent";
                min = 0;
                max = 100;
                width = 8;
                queries = [
                  {
                    expr = "smartctl_device_percentage_used";
                    legend = "{{device}}";
                  }
                ];
              })
            ];
          };
        };

        certificates = {
          # Read by the node exporter's textfile collector (host).
          rules = [
            (rule "CertificateExpiring" "warning"
              "stratus_certificate_expiry_timestamp_seconds - time() < 14 * 86400"
              null
              "Certificate {{ $labels.name }} expires soon"
              "The certificate for {{ $labels.name }} expires in {{ $value | humanizeDuration }}; it should have been renewed by now."
            )
            (rule "CertificateExpiringCritical" "critical"
              "stratus_certificate_expiry_timestamp_seconds - time() < 3 * 86400"
              null
              "Certificate {{ $labels.name }} is about to expire"
              "The certificate for {{ $labels.name }} expires in {{ $value | humanizeDuration }}."
            )
          ];
          dashboard = d.dashboard {
            uid = "stratus-certificates";
            title = "Certificates";
            panels = [
              (d.bars {
                title = "Days left";
                unit = "d";
                width = 24;
                thresholds = [ ];
                extra.fieldConfig.defaults = {
                  unit = "d";
                  color.mode = "thresholds";
                  thresholds = {
                    mode = "absolute";
                    steps = [
                      {
                        color = "red";
                        value = null;
                      }
                      {
                        color = "orange";
                        value = 3;
                      }
                      {
                        color = "green";
                        value = 14;
                      }
                    ];
                  };
                };
                queries = [
                  {
                    expr = "(stratus_certificate_expiry_timestamp_seconds - time()) / 86400";
                    legend = "{{name}}";
                  }
                ];
              })
            ];
          };
        };

        monitoring = {
          scrapeConfigs = [
            (local "prometheus" cfg.ports.prometheus)
            (local "alertmanager" cfg.ports.alertmanager)
            (local "grafana" cfg.ports.grafana)
          ];
          rules = [
            (rule "TargetDown" "warning" "up == 0" "5m" "{{ $labels.job }} doesn't answer"
              "Prometheus hasn't reached {{ $labels.job }} at {{ $labels.instance }} for 5 minutes."
            )
            (rule "RulesFailing" "warning" "increase(prometheus_rule_evaluation_failures_total[10m]) > 0" null
              "Alert rules fail to run"
              "Rules in {{ $labels.rule_group }} failed to evaluate; Prometheus's log says why."
            )
            (rule "NotificationsFailing" "warning" "increase(alertmanager_notifications_failed_total[10m]) > 0"
              null
              "Alerts aren't getting out"
              "Alertmanager failed to send to {{ $labels.integration }}; its log says why."
            )
          ];
          dashboard = d.dashboard {
            uid = "stratus-monitoring";
            title = "Monitoring";
            panels = [
              (d.table {
                title = "What's collected";
                width = 12;
                height = 8;
                queries = [
                  {
                    expr = "up";
                    instant = true;
                  }
                ];
                extra.transformations = [
                  {
                    id = "organize";
                    options.excludeByName = {
                      Time = true;
                      __name__ = true;
                    };
                    options.renameByName.Value = "up";
                  }
                ];
              })
              (d.timeseries {
                title = "Series stored";
                width = 12;
                queries = [ { expr = "prometheus_tsdb_head_series"; } ];
              })
              (d.timeseries {
                title = "Prometheus's disk";
                unit = "bytes";
                width = 12;
                queries = [
                  { expr = "prometheus_tsdb_storage_blocks_bytes + prometheus_tsdb_wal_storage_size_bytes"; }
                ];
              })
              (d.timeseries {
                title = "Notifications sent";
                width = 12;
                queries = [
                  {
                    expr = "increase(alertmanager_notifications_total[1h])";
                    legend = "{{integration}} sent";
                  }
                  {
                    expr = "increase(alertmanager_notifications_failed_total[1h])";
                    legend = "{{integration}} failed";
                  }
                ];
              })
            ];
          };
        };
      };
    }

    (mkIf cfg.watch.host.enable {
      services.prometheus.exporters.node = {
        enable = true;
        listenAddress = "127.0.0.1";
        enabledCollectors = [
          "systemd"
          "textfile"
        ];
        extraFlags = [ "--collector.textfile.directory=${textfileDir}" ];
      };
      systemd.tmpfiles.rules = [ "d ${textfileDir} 0755 root root - -" ];
    })

    (mkIf cfg.watch.disks.enable {
      services.prometheus.exporters.smartctl = {
        enable = true;
        listenAddress = "127.0.0.1";
      };
    })

    (mkIf cfg.watch.certificates.enable {
      systemd.services.stratus-monitoring-certificates = {
        description = "When this host's certificates expire, for Prometheus";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = certificates;
          ProtectSystem = "strict";
          ReadWritePaths = [ textfileDir ];
          ProtectHome = true;
          PrivateNetwork = true;
          NoNewPrivileges = true;
        };
      };
      systemd.timers.stratus-monitoring-certificates = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "1min";
          OnUnitActiveSec = "1h";
        };
      };
    })
  ]);
}
