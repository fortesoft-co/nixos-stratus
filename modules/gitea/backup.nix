# Gitea's backup item (services.stratus.backups.items.gitea), backed up
# when backups are on: its folder (repositories, LFS, attachments, …) and
# a consistent copy of its database, made while Gitea runs. The live
# database file is in the folder too, copied as it is; restoring puts the
# consistent copy over it.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.stratus.gitea;
  gitea = config.services.gitea;
  db = gitea.database;
  steps = import ../../lib/backups.nix { inherit lib pkgs; };
  postgresql = config.services.postgresql.package;

  under = dir: p: p == dir || hasPrefix "${dir}/" p;
  # Folders moved out of Gitea's own.
  elsewhere = filter (p: !(under gitea.stateDir p)) (
    [ gitea.repositoryRoot ] ++ optional gitea.lfs.enable gitea.lfs.contentDir
  );

  sqlite = db.type == "sqlite3";
  localPostgres = db.type == "postgres" && db.createDatabase;
in
{
  config = mkIf cfg.enable {
    services.stratus.backups.items.gitea = {
      tier = "critical";
      paths = [ gitea.stateDir ] ++ elsewhere;
      prepare =
        if sqlite then
          steps.sqliteDump db.path "gitea.db"
        else
          optionalString localPostgres (steps.pgDump postgresql db.name);
      restore =
        steps.chownTo "${gitea.user}:${gitea.group}" ([ gitea.stateDir ] ++ elsewhere)
        + (
          if sqlite then
            steps.sqliteRestore db.path "gitea.db"
          else
            optionalString localPostgres (steps.pgRestore postgresql db.name)
        );
      units = [ "gitea.service" ];
    };

    warnings = optional (config.services.stratus.backups.enable && !sqlite && !localPostgres) ''
      services.stratus.backups: Gitea's database (${db.type}, not made by this host) isn't backed up
      here: only Gitea's folders are. Back the database up where it lives.'';
  };
}
