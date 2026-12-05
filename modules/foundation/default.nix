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

  # Accounts and groups stratus ships: names start with stratus_, numbers
  # come from 29500-29999 (firn's are 29000-29499).
  shipped.users.stratus_monitor = {
    id = "470442a4-ca1d-4222-8acf-ab3e79dd2748";
    uidNumber = 29500;
    groups = [ ];
  };

  public = cfg.publicApps != [ ];
  authName = "auth.${cfg.domain}";
  hasTunnel = options.services ? cloudflared && config.services.cloudflared.enable;
in
{
  imports = [ ./secrets.nix ];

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

    publicApps = mkOption {
      type = types.listOf types.str;
      default = [ ];
      internal = true;
      description = ''
        Apps reachable from the internet, each added by its own module. Any
        makes Authentik's login public too, and needs a tunnel.
      '';
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      services.firn.dns = {
        enable = stratusDefault true;
        domain = stratusDefault cfg.domain;
        address = stratusDefault cfg.address;
      };

      services.firn.web.enable = stratusDefault true;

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
