"""Backups with restic, one mode per unit.

`init REPO.json`: make sure the repository exists and opens.
Nothing is touched unless the repository's disk is mounted; a missing
repository is created only in an empty or new folder; a password is made
for it (once, never replaced) when it has none of its own; the recovery
secret is added as a second key.

`item ITEM.json`: run the item's prepare step into its staging folder,
back it up to each of its repositories, and record the results. A failure
at one repository doesn't stop the others; the item fails if any did.

`prune REPO.json`: forget snapshots outside the retention (a restore's
safety snapshots by their own), and prune.

`copy REPO.json`: copy the scheduled snapshots of the repository's tiers
from the local repository it copies.

`check REPO.json`: check the repository, reading a share of its data.

`restore ALL.json ARGS`: stratus-restore. Restores a snapshot into a
working folder, shows what would change, asks, takes a safety backup of
what's there (tagged pre-restore), stops the item's units, swaps the data
in, runs the item's restore step, and starts the units again. With
--path or --target, files go into a folder instead and nothing live is
touched.
"""

import base64
import contextlib
import fcntl
import fnmatch
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time


def log(msg):
    print(msg, flush=True)


def fail(msg):
    print(msg, file=sys.stderr, flush=True)
    sys.exit(1)


class DestError(Exception):
    pass


BARE_MOUNT = (" (a repository written under a bare mount point ends up hidden, or mixed"
              " into the real one when the disk mounts)")


def mounted(d):
    """The repository's disk is mounted, or it lives on the root filesystem;
    on ZFS, its dataset is mounted and holds it."""
    mp = d["mountPoint"]
    if mp and not os.path.ismount(mp):
        raise DestError(f"{d['name']}: {mp} isn't mounted, so {d['repository']} isn't touched" + BARE_MOUNT)
    ds = d.get("zfsDataset")
    if ds:
        r = subprocess.run(["zfs", "get", "-H", "-p", "-o", "value", "mounted,mountpoint", ds],
                           capture_output=True, text=True)
        if r.returncode != 0:
            raise DestError(f"{d['name']}: no ZFS dataset {ds}: {r.stderr.strip()}")
        is_mounted, where = r.stdout.split("\n")[:2]
        # A legacy dataset is mounted wherever mount(8) put it.
        at = mounts_of(ds) if where == "legacy" else [where]
        if is_mounted != "yes" or not at:
            raise DestError(f"{d['name']}: the dataset {ds} isn't mounted, so {d['repository']} isn't touched" + BARE_MOUNT)
        if not any(under(d["repository"], a) for a in at):
            raise DestError(f"{d['name']}: {d['repository']} isn't in the dataset {ds} (mounted at {', '.join(at)})")


def mounts_of(dataset):
    """Where a ZFS dataset is mounted, as the kernel has it."""
    at = []
    with open("/proc/self/mounts") as f:
        for line in f:
            source, target, fstype = line.split(" ")[:3]
            if fstype == "zfs" and unescape(source) == dataset:
                at.append(unescape(target))
    return at


def unescape(field):
    """A field of /proc/self/mounts: spaces and the like are octal escapes."""
    return re.sub(r"\\([0-7]{3})", lambda m: chr(int(m.group(1), 8)), field)


def under(path, top):
    return top == "/" or path == top or path.startswith(top.rstrip("/") + "/")


# restic's exit codes (0.17 on): no repository there; wrong password.
NO_REPOSITORY = 10
WRONG_PASSWORD = 12


def exists(spec, d):
    if d["local"]:
        return os.path.isfile(os.path.join(d["repository"], "config"))
    # Asked before the repository has a password, restic still says which:
    # "no repository" or "wrong password" (there is one).
    with tempfile.NamedTemporaryFile("w", dir=spec["stateDir"], prefix=".probe.") as probe:
        password = None
        if not os.path.isfile(d["passwordFile"]):
            probe.write("probe")
            probe.flush()
            password = probe.name
        r = restic(spec, d, "cat", "config", password=password, capture=True, check=False)
    if r.returncode == 0 or (password and r.returncode == WRONG_PASSWORD):
        return True
    if r.returncode == NO_REPOSITORY:
        return False
    raise DestError(f"{d['name']}: {d['repository']} can't be reached: {r.stderr.strip()}")


def credentials(d):
    """The repository's environment file: KEY=value lines, for it alone."""
    env = {}
    path = d.get("environmentFile")
    if not path:
        return env
    try:
        with open(path) as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                key, value = line.split("=", 1)
                value = value.strip()
                if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
                    value = value[1:-1]
                env[key.strip().removeprefix("export ").strip()] = value
    except OSError as e:
        raise DestError(f"{d['name']}: its environment file {path} can't be read: {e.strerror}")
    return env


def ssh_options(d):
    """restic's -o options for a repository reached over SSH: its own key and
    host keys, nothing of root's SSH setup, never a question asked."""
    s = d.get("ssh")
    if not s:
        return []
    if not os.access(s["keyFile"], os.R_OK):
        raise DestError(f"{d['name']}: its SSH key {s['keyFile']} can't be read")
    args = " ".join([
        "-F /dev/null",
        f"-i {s['keyFile']}",
        "-o IdentitiesOnly=yes",
        "-o IdentityAgent=none",
        f"-o UserKnownHostsFile={s['knownHosts']}",
        "-o GlobalKnownHostsFile=/dev/null",
        "-o StrictHostKeyChecking=yes",
        "-o BatchMode=yes",
        "-o ServerAliveInterval=60",
    ])
    if s.get("rcloneServe"):
        # The server's forced command runs rclone serve restic; what we ask
        # to run is ignored.
        return ["-o", f"rclone.program=ssh {args} {s['rcloneServe']} forced-command"]
    return ["-o", f"sftp.args={args}"]


