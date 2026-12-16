"""The private backup server's own work, one mode per unit.

`setup SPEC.json`: each client's sign-in password (made when it has none
of its own, root-only, never replaced), its repository's place (a folder,
or a ZFS dataset made when missing, with its quota and reservation), owned
by the REST server's user; then the accounts file the server reads.

`metrics SPEC.json`: per client, when its last snapshot arrived, since
when it's been declared, how much it stores and may store, for the node
exporter's textfile collector.

Pruning and checking the clients' repositories is backup.py's, run as the
REST server's user so what it writes stays readable to the server.
"""

import json
import os
import secrets
import shutil
import subprocess
import sys
import time


def log(msg):
    print(msg, flush=True)


class SetupError(Exception):
    pass


def zfs(*args, check=True):
    r = subprocess.run(["zfs", *args], capture_output=True, text=True)
    if check and r.returncode != 0:
        raise SetupError(f"zfs {' '.join(args)}: {r.stderr.strip()}")
    return r


def password(c):
    path = c["passwordFile"]
    if os.path.isfile(path) and os.path.getsize(path) > 0:
        return open(path).read().strip()
    if not c["generated"]:
        raise SetupError(f"{c['name']}: the password file {path} doesn't exist or is empty")
    if os.path.exists(path):
        raise SetupError(f"{c['name']}: {path} is empty. A password is never replaced: put it back, or delete the file to make a new one (the client then needs it).")
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    pw = secrets.token_urlsafe(32)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o400)
    with os.fdopen(fd, "w") as f:
        f.write(pw + "\n")
    log(f"{c['name']}: made its password, in {path}: give it to the client")
    return pw


def place(spec, c):
    """The client's repository folder: its dataset made, mounted and
    limited when it has one; owned by the server's user either way."""
    path = c["dir"]
    ds = c["dataset"]
    if ds:
        if zfs("list", "-H", "-o", "name", ds, check=False).returncode != 0:
            parent = ds.rsplit("/", 1)[0]
            if "/" not in ds or zfs("list", "-H", "-o", "name", parent, check=False).returncode != 0:
                raise SetupError(f"{c['name']}: no dataset {ds}, and no parent dataset {parent} to make it in")
            zfs("create", "-o", f"mountpoint={path}", ds)
            log(f"{c['name']}: made the dataset {ds}, mounted at {path}")
        where = zfs("get", "-H", "-o", "value", "mountpoint", ds).stdout.strip()
        if where != path:
            raise SetupError(
                f"{c['name']}: the dataset {ds} is mounted at {where}, not {path}; it's never moved:"
                f" zfs set mountpoint={path} {ds}, or name another dataset"
            )
        # Of the live data: snapshots holding what the server pruned don't
        # count against the client.
        zfs("set", f"refquota={c['quota'] or 'none'}", ds)
        zfs("set", f"refreservation={c['reservation'] or 'none'}", ds)
        if zfs("get", "-H", "-o", "value", "mounted", ds).stdout.strip() != "yes":
            zfs("mount", ds)
    else:
        os.makedirs(path, exist_ok=True)
    shutil.chown(path, spec["user"], spec["group"])
    os.chmod(path, 0o700)


def setup(spec):
    os.makedirs(spec["dataDir"], exist_ok=True)
    lines, failed = [], []
    for c in spec["clients"].values():
        try:
            pw = password(c)
            place(spec, c)
            r = subprocess.run([spec["htpasswd"], "-niB", c["name"]], input=pw, capture_output=True, text=True)
            if r.returncode != 0:
                raise SetupError(f"{c['name']}: htpasswd failed: {r.stderr.strip()}")
            lines.append(r.stdout.strip())
        except SetupError as e:
            print(str(e), file=sys.stderr, flush=True)
            failed.append(c["name"])
    # Readable by the server alone; a client whose setup failed can't
    # sign in, the others can.
    out = spec["accounts"]
    with open(out + ".tmp", "w") as f:
        f.write("".join(l + "\n" for l in lines))
    shutil.chown(out + ".tmp", spec["user"], spec["group"])
    os.chmod(out + ".tmp", 0o400)
    os.rename(out + ".tmp", out)
    log(f"{len(lines)} clients can sign in")
    if failed:
        print(f"not ready: {', '.join(failed)}", file=sys.stderr, flush=True)
        sys.exit(1)


