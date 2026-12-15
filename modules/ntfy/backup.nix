# ntfy's backup item (services.stratus.backups.items.ntfy), backed up
# when backups are on: its accounts, tokens and access (user.db), copied
# consistently while ntfy runs. Not its message cache or attachments:
# they expire within hours, and coming back would replay old messages.
{
  config,
  lib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.services.stratus.ntfy;
  authFile = config.services.ntfy-sh.settings.auth-file;
  steps = import ../../lib/backups.nix { inherit lib pkgs; };
in
{
  config = mkIf cfg.enable {
    services.stratus.backups.items.ntfy = {
      tier = "critical";
      prepare = steps.sqliteDump authFile "user.db";
      restore = steps.sqliteRestore authFile "user.db";
      units = [ "ntfy-sh.service" ];
    };
  };
}
