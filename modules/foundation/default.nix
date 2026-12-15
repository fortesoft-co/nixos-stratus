# The foundation every stratus app stands on: nixos-firn's names,
# certificates, Authentik and MFA, turned on with stratus's defaults. Each
# default sits between firn's own (mkDefault) and yours: anything set under
# services.firn wins.
{
  config,
  lib,
  options,
  ...
}:
with lib;
let
  cfg = config.services.stratus;
  firn = config.services.firn;
  inherit (import ../../lib/defaults.nix { inherit lib; }) stratusDefault;

  shipped = import ../../lib/shipped.nix;

  public = cfg.publicApps != [ ];
  authName = "auth.${cfg.domain}";
  hasTunnel = options.services ? cloudflared && config.services.cloudflared.enable;
in
{
  imports = [
    ./options.nix
    ./secrets.nix
    ./backup.nix
    # Monitoring's, ntfy's and backups' options, so every app can say what
    # it would have watched, where its alerts go and what it backs up;
    # each is its own module.
    ../monitoring/options.nix
    ../ntfy/options.nix
    ../backups/generic/options.nix
  ];

  config = mkIf cfg.enable (mkMerge [
    {
      services.firn.stateDir = stratusDefault cfg.stateDir;

      services.firn.dns = {
        enable = stratusDefault true;
        domain = stratusDefault cfg.domain;
        address = stratusDefault cfg.address;
      };

      services.firn.web.enable = stratusDefault true;

      # Authentik's alerts have a topic of their own: whoever looks after
      # accounts and sign-in may not look after the host, and its logs name
      # people.
      services.stratus.ntfy.alerts.routes.authentik = mkIf firn.authentik.enable {
        units = [
          "authentik*"
          "firn-users*"
          "firn-joining*"
          "firn-member-lists*"
          "firn-authentik-*"
        ];
      };

      services.firn.authentik = {
        enable = stratusDefault true;
        dashboard = {
          domain = stratusDefault authName;
          tls = stratusDefault true;
          publicDomain = stratusDefault (if public then authName else null);
        };
        mfa.enforce = stratusDefault true;

        reservedPrefixes = [ "stratus" ];
        shipped = { inherit (shipped) users; };
      };

      assertions = [
        {
          assertion = firn.web.acme.dnsCredentials != { };
          message = ''
            services.stratus: certificates need your DNS host's API token, for
            the LAN-only names too. With Cloudflare, set
            services.firn.tunnelConfig.cloudflare.dnsTokenFile; with any other
            DNS host lego knows, services.firn.web.acme.dnsProvider and
            .dnsCredentials.'';
        }
        {
          assertion = public -> hasTunnel;
          message = ''
            services.stratus: ${concatStringsSep ", " cfg.publicApps} ${
              if length cfg.publicApps == 1 then "is" else "are"
            } public, which needs a tunnel: set
            services.firn.tunnelConfig.cloudflare.tunnel.accountIdFile and
            .apiTokenFile.'';
        }
      ];
    }
  ]);
}
