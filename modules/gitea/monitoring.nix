# Gitea's entry in services.stratus.monitoring.watch: its built-in metrics,
# collected on loopback (not served through nginx), and its dashboard.
# Only with monitoring on.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.stratus.gitea;
  d = import ../monitoring/dashboards.nix { inherit lib pkgs; };

  count = title: metric: d.stat {
    inherit title;
    width = 4;
    queries = [ { expr = metric; } ];
  };
in
{
  config = mkIf (cfg.enable && config.services.stratus.monitoring.enable) {
    services.gitea.settings.metrics.ENABLED = mkDefault true;
    services.firn.web.vhosts.${cfg.domain}.extraLocations."= /metrics".extraConfig = "return 404;";

    services.stratus.monitoring.watch.gitea = {
      scrapeConfigs = [
        {
          job_name = "gitea";
          static_configs = [ { targets = [ "127.0.0.1:${toString cfg.port}" ]; } ];
        }
      ];
      dashboard = d.dashboard {
        uid = "stratus-gitea";
        title = "Gitea";
        panels = [
          (count "People" "gitea_users")
          (count "Organizations" "gitea_organizations")
          (count "Repositories" "gitea_repositories")
          (count "Mirrors" "gitea_mirrors")
          (count "Open issues" "gitea_issues_open")
          (count "Releases" "gitea_releases")
          (d.timeseries {
            title = "Repositories and issues";
            width = 12;
            queries = [
              {
                expr = "gitea_repositories";
                legend = "repositories";
              }
              {
                expr = "gitea_issues";
                legend = "issues";
              }
              {
                expr = "gitea_comments";
                legend = "comments";
              }
            ];
          })
          (d.timeseries {
            title = "Memory";
            unit = "bytes";
            width = 6;
            queries = [ { expr = ''process_resident_memory_bytes{job="gitea"}''; } ];
          })
          (d.timeseries {
            title = "CPU";
            unit = "percentunit";
            width = 6;
            queries = [ { expr = ''rate(process_cpu_seconds_total{job="gitea"}[5m])''; } ];
          })
        ];
      };
    };
  };
}