def restic(spec, d, *args, password=None, capture=False, check=True, input=None, wrap=()):
    env = dict(os.environ)
    env.update(credentials(d))
    env["RESTIC_REPOSITORY"] = d["repository"]
    env["RESTIC_PASSWORD_FILE"] = password or d["passwordFile"]
    env["RESTIC_CACHE_DIR"] = spec["cacheDir"]
    cmd = [*wrap, spec["restic"], "--retry-lock", "2h", *ssh_options(d)]
    if d.get("limitUpload"):
        cmd += ["--limit-upload", str(d["limitUpload"])]
    cmd += args
    r = subprocess.run(cmd, env=env, text=True, capture_output=capture or input is not None, input=input)
    if check and r.returncode != 0:
        detail = (r.stderr or "").strip() if capture else ""
        raise DestError(f"{d['name']}: restic {args[0]} failed ({r.returncode}){': ' + detail if detail else ''}")
    return r


def make_password(path):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    os.chmod(os.path.dirname(path), 0o700)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".new.")
    with os.fdopen(fd, "w") as f:
        # 48 random bytes, 64 characters, no newline.
        f.write(base64.urlsafe_b64encode(os.urandom(48)).decode())
    os.chmod(tmp, 0o600)
    os.rename(tmp, path)
    log(f"made {path}")


def init(spec, d):
    mounted(d)
    repo, pw = d["repository"], d["passwordFile"]
    if os.path.exists(pw) and os.path.getsize(pw) == 0:
        raise DestError(f"{d['name']}: {pw} is empty. A password is never replaced: put it back, or open the repository with the recovery secret and add a new key.")
    if not exists(spec, d):
        if d["local"] and os.path.isdir(repo) and os.listdir(repo):
            raise DestError(
                f"{d['name']}: {repo} has files but no restic repository in it; nothing is created there"
            )
        if not os.path.exists(pw):
            if not d["generated"]:
                raise DestError(f"{d['name']}: the password file {pw} doesn't exist")
            make_password(pw)
        args = ["init", "--repository-version", "2"]
        src = d["from"]
        if src:
            # The same chunking as the repository it copies, so copied data
            # deduplicates as it did there.
            mounted(src)
            args += ["--from-repo", src["repository"], "--from-password-file", src["passwordFile"],
                     "--copy-chunker-params"]
        if d["local"]:
            os.makedirs(repo, mode=0o700, exist_ok=True)
        restic(spec, d, *args, capture=True)
        log(f"{d['name']}: created {repo}" + (f", chunked like {src['name']}" if src else ""))
    elif not os.path.exists(pw) and d["generated"] and d["recoveryKeyFile"]:
        # A host rebuilt from its config: the repository survived, its
        # password didn't. The recovery secret opens it and adds a new one.
        rk = d["recoveryKeyFile"]
        if not os.path.isfile(rk):
            raise DestError(f"{d['name']}: {pw} is gone and the recovery secret {rk} doesn't exist")
        tmp = pw + ".new"
        try:
            make_password(tmp)
            r = restic(spec, d, "key", "add", "--new-password-file", tmp, password=rk, capture=True, check=False)
            if r.returncode != 0:
                raise DestError(f"{d['name']}: {pw} is gone, and the recovery secret doesn't open {repo}: {r.stderr.strip()}")
            os.rename(tmp, pw)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
        log(f"{d['name']}: {pw} was gone; a new password was made and added with the recovery secret")
    elif not os.path.exists(pw):
        raise DestError(
            f"{d['name']}: {repo} exists but its password file {pw} is gone. A new one is never made"
            " for an existing repository: open it with the recovery secret and add a key"
            f" (restic -r {repo} key add --new-password-file {pw})."
        )
    restic(spec, d, "cat", "config", capture=True)

    rk = d["recoveryKeyFile"]
    if rk:
        if not os.path.isfile(rk):
            raise DestError(f"{d['name']}: the recovery secret {rk} doesn't exist")
        opens = restic(spec, d, "cat", "config", password=rk, capture=True, check=False).returncode == 0
        if not opens:
            restic(spec, d, "key", "add", "--new-password-file", rk, capture=True)
            log(f"{d['name']}: recovery key added")


def walk_included(item):
    """Files under the item's paths matching its include patterns."""
    pats = [p.lower() for p in item["include"]]
    for top in item["paths"]:
        if os.path.isfile(top):
            candidates = [(top, os.path.basename(top))]
        else:
            candidates = []
            for root, dirs, files in os.walk(top):
                dirs.sort()
                for f in sorted(files):
                    full = os.path.join(root, f)
                    candidates.append((full, os.path.relpath(full, top)))
        for full, rel in candidates:
            name = os.path.basename(full).lower()
            if any(fnmatch.fnmatch(name, p) or fnmatch.fnmatch(rel.lower(), p) for p in pats):
                yield full