def last_snapshot(path):
    """When the newest snapshot arrived: its file's time, no password
    needed."""
    snaps = os.path.join(path, "snapshots")
    try:
        times = [e.stat().st_mtime for e in os.scandir(snaps) if e.is_file()]
    except OSError:
        return None
    return max(times) if times else None


def mount_of(path):
    path = os.path.realpath(path)
    while not os.path.exists(path):
        path = os.path.dirname(path)
    while not os.path.ismount(path):
        path = os.path.dirname(path)
    return path


def used(c):
    if c["dataset"]:
        r = zfs("get", "-H", "-p", "-o", "value", "referenced,refquota", c["dataset"], check=False)
        if r.returncode == 0:
            u, q = r.stdout.split()
            return int(u), (int(q) or None)
    total = 0
    for root, _, files in os.walk(c["dir"]):
        for f in files:
            try:
                total += os.lstat(os.path.join(root, f)).st_size
            except OSError:
                pass
    return total, None


def metrics(spec):
    mdir = spec["metricsDir"]
    os.makedirs(mdir, exist_ok=True)
    state_path = os.path.join(spec["stateDir"], "metrics.json")
    try:
        with open(state_path) as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = {}
    now = time.time()
    keep = set()
    for c in spec["clients"].values():
        n = c["name"]
        first = state.setdefault(n, {}).setdefault("firstSeen", now)
        size, quota = used(c)
        labels = f'client="{n}"'
        values = [
            ("stratus_backup_server_last_snapshot_timestamp_seconds", "When the client's newest snapshot arrived.", last_snapshot(c["dir"])),
            ("stratus_backup_server_declared_timestamp_seconds", "Since when the client has been declared.", first),
            ("stratus_backup_server_stale_after_seconds", "How long without a new snapshot before the client is silent.", c["staleAfter"]),
            ("stratus_backup_server_used_bytes", "The client's live data (its dataset's snapshots aside).", size),
            ("stratus_backup_server_quota_bytes", "Most the client may store.", quota),
        ]
        lines = []
        for name, help_, value in values:
            lines += [f"# HELP {name} {help_}", f"# TYPE {name} gauge"]
            if value is not None:
                lines.append(f"{name}{{{labels}}} {value}")
        # Which disk it's on, for the disk's free space (with a quota, the
        # dataset's own).
        lines += ["# HELP stratus_backup_storage_info The mount point holding the client's repository.",
                  "# TYPE stratus_backup_storage_info gauge",
                  f'stratus_backup_storage_info{{{labels},mountpoint="{mount_of(c["dir"])}"}} 1']
        fname = f"stratus-backup-server-{n}.prom"
        keep.add(fname)
        out = os.path.join(mdir, fname)
        with open(out + ".tmp", "w") as f:
            f.write("\n".join(lines) + "\n")
        os.chmod(out + ".tmp", 0o644)
        os.rename(out + ".tmp", out)
    for f in os.listdir(mdir):
        if f.startswith("stratus-backup-server-") and f.endswith(".prom") and f not in keep:
            os.unlink(os.path.join(mdir, f))
    for n in list(state):
        if n not in spec["clients"]:
            del state[n]
    with open(state_path + ".tmp", "w") as f:
        json.dump(state, f)
    os.rename(state_path + ".tmp", state_path)


def main():
    if len(sys.argv) != 3 or sys.argv[1] not in ("setup", "metrics"):
        print("usage: server.py setup|metrics SPEC.json", file=sys.stderr)
        sys.exit(2)
    with open(sys.argv[2]) as f:
        spec = json.load(f)
    try:
        if sys.argv[1] == "setup":
            setup(spec)
        else:
            metrics(spec)
    except SetupError as e:
        print(str(e), file=sys.stderr, flush=True)
        sys.exit(1)


main()
