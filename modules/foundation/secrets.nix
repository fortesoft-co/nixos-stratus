# Secrets nobody types: made once on the host, kept in a root-only
# directory, never replaced. Only for what firn and the apps use between
# themselves (Authentik's secret key, outpost tokens); passwords people type and other services' API tokens always
# come from you.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.stratus;
  sec = cfg.secrets;
  ak = config.services.firn.authentik;
  inherit (import ../../lib/defaults.nix { inherit lib; }) stratusDefault;

  file = name: "${sec.dir}/${name}";
  generating = cfg.enable && sec.generate == true;

  # A generated secret, used only where firn's option still points at it:
  # a path of yours there wins, and nothing is made for it.
  use = name: value: usedBy: mkIf (value == file name) { ${name}.usedBy = usedBy; };

  active = filterAttrs (_: s: s.usedBy != [ ]) sec.generated;
  dependents = unique (concatMap (s: s.usedBy) (attrValues active));

  make = ''
    dir=${escapeShellArg sec.dir}
    mkdir -p "$dir"
    chown root:root "$dir"
    chmod 0700 "$dir"
    for name in ${escapeShellArgs (attrNames active)}; do
      f="$dir/$name"
      if [ -e "$f" ]; then
        if [ ! -s "$f" ]; then
          echo "$f is empty. stratus never replaces a secret: put its value back, or delete the file to have a new one made." >&2
          exit 1
        fi
        continue
      fi
      # 48 random bytes, 64 characters, no newline.
      tmp=$(mktemp "$dir/.new.XXXXXX")
      head -c 48 /dev/urandom | base64 -w0 | tr '+/' '-_' >"$tmp"
      mv "$tmp" "$f"
      echo "made $f"
    done
  '';
in
{
  options.services.stratus.secrets = {
    generate = mkOption {
      type = types.nullOr types.bool;
      default = null;
      description = ''
        Whether stratus makes the secrets nobody types: Authentik's secret key
        and its outposts' tokens. Made once, in
        `dir`, and never replaced. `false`: you provide each one, as its option
        says. Must be chosen.
      '';
    };

    dir = mkOption {
      type = types.str;
      default =
        if config.services.firn.stateDir != null then
          "${config.services.firn.stateDir}/stratus/secrets"
        else
          "/var/lib/stratus/secrets";
      defaultText = literalExpression ''"''${services.firn.stateDir}/stratus/secrets", or /var/lib/stratus/secrets'';
      description = ''
        Where generated secrets are kept, readable by root only. Back it up
        with the rest of the host's state: a new secret key signs everyone
        out, and new client secrets need the apps restarted.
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

  config = mkIf cfg.enable (mkMerge [
    {
      assertions = [
        {
          assertion = sec.generate != null;
          message = ''
            services.stratus.secrets.generate must be chosen: true for stratus
            to make Authentik's secret key and outpost tokens on the host,
            false to provide each yourself.'';
        }
      ];
    }

    (mkIf generating {
      services.firn.authentik = {
        # Not over an environment file of yours: firn reads that only when
        # `secrets` is empty.
        secrets = mkIf (ak.environmentFile == null) {
          AUTHENTIK_SECRET_KEY = stratusDefault (file "authentik-secret-key");
        };
        outposts.proxy.tokenKeyFile = stratusDefault (file "authentik-proxy-token");
        ldap.tokenKeyFile = stratusDefault (file "authentik-ldap-token");
      };

      services.stratus.secrets.generated = mkMerge [
        (use "authentik-secret-key" (ak.secrets.AUTHENTIK_SECRET_KEY or null) [
          "authentik-secrets.service"
        ])
        (mkIf ak.outposts.proxy.enable (
          use "authentik-proxy-token" ak.outposts.proxy.tokenKeyFile [
            "authentik-secrets.service"
            "authentik-outpost-setup.service"
          ]
        ))
        (mkIf ak.ldap.enable (
          use "authentik-ldap-token" ak.ldap.tokenKeyFile [
            "authentik-secrets.service"
            "authentik-outpost-setup.service"
          ]
        ))
      ];
    })

    (mkIf (generating && active != { }) {
      systemd.services.stratus-secrets = {
        description = "Make the secrets stratus generates, once";
        wantedBy = [ "multi-user.target" ];
        before = dependents;
        requiredBy = dependents;
        unitConfig.RequiresMountsFor = sec.dir;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          UMask = "0077";
        };
        path = [ pkgs.coreutils ];
        script = make;
        # A rebuild that needs a new secret makes it without restarting
        # this unit, which would restart everything that requires it.
        reloadIfChanged = true;
        reload = make;
      };
    })
  ]);
}