def item_args(item, staging, filelist, kind):
    args = ["backup", "--json", "--tag", f"item:{item['name']}", "--tag", f"tier:{item['tier']}", "--tag", kind]
    for p in item["exclude"]:
        args += ["--exclude", p]
    for p in item["excludeIfPresent"]:
        args += ["--exclude-if-present", p]
    if item["maxFileSize"]:
        args += ["--exclude-larger-than", item["maxFileSize"]]
    if filelist is not None:
        args += ["--files-from-verbatim", filelist]
    else:
        args += item["paths"]
    if item["prepare"]:
        args.append(staging)
    return args


def usable(spec, d):
    mounted(d)
    if not exists(spec, d):
        raise DestError(f"{d['name']}: no repository at {d['repository']} (see stratus-backups-init-{d['name']}.service)")
    if not os.path.isfile(d["passwordFile"]):
        raise DestError(f"{d['name']}: the password file {d['passwordFile']} doesn't exist")


def backup_to(spec, item, d, args, wrap=()):
    usable(spec, d)
    start = time.time()
    r = restic(spec, d, *args, capture=True, check=False, wrap=wrap)
    summary = {}
    for line in r.stdout.splitlines():
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        if msg.get("message_type") == "summary":
            summary = msg
        elif msg.get("message_type") == "error":
            print(f"{d['name']}: {msg.get('error', {}).get('message', line)} ({msg.get('item', '')})", file=sys.stderr)
    if r.stderr.strip():
        print(r.stderr.strip(), file=sys.stderr)
    if r.returncode != 0:
        what = "some files couldn't be read" if r.returncode == 3 else f"restic exited {r.returncode}"
        raise DestError(f"{d['name']}: backup failed: {what}")
    log(
        f"{d['name']}: snapshot {summary.get('snapshot_id', '?')[:8]}, "
        f"{summary.get('files_new', 0)} new and {summary.get('files_changed', 0)} changed files, "
        f"{summary.get('data_added', 0)} bytes added, {time.time() - start:.0f}s"
    )
    return summary, time.time() - start


def write_inventory(spec, item, d, snapshot_id):
    """A listing of the snapshot's files, kept as a snapshot of its own
    tagged critical: it reaches the repositories the item doesn't."""
    out = restic(spec, d, "ls", "--json", snapshot_id, capture=True).stdout
    lines = [json.dumps({"item": item["name"], "snapshot": snapshot_id, "host": os.uname().nodename,
                         "time": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())})]
    files = 0
    for line in out.splitlines():
        try:
            node = json.loads(line)
        except ValueError:
            continue
        if node.get("struct_type") == "node" and node.get("type") == "file":
            lines.append(json.dumps({"path": node["path"], "size": node.get("size", 0), "mtime": node.get("mtime")}))
            files += 1
    restic(spec, d, "backup", "--stdin", "--stdin-filename", f"{item['name']}.inventory.jsonl",
           "--tag", f"inventory:{item['name']}", "--tag", "tier:critical", "--tag", "scheduled",
           input="\n".join(lines) + "\n")
    log(f"{d['name']}: inventory of {files} files kept")


class PrepareFailed(Exception):
    pass


@contextlib.contextmanager
def item_lock(spec, name, holder):
    """One run per item at a time: a backup and a restore of the same item
    (or two restores) wait for each other, so they never share the staging
    folder, start each other's units, or read data halfway swapped in."""
    folder = os.path.join(spec["stateDir"], "locks")
    os.makedirs(folder, mode=0o700, exist_ok=True)
    with open(os.path.join(folder, f"{name}.lock"), "a+") as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            f.seek(0)
            log(f"{name}: waiting for {f.read().strip() or 'another run'} to finish")
            fcntl.flock(f, fcntl.LOCK_EX)
        f.seek(0)
        f.truncate()
        f.write(holder)
        f.flush()
        try:
            yield
        finally:
            f.seek(0)
            f.truncate()
            f.flush()


def stop_units(units):
    stopped = []
    for unit in units:
        if subprocess.run(["systemctl", "is-active", "--quiet", unit]).returncode == 0:
            subprocess.run(["systemctl", "stop", unit], check=True)
            stopped.append(unit)
    return stopped


def start_units(units):
    for unit in reversed(units):
        subprocess.run(["systemctl", "start", unit])


