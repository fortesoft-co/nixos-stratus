# Every option of Gitea on stratus, services.stratus.gitea. Gitea's own stay
# on services.gitea.
{
  config,
  lib,
  ...
}:
with lib;
let
  cfg = config.services.stratus.gitea;
  stratus = config.services.stratus;
  firn = config.services.firn;
  gitea = config.services.gitea;
  inherit (import ../../lib/types.nix { inherit lib; }) secretPath;

  rootUrl =
    let
      u = gitea.settings.server.ROOT_URL or "";
    in
    if hasSuffix "/" u then u else "${u}/";
in
{
  options.services.stratus.gitea = {
    enable = mkEnableOption "Gitea, with sign-in through Authentik";

    domain = mkOption {
      type = types.str;
      default = "git.${stratus.domain}";
      defaultText = literalExpression ''"git.''${services.stratus.domain}"'';
      description = "Name Gitea is served under, over HTTPS.";
    };

    public = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Reachable from the internet under the same name, through the tunnel.
        On the LAN it's reached directly either way.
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
        default = cfg.domain;
        defaultText = literalExpression "domain";
        description = ''
          Name in SSH clone URLs. The tunnel doesn't carry SSH, so a public
          Gitea's clones over SSH work on the LAN, where the name is answered
          with this host.
        '';
      };
    };

    sso = {
      enable = mkOption {
        type = types.bool;
        default = firn.authentik.enable;
        defaultText = literalExpression "config.services.firn.authentik.enable";
        description = "Gitea sign-in through an OIDC provider.";
      };

      name = mkOption {
        type = types.strMatching "[A-Za-z0-9_-]+";
        default = "Authentik";
        description = ''
          Login source name. Gitea shows it on the sign-in button and puts it
          in the callback URL, so changing it means re-registering that URL
          with the provider and cuts existing accounts off from the source.
        '';
      };

      callbackUrl = mkOption {
        type = types.str;
        readOnly = true;
        default = "${rootUrl}user/oauth2/${cfg.sso.name}/callback";
        defaultText = literalExpression ''"''${ROOT_URL}user/oauth2/''${name}/callback"'';
        description = "Redirect URI to register with the provider.";
      };

      clientId = mkOption {
        type = types.str;
        default = "gitea";
        description = "OAuth2 client ID.";
      };

      clientSecretFile = mkOption {
        type = types.nullOr secretPath;
        default = if stratus.secrets.generate == true then "${stratus.secrets.dir}/gitea-oidc" else null;
        defaultText = literalExpression ''"''${services.stratus.secrets.dir}/gitea-oidc" with secrets.generate, else null'';
        description = ''
          Runtime path to a file holding the client secret, readable by root.
          Authentik and Gitea both read it; it reaches gitea.service as a
          systemd credential. Made on the host with
          `services.stratus.secrets.generate`; required otherwise.
        '';
      };

      discoveryUrl = mkOption {
        type = types.str;
        default = "${firn.authentik.url}/application/o/gitea/.well-known/openid-configuration";
        defaultText = literalExpression ''"''${services.firn.authentik.url}/application/o/gitea/.well-known/openid-configuration"'';
        example = "https://auth.example.com/application/o/gitea/.well-known/openid-configuration";
        description = ''
          OIDC discovery document. Gitea fetches it once at startup, and the
          URLs in it are where browsers are sent, so both this host and users'
          browsers must reach it.
        '';
      };

      discoveryWait = mkOption {
        type = types.ints.between 0 150;
        default = 60;
        description = ''
          Seconds Gitea's start waits for the discovery document. Gitea does
          not retry it later, so a provider that comes up after Gitea leaves
          sign-in off until Gitea restarts. It counts against the unit's
          start timeout, which nixpkgs sets to 3 minutes.
        '';
      };

      scopes = mkOption {
        type = types.listOf types.str;
        default = [
          "openid"
          "email"
          "profile"
        ];
        description = "Scopes Gitea requests.";
      };

      groupClaimName = mkOption {
        type = types.nullOr types.str;
        default =
          if
            cfg.sso.adminGroup != null || cfg.sso.restrictedGroup != null || cfg.sso.requiredGroup != null
          then
            "groups"
          else
            null;
        defaultText = literalExpression ''"groups" when adminGroup, restrictedGroup or requiredGroup is set, else null'';
        description = "Claim holding the user's groups.";
      };

      requiredGroup = mkOption {
        type = types.nullOr types.str;
        default = "stratus_git_users";
        description = ''
          Only members of this group may sign in through this source:
          checked by Authentik and again by Gitea, so a slip on one side
          doesn't open Gitea to everyone with an account. Invitations may
          give it. null = everyone who can sign in to Authentik.
        '';
      };

      adminGroup = mkOption {
        type = types.nullOr types.str;
        default = "stratus_git_admins";
        description = ''
          Members of this group are Gitea admins: on every sign-in through
          this source Gitea grants or revokes admin to match. They need
          requiredGroup too, to get in. null = manage admins in Gitea.
        '';
      };

      restrictedGroup = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Members of this group become restricted Gitea users.";
      };

      autoRegister = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Create the Gitea account on someone's first sign-in through this
          source, named after their preferred_username. Accounts then only
          come from the provider: Gitea's own sign-up form stays off, and a
          sign-in never attaches to an existing local account (account
          linking off), so a matching email can't take one over. Pair with
          requiredGroup.
        '';
      };

      iconUrl = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Icon on the sign-in button.";
      };

      skipLocalTwoFactor = mkOption {
        type = types.bool;
        default = true;
        description = "Don't ask for Gitea's own 2FA after signing in through this source; the provider handles MFA.";
      };

      appAccess = mkOption {
        type = types.bool;
        default = firn.authentik.enable && cfg.sso.requiredGroup != null;
        defaultText = literalExpression "services.firn.authentik.enable && requiredGroup != null";
        description = ''
          Keep Gitea's accounts in line with who may use it, through
          services.firn.appAccess.gitea: someone who leaves requiredGroup, or
          is disabled, is blocked in Gitea (sign-in, SSH keys, tokens). It
          starts as a dry run, like every app there; set
          services.firn.appAccess.gitea.dryRun = false once its journal reads
          right.
        '';
      };

      passwordSignIn = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Keep Gitea's username/password form and password basic auth. Off,
          local accounts are reachable only through `gitea admin` on the
          host, and git over HTTPS uses access tokens. Moving an existing
          Gitea over: keep it on until people have linked their account
          (Settings → Security → Linked accounts).
        '';
      };
    };
  };
}
