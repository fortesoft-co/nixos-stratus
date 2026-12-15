# The prepare and restore steps stratus's apps share, for their backup
# items (services.stratus.backups.items): a consistent copy of a database
# into $BACKUP_STAGING while the app runs, and putting it back.
{ lib, pkgs }:
with lib;
let
  sqlite3 = "${pkgs.sqlite}/bin/sqlite3";
  runuser = "${pkgs.util-linux}/bin/runuser";
in
{
  # SQLite's online backup: consistent while the app writes.
  sqliteDump = db: file: ''
    ${sqlite3} -cmd '.timeout 30000' ${escapeShellArg db} ".backup '$BACKUP_STAGING/${file}'"
  '';

  # The copy back in place of the database (the app is stopped), with the
  # owner and mode the live one had; its journal files go, they belong to
  # the replaced database.
  sqliteRestore = db: file: ''
    db=${escapeShellArg db}
    ref="$db"
    [ -e "$ref" ] || ref=$(dirname "$db")
    owner=$(stat -c %u "$ref")
    group=$(stat -c %g "$ref")
    mode=$(stat -c %a "$db" 2>/dev/null || echo 600)
    rm -f "$db-wal" "$db-shm" "$db-journal"
    install -m "$mode" -o "$owner" -g "$group" "$BACKUP_STAGING/${file}" "$db.restoring"
    mv "$db.restoring" "$db"
  '';

  # Restored files belong to the app's user by name: on a rebuilt host the
  # same user can have another number.
  chownTo = owner: paths: ''
    chown -R ${escapeShellArg owner} ${escapeShellArgs paths}
  '';

  # A local PostgreSQL database, dumped by the postgres superuser.
  pgDump = postgresql: name: ''
    ${runuser} -u postgres -- ${postgresql}/bin/pg_dump -Fc ${escapeShellArg name} >"$BACKUP_STAGING/${name}.dump"
  '';

  # The database dropped and made again from the dump, owner included
  # (whatever uses it is stopped).
  pgRestore = postgresql: name: ''
    ${runuser} -u postgres -- ${postgresql}/bin/pg_restore --clean --if-exists --create --exit-on-error \
      -d postgres <"$BACKUP_STAGING/${name}.dump"
  '';
}