class ZfsSnapshot:
    """The item's paths as of one moment: every ZFS dataset holding or
    mounted under them snapshotted at once, and a wrapper that runs a
    command in a mount namespace of its own where the paths show the
    snapshot (same paths, so restic records them as usual)."""

    def __init__(self, spec, item):
        self.item = item
        self.name = f"stratus-backup-{item['name']}"
        self.dir = os.path.join(spec["stateDir"], "zfs", item["name"])
        self.datasets = []
        self.wrap = ()

    def __enter__(self):
        out = subprocess.run(["findmnt", "-J", "-l", "-o", "TARGET,SOURCE,FSTYPE"],
                             capture_output=True, text=True, check=True).stdout
        mounts = json.loads(out)["filesystems"]
        zfs = [m for m in mounts if m["fstype"] == "zfs"]
        script = ["set -eu"]
        ops = []  # (target, how): mounted shallow to deep
        for path in self.item["paths"]:
            # The deepest mount holding it; of several on one place, the
            # last (the one seen).
            holder = max((m for m in mounts if under(path, m["target"])),
                         key=lambda m: (len(m["target"]), mounts.index(m)))
            if holder["fstype"] != "zfs":
                raise PrepareFailed(f"{self.item['name']}: {path} isn't on ZFS ({holder['fstype']} at {holder['target']}), so it can't be snapshotted")
            other = [m for m in mounts if m["target"] != path and under(m["target"], path) and m["fstype"] != "zfs"]
            if other:
                raise PrepareFailed(f"{self.item['name']}: {other[0]['target']} ({other[0]['fstype']}) is mounted under {path} and isn't ZFS: it can't be in the snapshot")
            ops.append((path, holder))
            ops += [(m["target"], m) for m in zfs if m["target"] != path and under(m["target"], path)]
        self.datasets = sorted({m["source"] for _, m in ops})
        try:
            self.take(ops, script)
        except BaseException:
            self.__exit__()
            raise
        return self

    def take(self, ops, script):
        # Left over from a run that was killed.
        self.destroy()
        # One command: the snapshots are taken together, in one transaction.
        r = subprocess.run(["zfs", "snapshot", *(f"{ds}@{self.name}" for ds in self.datasets)],
                           capture_output=True, text=True)
        if r.returncode != 0:
            raise PrepareFailed(f"{self.item['name']}: the ZFS snapshot failed: {r.stderr.strip()}")
        os.makedirs(self.dir, mode=0o700, exist_ok=True)
        seen = set()
        for target, m in sorted(ops, key=lambda o: o[0].count("/")):
            if target in seen:
                continue
            seen.add(target)
            # The snapshot in an empty folder aside (ZFS mounts only on
            # those), then its part at the path over the path.
            snap = shlex.quote(f"{m['source']}@{self.name}")
            aside = os.path.join(self.dir, str(len(seen)))
            os.makedirs(aside, exist_ok=True)
            part = os.path.normpath(os.path.join(aside, os.path.relpath(target, m["target"])))
            script.append(f"mount -t zfs -o ro {snap} {shlex.quote(aside)}")
            script.append(f"mount --bind {shlex.quote(part)} {shlex.quote(target)}")
        script.append('exec "$@"')
        self.wrap = ("unshare", "--mount", "--propagation", "private", "--", "/bin/sh", "-c", "\n".join(script), "sh")
        log(f"{self.item['name']}: backing up from the ZFS snapshot {', '.join(f'{ds}@{self.name}' for ds in self.datasets)}")

    def destroy(self):
        for ds in self.datasets:
            snap = f"{ds}@{self.name}"
            if subprocess.run(["zfs", "list", "-H", "-t", "snapshot", snap], capture_output=True).returncode == 0:
                subprocess.run(["zfs", "destroy", snap], check=True)

    def __exit__(self, *exc):
        self.destroy()
        shutil.rmtree(self.dir, ignore_errors=True)


def backup_item(spec, item, repos, kind):
    """Back the item up to repos; {repository: (ok, summary, duration)}.

    kind tags the snapshots: "scheduled" for the job's, "pre-restore" for
    the safety backup a restore takes first."""
    staging = os.path.join(spec["stateDir"], "staging", item["name"])
    results, stopped = {}, []
    try:
        if item["prepare"]:
            shutil.rmtree(staging, ignore_errors=True)
            os.makedirs(staging, mode=0o700)
            r = subprocess.run([item["prepare"]], env={**os.environ, "BACKUP_STAGING": staging}, cwd=staging)
            if r.returncode != 0:
                raise PrepareFailed(f"{item['name']}: prepare failed ({r.returncode}); nothing backed up")

        filelist = None
        if item["include"]:
            files = list(walk_included(item))
            if not files and not item["prepare"]:
                log(f"{item['name']}: no file matches {item['include']}; nothing to back up")
                return {d["name"]: (True, {}, 0) for d in repos}
            fd, filelist = tempfile.mkstemp(prefix="files.", dir=spec["stateDir"])
            with os.fdopen(fd, "w") as f:
                f.write("".join(p + "\n" for p in files))

        stopped = stop_units(item["stopUnits"])
        args = item_args(item, staging, filelist, kind)
        with ZfsSnapshot(spec, item) if item["zfsSnapshot"] else contextlib.nullcontext() as snap:
            wrap = ()
            if snap:
                # The snapshot is taken: the units can run again.
                start_units(stopped)
                stopped = []
                wrap = snap.wrap
            for d in repos:
                try:
                    summary, duration = backup_to(spec, item, d, args, wrap)
                    if item["inventory"] and kind == "scheduled":
                        write_inventory(spec, item, d, summary["snapshot_id"])
                    results[d["name"]] = (True, summary, duration)
                except DestError as e:
                    print(str(e), file=sys.stderr, flush=True)
                    results[d["name"]] = (False, {}, 0)
        if filelist:
            os.unlink(filelist)
    finally:
        start_units(stopped)
    return results


UNITS = {"y": 365 * 86400, "m": 30 * 86400, "w": 7 * 86400, "d": 86400, "h": 3600}


def seconds(duration):
    """90d, 1y6m, 36h: as systemd-free arithmetic (a month is 30 days)."""
    total, num = 0, ""
    for c in duration:
        if c.isdigit():
            num += c
        else:
            total += int(num) * UNITS[c]
            num = ""
    return total


def size_bytes(size):
    """50M, 2G, 500: bytes, by 1024s."""
    mult = {"k": 1, "m": 2, "g": 3, "t": 4}.get(size[-1].lower())
    return int(size[:-1]) * 1024 ** mult if mult else int(size)


def load_state(path):
    try:
        with open(path) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def save_state(path, state):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    with open(path + ".tmp", "w") as f:
        json.dump(state, f)
    os.rename(path + ".tmp", path)


