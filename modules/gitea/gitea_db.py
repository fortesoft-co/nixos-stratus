"""Gitea's database, for the stratus gitea module: sqlite3, or postgres through
psql over the local socket. SQL uses ? placeholders either way; for psql the
values are inlined as literals and the SQL goes on stdin, never on a command
line.
"""

import json
import subprocess


class Sqlite:
    def __init__(self, path):
        import sqlite3

        self.db = sqlite3.connect(path)

    def rows(self, sql, params=()):
        return [tuple(r) for r in self.db.execute(sql, params).fetchall()]

    def run(self, statements):
        """[(sql, params), ...] in one transaction."""
        with self.db:
            for sql, params in statements:
                self.db.execute(sql, params)


class Postgres:
    def __init__(self, c):
        self.base = [c["psql"], "-X", "-q", "-A", "-t", "-v", "ON_ERROR_STOP=1",
                     "-h", c["host"], "-p", str(c["port"]), "-U", c["user"], c["name"]]

    @staticmethod
    def lit(v):
        if v is None:
            return "NULL"
        if isinstance(v, bool):
            return "TRUE" if v else "FALSE"
        if isinstance(v, int):
            return str(v)
        return "'" + str(v).replace("'", "''") + "'"

    def fill(self, sql, params):
        parts = sql.split("?")
        if len(parts) != len(params) + 1:
            raise ValueError("placeholder count mismatch: %s" % sql)
        out = parts[0]
        for value, part in zip(params, parts[1:]):
            out += self.lit(value) + part
        return out

    def psql(self, sql):
        return subprocess.run(self.base, input=sql, text=True, capture_output=True,
                              check=True).stdout

    def rows(self, sql, params=()):
        # One JSON array of row objects (columns in order), so values with
        # newlines survive psql's output.
        out = self.psql(
            "SELECT coalesce(json_agg(t), '[]'::json) FROM (%s) t;" % self.fill(sql, params)
        ).strip()
        return [tuple(r.values()) for r in json.loads(out)]

    def run(self, statements):
        body = "".join(self.fill(sql, params) + ";\n" for sql, params in statements)
        self.psql("BEGIN;\n" + body + "COMMIT;\n")


def connect(c):
    return Sqlite(c["path"]) if c["type"] == "sqlite3" else Postgres(c)
