# Every option of ntfy on stratus, services.stratus.ntfy. ntfy's own stay on
# services.ntfy-sh.
{
  config,
  lib,
  ...
}:
with lib;
let
  cfg = config.services.stratus.ntfy;
  stratus = config.services.stratus;
  inherit (import ../../lib/types.nix { inherit lib; }) secretPath;

  topic = types.strMatching "[-_A-Za-z0-9]{1,64}";

  permission = types.enum [
    "read-write"
    "read-only"
    "write-only"
    "deny"
  ];
in
{
  options.services.stratus.ntfy = {
    enable = mkEnableOption "ntfy, push notifications, with the host's alerts sent to it";

    domain = mkOption {
      type = types.str;
      default = "ntfy.${stratus.domain}";
      defaultText = literalExpression ''"ntfy.''${services.stratus.domain}"'';
      description = "Name ntfy is served under, over HTTPS.";
    };

    public = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Reachable from the internet under the same name, through the tunnel,
        so phones get notifications away from home. On the LAN it's reached
        directly either way.
      '';
    };

    port = mkOption {
      type = types.port;
      default = 2586;
      description = "Loopback port ntfy listens on.";
    };

    metricsPort = mkOption {
      type = types.port;
      default = 2587;
      description = "Loopback port ntfy serves its metrics on, with monitoring on.";
    };

    topics = {
      alerts = mkOption {
        type = topic;
        default = "alerts";
        description = ''
          Every alert: the host's (services.firn.alerts) and monitoring's.
          Subscribe to it for everything. Renaming it moves everyone's
          access with it; subscribe to the new name.
        '';
      };

      host = mkOption {
        type = topic;
        default = "alerts-host";
        description = ''
          The alerts no app claims (`alerts.routes`): the host and its
          foundation (web, DNS, tunnel, certificates), its disks, and the
          units you add. With each app's topic, every alert is on exactly
          one of them, besides `topics.alerts`.
        '';
      };
    };

    alerts = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Send the host's alerts (services.firn.alerts: a unit failing, and
          working again) to ntfy over loopback, so they still get out when
          nginx, DNS or the tunnel is what broke: each to `topics.alerts`,
          and to its app's topic (`alerts.routes`) or else `topics.host`.
          They're published as `stratus_alerts`, an account that may only
          write to those topics.
        '';
      };

      tokenFile = mkOption {
        type = types.nullOr secretPath;
        default = if stratus.secrets.generate == true then "${stratus.secrets.dir}/ntfy-alerts-token" else null;
        defaultText = literalExpression ''"''${services.stratus.secrets.dir}/ntfy-alerts-token" with secrets.generate, else null'';
        description = ''
          Runtime path to a file holding `stratus_alerts`'s access token,
          readable by root. Made on the host with
          `services.stratus.secrets.generate`; otherwise required, as an ntfy
          token: `tk_` and 29 letters, digits, `-` or `_` (`ntfy token
          generate` makes one).
        '';
      };

      routes = mkOption {
        default = { };
        example = literalExpression ''
          {
            # Gitea's alerts to a topic of another name.
            gitea.topic = "git-alerts";
            # A service of yours, with a topic of its own.
            wiki.units = [ "wiki.service" ];
          }
        '';
        description = ''
          Alerts that belong to an app, each also sent to the app's own
          topic instead of `topics.host`, so someone can follow only that
          app, or be given only its topic. Each stratus app adds its own
          (`gitea`, `ntfy`, `monitoring`), and stratus adds `authentik`.
        '';
        type = types.attrsOf (
          types.submodule (
            { name, ... }:
            {
              options = {
                topic = mkOption {
                  type = topic;
                  default = "alerts-${name}";
                  defaultText = literalExpression ''"alerts-<name>"'';
                  description = "Topic this app's alerts go to.";
                };

                units = mkOption {
                  type = types.listOf types.str;
                  default = [ ];
                  example = [
                    "wiki.service"
                    "wiki-*"
                  ];
                  description = ''
                    Units whose failures are this app's, by name; `*`
                    matches any characters. They're watched when
                    services.firn.alerts watches them.
                  '';
                };

                watch = mkOption {
                  type = types.listOf types.str;
                  default = [ ];
                  description = ''
                    Monitoring's entries (services.stratus.monitoring.watch)
                    whose alerts are this app's.
                  '';
                };
              };
            }
          )
        );
      };

      writeBridgeAuth = mkOption {
        type = types.str;
        readOnly = true;
        internal = true;
        description = ''
          Command that writes `stratus_alerts`'s token, as an alertmanager-ntfy
          config file, to the path given after it. Run as root.
        '';
      };
    };

    users = mkOption {
      default = { };
      example = literalExpression ''
        {
          alice = {
            passwordFile = "/run/secrets/ntfy-alice";
            admin = true;
          };
          bob.tokens.phone = "/run/secrets/ntfy-bob-phone";
          stratus_monitor.passwordFile = "/run/secrets/ntfy-monitor";
        }
      '';
      description = ''
        ntfy's accounts, declared: ntfy has its own, separate from
        Authentik, since its apps sign in to ntfy directly. Each needs a
        password, a token, or both. Accounts removed here are removed from
        ntfy, and accounts made by hand in ntfy are left alone.
        `stratus_monitor` comes with stratus: set its password and it can
        read the alerts.
      '';
      type = types.attrsOf (
        types.submodule (
          { name, ... }:
          {
            options = {
              passwordFile = mkOption {
                type = types.nullOr secretPath;
                default = null;
                description = ''
                  Runtime path to a file holding the password, readable by
                  root. For signing in to ntfy's apps and web app; ntfy gets
                  only a hash of it.
                '';
              };

              tokens = mkOption {
                type = types.attrsOf secretPath;
                default = { };
                example = {
                  phone = "/run/secrets/ntfy-bob-phone";
                };
                description = ''
                  Access tokens, by label: runtime paths to files holding
                  each, readable by root, as `tk_` and 29 letters, digits, `-`
                  or `_` (`ntfy token generate`). In ntfy's apps, a token goes
                  in the password field, with no username. One per device, to
                  revoke one without the others.
                '';
              };

              admin = mkOption {
                type = types.bool;
                default = false;
                description = "An ntfy admin: every topic, read and write. `access` doesn't apply.";
              };

              access = mkOption {
                type = types.attrsOf permission;
                default = {
                  ${cfg.topics.alerts} = "read-only";
                };
                defaultText = literalExpression ''{ ''${topics.alerts} = "read-only"; }'';
                example = {
                  alerts = "read-only";
                  "backups*" = "read-write";
                };
                description = ''
                  Topics this account may use, by name or pattern (`*`
                  matches any characters). Nothing else is open to it, nor to
                  anyone not signed in.
                '';
              };
            };
          }
        )
      );
    };
  };
}