def write_prom(spec, filename, metrics):
    """metrics: [(name, help, [(labels, value)])], written atomically into
    metricsDir for the node exporter's textfile collector."""
    mdir = spec["metricsDir"]
    if not mdir:
        return
    os.makedirs(mdir, exist_ok=True)
    lines = []
    for name, help_, samples in metrics:
        lines += [f"# HELP {name} {help_}", f"# TYPE {name} gauge"]
        for labels, value in samples:
            if value is None:
                continue
            value = int(value) if isinstance(value, bool) else value
            text = ",".join(f'{k}="{v}"' for k, v in labels.items())
            lines.append(f"{name}{{{text}}} {value}")
    out = os.path.join(mdir, filename)
    with open(out + ".tmp", "w") as f:
        f.write("\n".join(lines) + "\n")
    # Read by the metrics collector, which runs as its own user.
    os.chmod(out + ".tmp", 0o644)
    os.rename(out + ".tmp", out)


def item_state_file(spec, name):
    return os.path.join(spec["stateDir"], "items", f"{name}.json")


def write_item_prom(spec, item, state):
    labels = lambda r: {"item": item["name"], "tier": item["tier"], "repository": r}
    per_repo = lambda key: [(labels(r), s.get(key)) for r, s in sorted(state.items())]
    write_prom(spec, f"backup-{item['name']}.prom", [
        ("stratus_backup_last_success_timestamp_seconds", "When the item last backed up to the repository.", per_repo("lastSuccess")),
        ("stratus_backup_last_run_timestamp_seconds", "When the item last ran for the repository.", per_repo("lastRun")),
        ("stratus_backup_last_run_success", "Whether the last run worked (1) or not (0).", per_repo("ok")),
        ("stratus_backup_duration_seconds", "How long the last successful backup took.", per_repo("duration")),
        ("stratus_backup_data_added_bytes", "Data the last successful backup added to the repository.", per_repo("dataAdded")),
        ("stratus_backup_declared_timestamp_seconds", "Since when the item has been backed up to the repository.", per_repo("firstSeen")),
        ("stratus_backup_stale_after_seconds", "How old its last backup may get before it's stale.",
         [({"item": item["name"], "tier": item["tier"]}, seconds(item["staleAfter"]))]),
    ])


def item_state(spec, item):
    """The item's state per repository, each with the time it was first
    declared, and none for repositories it no longer goes to."""
    path = item_state_file(spec, item["name"])
    state = load_state(path)
    now = time.time()
    for d in item["repos"]:
        state.setdefault(d["name"], {}).setdefault("firstSeen", now)
    for rname in list(state):
        if rname not in item["repositories"]:
            del state[rname]
    return path, state


def write_metrics(spec, item, results):
    path, state = item_state(spec, item)
    now = time.time()
    for rname, (ok, summary, duration) in results.items():
        s = state.setdefault(rname, {})
        s["lastRun"] = now
        s["ok"] = ok
        if ok:
            s["lastSuccess"] = now
            s["duration"] = duration
            s["dataAdded"] = summary.get("data_added", 0)
    save_state(path, state)
    write_item_prom(spec, item, state)


def repo_state_file(spec, name):
    return os.path.join(spec["stateDir"], "repos", f"{name}.json")


def measure(spec, d):
    """The repository's size, recorded: a local one's files, a remote one
    by restic (the data its snapshots use)."""
    try:
        mounted(d)
        if d["local"]:
            total = 0
            for root, _, files in os.walk(d["repository"]):
                for f in files:
                    with contextlib.suppress(OSError):
                        total += os.lstat(os.path.join(root, f)).st_size
        else:
            out = restic(spec, d, "stats", "--mode", "raw-data", "--json", capture=True).stdout
            total = json.loads(out)["total_size"]
    except (DestError, ValueError, KeyError) as e:
        print(f"{d['name']}: size not measured: {e}", file=sys.stderr, flush=True)
        return
    path = repo_state_file(spec, d["name"])
    state = load_state(path)
    state.update({"size": total, "measured": time.time()})
    save_state(path, state)
    write_repo_prom(spec, d, state)


def mount_of(path):
    """The mount point holding path (or what of it exists)."""
    path = os.path.realpath(path)
    while not os.path.exists(path):
        path = os.path.dirname(path)
    while not os.path.ismount(path):
        path = os.path.dirname(path)
    return path


def disk_of(d):
    """The mount point of a local repository's disk. The one it's expected
    at while that isn't mounted (a deploy mounting it again): never the
    disk underneath, whose free space isn't the repository's."""
    mp = d["mountPoint"]
    return mp if mp and not os.path.ismount(mp) else mount_of(d["repository"])


def write_repo_prom(spec, d, state):
    labels = {"repository": d["name"]}
    write_prom(spec, f"backups-repo-{d['name']}.prom", [
        ("stratus_backup_repository_size_bytes", "The repository's size, when last measured.", [(labels, state.get("size"))]),
        ("stratus_backup_repository_budget_bytes", "The size the repository should stay under.",
         [(labels, size_bytes(d["budget"]) if d.get("budget") else None)]),
        # Which disk it's on, for the disk's free space.
        ("stratus_backup_storage_info", "The mount point holding the repository.",
         [({**labels, "mountpoint": disk_of(d)}, 1)] if d["local"] else []),
    ])


