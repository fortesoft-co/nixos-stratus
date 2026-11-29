# Gitea on nixos-firn: a vhost with a certificate (public or LAN-only),
# sign-in through firn's Authentik, accounts that follow the directory, and
# git over the system sshd. Everything about Gitea itself stays on
# services.gitea (package, stateDir, lfs, database, …): what is set there
# wins over the defaults here.
{
  config,
  lib,
  ...
}:
with lib;
let
  cfg = config.services.stratus.gitea;
  gitea = config.services.gitea;
  firn = config.services.firn;
in
{
  imports = [ ./sso.nix ];

  options.services.stratus.gitea = {
    enable = mkEnableOption "Gitea on nixos-firn";

    domain = mkOption {
      type = types.str;
      example = "git.example.com";
      description = "Name Gitea is served under, over HTTPS.";
    };

    public = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Reachable from the internet under the same name
        (services.firn.web.vhosts.<domain>.public).
      '';
    };

    port = mkOption {
      type = types.port;
      default = 3000;
      description = "Loopback port Gitea listens on.";
    };

    ssh = {
      enable = mkOption {
        type = types.bool;
        default = config.services.openssh.enable;
        defaultText = literalExpression "config.services.openssh.enable";
        description = ''
          Git over the host's sshd, with Gitea's user held to its keys: no
          password, forwarding or terminal. Off: Gitea offers no SSH.
        '';
      };

      domain = mkOption {
        type = types.str;
        default = if firn.dns.enable then "gitea.${firn.dns.internalDomain}" else cfg.domain;
        defaultText = literalExpression ''"gitea.''${services.firn.dns.internalDomain}" with firn dns on this host, else domain'';
        description = ''
          Name in SSH clone URLs. An HTTP tunnel doesn't carry SSH, so with
          a public domain this is the LAN's name for the host.
        '';
      };
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = firn.web.enable;
        message = "services.stratus.gitea needs services.firn.web.enable: Gitea listens on loopback only.";
      }
    ];

    services.gitea = {
      enable = true;
      settings = {
        server = {
          DOMAIN = mkDefault cfg.domain;
          ROOT_URL = mkDefault "https://${cfg.domain}/";
          HTTP_ADDR = mkDefault "127.0.0.1";
          HTTP_PORT = cfg.port;
          DISABLE_SSH = mkDefault (!cfg.ssh.enable);
        }
        // optionalAttrs cfg.ssh.enable {
          SSH_DOMAIN = mkDefault cfg.ssh.domain;
          SSH_PORT = mkDefault (head config.services.openssh.ports);
        };
        session.COOKIE_SECURE = mkDefault true;
        # Nothing is visible without signing in, and nobody signs up here
        # (sso.autoRegister allows sign-up through the provider only).
        service = {
          DISABLE_REGISTRATION = mkDefault true;
          REQUIRE_SIGNIN_VIEW = mkDefault true;
          DEFAULT_KEEP_EMAIL_PRIVATE = mkDefault true;
        };
        openid = {
          ENABLE_OPENID_SIGNIN = mkDefault false;
          ENABLE_OPENID_SIGNUP = mkDefault false;
        };
      };
    };

    services.firn.web.vhosts.${cfg.domain} = {
      port = cfg.port;
      public = cfg.public;
      tls = true;
      proxyWebsockets = true;
      # Pushes, LFS objects and release files go straight to Gitea, which
      # checks who is sending and has its own limits.
      rootExtraConfig = ''
        client_max_body_size 0;
        proxy_request_buffering off;
        proxy_read_timeout 10m;
        proxy_send_timeout 10m;
      '';
    };

    # mkAfter: everything after a Match line belongs to it. `Match all` ends
    # the block, so lines from elsewhere that land after it stay global.
    services.openssh.extraConfig = mkIf cfg.ssh.enable (mkAfter ''
      Match User ${gitea.user}
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        AllowTcpForwarding no
        AllowAgentForwarding no
        AllowStreamLocalForwarding no
        PermitTunnel no
        X11Forwarding no
        PermitTTY no
      Match all
    '');
  };
}
