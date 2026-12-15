# Gitea on the stratus foundation: a vhost with a certificate (public or
# LAN-only), sign-in through Authentik, accounts that follow who may use
# it, and git over the system sshd. Everything about Gitea itself stays on
# services.gitea (package, stateDir, lfs, database, …): what is set there
# wins over the defaults here. With services.stratus.stateDir, Gitea's
# folder is gitea/ in it.
{
  config,
  lib,
  ...
}:
with lib;
let
  inherit (import ../../lib/defaults.nix { inherit lib; }) stratusDefault;
  cfg = config.services.stratus.gitea;
  gitea = config.services.gitea;
  stratus = config.services.stratus;
in
{
  imports = [
    ./options.nix
    ./sso.nix
    ./monitoring.nix
    ./backup.nix
  ];

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = stratus.enable;
        message = "services.stratus.gitea needs the foundation: services.stratus.enable, with its domain.";
      }
    ];

    services.gitea = {
      enable = true;
      stateDir = mkIf (stratus.stateDir != null) (stratusDefault "${stratus.stateDir}/gitea");
      settings = {
        server = {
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

    # Gitea's start waits for the disk stratus.stateDir is on.
    systemd.services.gitea.unitConfig.RequiresMountsFor = mkIf (stratus.stateDir != null) [
      gitea.stateDir
    ];

    services.stratus.publicApps = mkIf cfg.public [ "gitea" ];

    # Its own alerts: its failures, its accounts' upkeep, its monitoring.
    services.firn.alerts.units = [ "gitea.service" ];
    services.stratus.ntfy.alerts.routes.gitea = {
      units = [
        "gitea.service"
        "firn-app-access-gitea*"
      ];
      watch = [ "gitea" ];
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