def all_metrics(spec):
    """Every metric file written again from the recorded state, and those
    of items and repositories no longer declared removed."""
    keep = set()
    for item in spec["items"].values():
        path, state = item_state(spec, item)
        save_state(path, state)
        write_item_prom(spec, item, state)
        keep.add(f"backup-{item['name']}.prom")
    for d in spec["repositories"].values():
        state = load_state(repo_state_file(spec, d["name"]))
        write_repo_prom(spec, d, state)
        keep.add(f"backups-repo-{d['name']}.prom")
        if d["from"]:
            path = os.path.join(spec["stateDir"], "copies", f"{d['name']}.json")
            cstate = load_state(path)
            cstate.setdefault("firstSeen", time.time())
            save_state(path, cstate)
            write_copy_prom(spec, d, cstate)
            keep.add(f"backups-copy-{d['name']}.prom")
    mdir = spec["metricsDir"]
    if mdir and os.path.isdir(mdir):
        for f in os.listdir(mdir):
            if (f.startswith("backup-") or f.startswith("backups-")) and f.endswith(".prom") and f not in keep:
                os.unlink(os.path.join(mdir, f))
    log(f"metrics written for {len(spec['items'])} items and {len(spec['repositories'])} repositories")


def run_item(spec, item):
    try:
        with item_lock(spec, item["name"], f"stratus-backup-{item['name']}.service"):
            results = backup_item(spec, item, item["repos"], "scheduled")
    except PrepareFailed as e:
        write_metrics(spec, item, {d["name"]: (False, {}, 0) for d in item["repos"]})
        fail(str(e))
    write_metrics(spec, item, results)
    if spec["metricsDir"]:
        for d in item["repos"]:
            if results.get(d["name"], (False,))[0]:
                measure(spec, d)
    failed = [n for n, (ok, _, _) in results.items() if not ok]
    if failed:
        fail(f"{item['name']}: failed for {', '.join(failed)}")


def write_copy_metrics(spec, d, ok, duration):
    path = os.path.join(spec["stateDir"], "copies", f"{d['name']}.json")
    state = load_state(path)
    now = time.time()
    state.setdefault("firstSeen", now)
    state.update({"lastRun": now, "ok": ok})
    if ok:
        state.update({"lastSuccess": now, "duration": duration})
    save_state(path, state)
    write_copy_prom(spec, d, state)


def write_copy_prom(spec, d, state):
    labels = {"repository": d["name"], "from": d["from"]["name"]}
    one = lambda key: [(labels, state.get(key))]
    write_prom(spec, f"backups-copy-{d['name']}.prom", [
        ("stratus_backup_copy_last_success_timestamp_seconds", "When the copy into the repository last worked.", one("lastSuccess")),
        ("stratus_backup_copy_last_run_timestamp_seconds", "When the copy into the repository last ran.", one("lastRun")),
        ("stratus_backup_copy_last_run_success", "Whether the last copy worked (1) or not (0).", one("ok")),
        ("stratus_backup_copy_duration_seconds", "How long the last successful copy took.", one("duration")),
        ("stratus_backup_copy_declared_timestamp_seconds", "Since when the repository has been a copy.", one("firstSeen")),
        ("stratus_backup_copy_stale_after_seconds", "How long since its last copy before it's behind.",
         [(labels, seconds(d["copyStaleAfter"]))]),
    ])


def copy(spec, d):
    """The scheduled snapshots of the repository's tiers, copied from the
    local repository it copies. Only what's new is sent."""
    src = d["from"]
    start = time.time()
    try:
        usable(spec, src)
        usable(spec, d)
        args = ["copy", "--from-repo", src["repository"], "--from-password-file", src["passwordFile"]]
        if d["tiers"] == "all":
            args += ["--tag", "scheduled"]
        else:
            for t in d["tiers"]:
                # Comma: both tags; repeated: either.
                args += ["--tag", f"scheduled,tier:{t}"]
        r = restic(spec, d, *args, capture=True, check=False)
        copied = sum(1 for l in r.stdout.splitlines() if l.startswith("snapshot ") and " saved" in l)
        if r.returncode != 0:
            raise DestError(f"{d['name']}: copy from {src['name']} failed: {r.stderr.strip()}")
    except DestError as e:
        write_copy_metrics(spec, d, False, 0)
        fail(str(e))
    write_copy_metrics(spec, d, True, time.time() - start)
    if spec["metricsDir"]:
        measure(spec, d)
    tiers = "every tier" if d["tiers"] == "all" else ", ".join(d["tiers"])
    log(f"{d['name']}: {copied} new snapshots copied from {src['name']} ({tiers}), {time.time() - start:.0f}s")


def forget_args(d):
    r = d["retention"]
    args = ["forget", "--group-by", "host,tags", "--tag", "scheduled"]
    for opt, key in [("--keep-within", "within"), ("--keep-daily", "daily"), ("--keep-weekly", "weekly"),
                     ("--keep-monthly", "monthly"), ("--keep-yearly", "yearly")]:
        if r[key] is not None:
            args += [opt, str(r[key])]
    if len(args) == 5:
        raise DestError(f"{d['name']}: retention keeps nothing; refusing to forget every snapshot")
    return args


def prune(spec, d):
    mounted(d)
    # Scheduled snapshots by the retention; a restore's safety snapshots
    # by their own (pre-restore, 30 days), never the scheduled rules.
    restic(spec, d, "forget", "--group-by", "host,tags", "--tag", "pre-restore",
           "--keep-within", spec["preRestoreKeep"])
    restic(spec, d, *forget_args(d))
    # Its own step: forget --prune prunes only when it forgot something,
    # and what a failed backup left would never go.
    restic(spec, d, "prune", *(["--max-unused", d["maxUnused"]] if d.get("maxUnused") else []))
    if spec["metricsDir"]:
        measure(spec, d)


