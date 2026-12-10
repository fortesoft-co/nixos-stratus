# ntfy's entry in services.stratus.monitoring.watch: its metrics, on a
# loopback port of their own (not served through nginx), and its dashboard.
# Only with monitoring on.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.stratus.ntfy;
  d = import ../monitoring/dashboards.nix { inherit lib pkgs; };

  count = title: metric: d.stat {
    inherit title;
    width = 6;
    queries = [ { expr = metric; } ];
  };
in
{
  config = mkIf (cfg.enable && config.services.stratus.monitoring.enable) {
    services.ntfy-sh.settings.metrics-listen-http = "127.0.0.1:${toString cfg.metricsPort}";

    services.stratus.monitoring.watch.ntfy = {
      scrapeConfigs = [
        {
          job_name = "ntfy";
          static_configs = [ { targets = [ "127.0.0.1:${toString cfg.metricsPort}" ]; } ];
        }
      ];
      dashboard = d.dashboard {
        uid = "stratus-ntfy";
        title = "ntfy";
        panels = [
          (count "Subscribers" "ntfy_subscribers_total")
          (count "Topics in use" "ntfy_topics_total")
          (count "Messages kept" "ntfy_messages_cached_total")
          (count "Attachments" "ntfy_attachments_total_size")
          (d.timeseries {
            title = "Messages published";
            width = 12;
            queries = [
              {
                expr = "increase(ntfy_messages_published_success[1h])";
                legend = "published";
              }
              {
                expr = "increase(ntfy_messages_published_failure[1h])";
                legend = "refused or failed";
              }
            ];
          })
          (d.timeseries {
            title = "Requests by answer";
            width = 12;
            queries = [
              {
                expr = "sum by (http_code) (increase(ntfy_http_requests_total[1h]))";
                legend = "{{http_code}}";
              }
            ];
          })
        ];
      };
    };
  };
}
