# Every option of the foundation, services.stratus (the apps' are under
# services.stratus.<app>, in their own folders).
{
  config,
  lib,
  ...
}:
with lib;
{
  options.services.stratus = {
    enable = mkEnableOption ''
      the stratus foundation: firn's DNS, web and Authentik with MFA, under one
      domain. No apps: each is turned on by itself'';

    domain = mkOption {
      type = types.str;
      example = "example.com";
      description = ''
        Your domain. Apps are named `<app>.<domain>`, and Authentik
        `auth.<domain>`, on the LAN and, for public apps, from the internet.
      '';
    };

    address = mkOption {
      type = types.str;
      example = "192.168.1.10";
      description = ''
        This host's LAN IPv4 address: what every name here resolves to on the
        LAN.
      '';
    };

    stateDir = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "/srv/stratus";
      description = ''
        One folder for everything stratus keeps, on a disk of your choosing:
        firn's state (authentik/, app-access/), the generated secrets
        (secrets/), and each app's folder (gitea/, …). A reinstalled host
        with the same config and this path finds everything again. The
        parent must be mounted by the host. null = each in its usual place
        under /var/lib.
      '';
    };

    publicApps = mkOption {
      type = types.listOf types.str;
      default = [ ];
      internal = true;
      description = ''
        Apps reachable from the internet, each added by its own module. Any
        makes Authentik's login public too, and needs a tunnel.
      '';
    };

    secrets = {
      generate = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = ''
          Whether stratus makes the secrets nobody types: Authentik's secret key
          and its outposts' tokens. Made once, in `dir`, and never replaced.
          `false`: you provide each one, as its option says. Must be chosen.
        '';
      };

      dir = mkOption {
        type = types.str;
        default =
          if config.services.stratus.stateDir != null then
            "${config.services.stratus.stateDir}/secrets"
          else
            "/var/lib/stratus/secrets";
        defaultText = literalExpression ''if stateDir != null then "''${stateDir}/secrets" else "/var/lib/stratus/secrets"'';
        description = ''
          Where generated secrets are kept, readable by root only. Back it up
          with the rest of the host's state: a new secret key signs everyone
          out.
        '';
      };

      generated = mkOption {
        type = types.attrsOf (
          types.submodule {
            options.usedBy = mkOption {
              type = types.listOf types.str;
              default = [ ];
              internal = true;
              description = "Units that read it, started after it's made.";
            };
          }
        );
        default = { };
        internal = true;
        description = ''
          Secrets to make, by file name under `dir`, each added by the module
          that uses it.
        '';
      };
    };
  };
}