class RestoreError(Exception):
    pass


def sources(item):
    """Where an item can be restored from: its repositories, then the
    copies its snapshots reach."""
    return item["repos"] + item["copies"]


def source(spec, item, from_):
    """The first usable repository of the item, or the one asked for."""
    names = [d["name"] for d in sources(item)]
    if from_ and from_ not in names:
        raise RestoreError(f"{item['name']} isn't in {from_} (it's in {', '.join(names)})")
    errors = []
    for d in sources(item):
        if from_ and d["name"] != from_:
            continue
        try:
            usable(spec, d)
            return d
        except DestError as e:
            errors.append(str(e))
    raise RestoreError(f"{item['name']}: no repository to restore from: " + "; ".join(errors))


def snapshot(spec, item, d, wanted):
    out = restic(spec, d, "snapshots", "--json", "--tag", f"item:{item['name']}", capture=True).stdout
    snaps = sorted(json.loads(out or "[]"), key=lambda s: s["time"])
    if wanted == "latest":
        snaps = [s for s in snaps if "scheduled" in s.get("tags", [])]
        if not snaps:
            raise RestoreError(f"{item['name']}: no backup in {d['name']}")
        return snaps[-1]
    found = [s for s in snaps if s["id"].startswith(wanted) or s.get("short_id") == wanted]
    if len(found) != 1:
        raise RestoreError(f"{item['name']}: {'no' if not found else 'more than one'} snapshot {wanted} in {d['name']}")
    return found[0]


def describe(s):
    kind = "safety backup" if "pre-restore" in s.get("tags", []) else "backup"
    return f"{kind} {s['short_id']} of {s['time'][:19].replace('T', ' ')}"


def rsync(src, dst, delete, dry):
    # By content: a file changed within the same second as the backed-up
    # one, at the same size, looks unchanged to rsync's quick check.
    args = ["rsync", "-aHAX", "--numeric-ids", "--checksum"]
    if delete:
        args.append("--delete")
    if dry:
        args += ["-n", "-i"]
        # Showing what would change touches nothing: a destination that
        # isn't there yet is all new.
        if not os.path.lexists(dst):
            if not os.path.isdir(src):
                return [f"+ {os.path.basename(src)}"]
            return [f"+ {os.path.relpath(os.path.join(root, f), src)}"
                    for root, _, fs in os.walk(src) for f in fs] or ["+ (empty folder)"]
    if os.path.isdir(src):
        src, dst = src.rstrip("/") + "/", dst.rstrip("/") + "/"
        os.makedirs(dst, exist_ok=True)
    else:
        os.makedirs(os.path.dirname(dst), exist_ok=True)
    r = subprocess.run(args + [src, dst], capture_output=dry, text=True)
    if r.returncode != 0:
        raise RestoreError(f"rsync {src} → {dst} failed ({r.returncode})")
    return [l for l in (r.stdout or "").splitlines() if l.strip()]


def restore_files(spec, item, d, snap, paths, target):
    target = target or os.path.join(
        spec["stateDir"], "restored", f"{item['name']}-{time.strftime('%Y%m%d-%H%M%S')}"
    )
    args = ["restore", snap["id"], "--target", target]
    for p in paths:
        args += ["--include", p]
    restic(spec, d, *args)
    log(f"{item['name']}: {describe(snap)} from {d['name']} restored into {target}; nothing live was touched")


def restore_item(spec, item, d, snap, yes, safety):
    """Replace the item's live data with a snapshot of it.

    The snapshot is chosen before waiting for the item's lock: a backup
    finishing meanwhile doesn't change which one comes back."""
    log(f"{item['name']}: restoring {describe(snap)} from {d['name']}")
    with item_lock(spec, item["name"], f"stratus-restore (pid {os.getpid()})"):
        _restore_item(spec, item, d, snap, yes, safety)


