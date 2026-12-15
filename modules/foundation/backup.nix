# The foundation's backup items (services.stratus.backups.items), backed
# up when backups are on:
#   stratus    the generated secrets and firn's app-access state
#   authentik  Authentik's database (a dump) and its files
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.stratus;
  firn = config.services.firn;
  ak = firn.authentik;
  steps = import ../../lib/backups.nix { inherit lib pkgs; };

  generating = cfg.secrets.generate == true;
  appAccessDir =
    if firn.stateDir != null then "${firn.stateDir}/app-access" else "/var/lib/firn-app-access";
  ownPaths = optional generating cfg.secrets.dir ++ optional (firn.appAccess != { }) appAccessDir;

  # Left where it is, Authentik's folder is a DynamicUser's: the real one
  # is under /var/lib/private.
  akDir = if ak.stateDir == "/var/lib/authentik" then "/var/lib/private/authentik" else ak.stateDir;
  akDb = config.services.authentik.settings.postgresql.name or "authentik";
  akLocalDb = ak.database.create;
  postgresql = config.services.postgresql.package;
in
{
  config = mkIf cfg.enable {
    services.stratus.backups.items = {
      stratus = mkIf (ownPaths != [ ]) {
        tier = "critical";
        paths = ownPaths;
        # Back in place, the secrets are read again by everything using
        # them: restarting the unit that makes them restarts those.
        restore = optionalString generating ''
          if systemctl is-active --quiet stratus-secrets.service; then
            systemctl restart stratus-secrets.service
          fi
        '';
      };

      authentik = mkIf ak.enable {
        tier = "critical";
        paths = [ akDir ];
        prepare = optionalString akLocalDb (steps.pgDump postgresql akDb);
        # A relocated Authentik runs as its own user; left in /var/lib it's
        # a DynamicUser's, whose files systemd hands back at start.
        restore =
          optionalString (akDir == ak.stateDir) (steps.chownTo "authentik:authentik" [ akDir ])
          + optionalString akLocalDb (steps.pgRestore postgresql akDb);
        # Stopped in this order, started in reverse: the database's
        # migrations run before Authentik is back.
        units = [
          "authentik.service"
          "authentik-worker.service"
          "authentik-migrate.service"
        ];
      };
    };

    warnings = optional (config.services.stratus.backups.enable && ak.enable && !akLocalDb) ''
      services.stratus.backups: Authentik's database isn't local (services.firn.authentik.database.create
      = false), so it isn't backed up here: only Authentik's files are. Back the database up where it lives.'';
  };
}