def _restore_item(spec, item, d, snap, yes, safety):
    name = item["name"]
    work = os.path.join(spec["stateDir"], "restore", name)
    shutil.rmtree(work, ignore_errors=True)
    os.makedirs(work, mode=0o700)
    log(f"{name}: unpacking it into {work}")
    restic(spec, d, "restore", snap["id"], "--target", work)

    # A filtered item's snapshot holds only some of its files: it's laid
    # over what's there, and nothing else is deleted.
    filtered = bool(item["include"] or item["exclude"] or item["maxFileSize"] or item["excludeIfPresent"])
    present = [p for p in item["paths"] if os.path.lexists(work + p)]
    for p in item["paths"]:
        if p not in present:
            log(f"{name}: {p} isn't in the snapshot; left as it is")
    changes = []
    for p in present:
        changes += [f"{p}: {l}" for l in rsync(work + p, p, not filtered, dry=True)]
    log(f"{name}: {len(changes)} changes to {', '.join(present) or 'no paths'}"
        + (" (laid over what's there: the item is filtered)" if filtered else ""))
    for line in changes[:20]:
        log(f"  {line}")
    if len(changes) > 20:
        log(f"  … and {len(changes) - 20} more")
    if item["restore"]:
        log(f"{name}: then its restore step runs on the restored prepare output")

    if not yes:
        if not sys.stdin.isatty():
            raise RestoreError(f"{name}: nothing replaced; run again with --yes to go ahead")
        if input(f"Replace {name}'s data with {describe(snap)}? [y/N] ").strip().lower() not in ("y", "yes"):
            raise RestoreError(f"{name}: nothing replaced")

    undo = None
    if safety:
        log(f"{name}: safety backup of what's there now, to {d['name']}")
        try:
            results = backup_item(spec, item, [d], "pre-restore")
        except PrepareFailed as e:
            raise RestoreError(f"{e}; the safety backup failed, so nothing was replaced (--no-safety-backup to go ahead anyway)")
        ok, summary, _ = results[d["name"]]
        if not ok:
            raise RestoreError(f"{name}: the safety backup failed, so nothing was replaced (--no-safety-backup to go ahead anyway)")
        undo = summary.get("snapshot_id", "")[:8]
        log(f"{name}: safety backup {undo}")

    stopped = stop_units(list(dict.fromkeys(item["units"] + item["stopUnits"])))
    try:
        for p in present:
            rsync(work + p, p, not filtered, dry=False)
        if item["restore"]:
            staging = work + os.path.join(spec["stateDir"], "staging", name)
            r = subprocess.run([item["restore"]], env={**os.environ, "BACKUP_STAGING": staging}, cwd=work)
            if r.returncode != 0:
                raise RestoreError(f"{name}: its restore step failed ({r.returncode})"
                                   + (f"; undo with: stratus-restore {name} --snapshot {undo} --no-safety-backup --yes" if undo else ""))
    finally:
        start_units(stopped)
    shutil.rmtree(work, ignore_errors=True)
    log(f"{name}: restored {describe(snap)}"
        + (f"; undo with: stratus-restore {name} --snapshot {undo} --no-safety-backup" if undo else ""))


def restore(spec, argv):
    import argparse

    ap = argparse.ArgumentParser(prog="stratus-restore", description="Restore backed-up items.")
    ap.add_argument("items", nargs="*", metavar="item", help="the items to restore, in this order")
    ap.add_argument("--all", action="store_true", help="every item, in order (disaster recovery)")
    ap.add_argument("--snapshot", default="latest", help="snapshot ID (default: the latest backup); one item only")
    ap.add_argument("--from", dest="from_", metavar="REPOSITORY", help="repository to restore from")
    ap.add_argument("--path", action="append", default=[], help="only this path, into --target, nothing live touched; one item only")
    ap.add_argument("--target", help="restore into this folder instead, nothing live touched; one item only")
    ap.add_argument("--yes", action="store_true", help="don't ask before replacing data")
    ap.add_argument("--no-safety-backup", action="store_true", help="don't back up what's there first")
    a = ap.parse_args(argv)
    if os.geteuid() != 0:
        fail("stratus-restore runs as root")
    if a.all == bool(a.items):
        fail("name the items to restore, or --all")

    items = spec["items"]
    for name in a.items:
        if name not in items:
            fail(f"no item {name} (items: {', '.join(sorted(items))})")

    if a.all or len(a.items) > 1:
        names = spec["order"] if a.all else list(dict.fromkeys(a.items))
        if a.path or a.target or a.snapshot != "latest":
            fail("several items restore the latest backup of each, in place: --snapshot, --path and --target take one item")
        if not a.yes:
            if not sys.stdin.isatty():
                fail("nothing replaced; run again with --yes to go ahead")
            if input(f"Replace the data of {len(names)} items ({', '.join(names)}) with their latest backups? [y/N] ").strip().lower() not in ("y", "yes"):
                fail("nothing replaced")
        failed = []
        for name in names:
            item = items[name]
            try:
                names = [r["name"] for r in sources(item)]
                from_ = a.from_ if a.from_ in names else None
                if a.from_ and not a.all and not from_:
                    raise RestoreError(f"{name} isn't in {a.from_} (it's in {', '.join(names)})")
                d = source(spec, item, from_)
                restore_item(spec, item, d, snapshot(spec, item, d, "latest"), True, not a.no_safety_backup)
            except (RestoreError, DestError) as e:
                print(str(e), file=sys.stderr, flush=True)
                failed.append(name)
        if failed:
            fail(f"not restored: {', '.join(failed)}")
        return

    item = items[a.items[0]]
    try:
        d = source(spec, item, a.from_)
        snap = snapshot(spec, item, d, a.snapshot)
        if a.path or a.target:
            restore_files(spec, item, d, snap, a.path, a.target)
        else:
            restore_item(spec, item, d, snap, a.yes, not a.no_safety_backup)
    except (RestoreError, DestError) as e:
        fail(str(e))


def main():
    modes = ("init", "item", "copy", "prune", "check", "restore", "metrics")
    if len(sys.argv) < 3 or sys.argv[1] not in modes:
        fail("usage: backup.py init|item|copy|prune|check|restore|metrics SPEC.json [ARGS]")
    with open(sys.argv[2]) as f:
        spec = json.load(f)
    mode = sys.argv[1]
    try:
        if mode == "init":
            init(spec, spec["repo"])
        elif mode == "item":
            run_item(spec, spec["item"])
        elif mode == "metrics":
            all_metrics(spec)
        elif mode == "copy":
            copy(spec, spec["repo"])
        elif mode == "prune":
            prune(spec, spec["repo"])
        elif mode == "check":
            d = spec["repo"]
            mounted(d)
            extra = ["--read-data-subset", d["readDataSubset"]] if d["readDataSubset"] else []
            restic(spec, d, "check", *extra)
        elif mode == "restore":
            restore(spec, sys.argv[3:])
    except DestError as e:
        fail(str(e))


main()
