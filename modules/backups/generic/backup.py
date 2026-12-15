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

`check REPO.json`: check the repository, reading a share of its data.

`restore ALL.json ARGS`: backup-restore. Restores a snapshot into a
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


def mounted(d):
    """The repository's disk is mounted, or it lives on the root filesystem."""
    mp = d["mountPoint"]
    if mp and not os.path.ismount(mp):
        raise DestError(
            f"{d['name']}: {mp} isn't mounted, so {d['repository']} isn't touched"
            " (a repository written under a bare mount point ends up hidden, or mixed"
            " into the real one when the disk mounts)"
        )


def exists(d):
    return os.path.isfile(os.path.join(d["repository"], "config"))


def restic(spec, d, *args, password=None, capture=False, check=True):
    env = dict(os.environ)
    env["RESTIC_REPOSITORY"] = d["repository"]
    env["RESTIC_PASSWORD_FILE"] = password or d["passwordFile"]
    env["RESTIC_CACHE_DIR"] = spec["cacheDir"]
    cmd = [spec["restic"], "--retry-lock", "2h", *args]
    r = subprocess.run(cmd, env=env, text=True, capture_output=capture)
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
    if not exists(d):
        if os.path.isdir(repo) and os.listdir(repo):
            raise DestError(
                f"{d['name']}: {repo} has files but no restic repository in it; nothing is created there"
            )
        if not os.path.exists(pw):
            if not d["generated"]:
                raise DestError(f"{d['name']}: the password file {pw} doesn't exist")
            make_password(pw)
        os.makedirs(repo, mode=0o700, exist_ok=True)
        restic(spec, d, "init", "--repository-version", "2")
        log(f"{d['name']}: created {repo}")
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


def usable(d):
    mounted(d)
    if not exists(d):
        raise DestError(f"{d['name']}: no repository at {d['repository']} (see backups-init-{d['name']}.service)")
    if not os.path.isfile(d["passwordFile"]):
        raise DestError(f"{d['name']}: the password file {d['passwordFile']} doesn't exist")


def backup_to(spec, item, d, args):
    usable(d)
    start = time.time()
    r = restic(spec, d, *args, capture=True, check=False)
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
        for d in repos:
            try:
                summary, duration = backup_to(spec, item, d, args)
                results[d["name"]] = (True, summary, duration)
            except DestError as e:
                print(str(e), file=sys.stderr, flush=True)
                results[d["name"]] = (False, {}, 0)
        if filelist:
            os.unlink(filelist)
    finally:
        start_units(stopped)
    return results


def write_metrics(spec, item, results):
    state_file = os.path.join(spec["stateDir"], "items", f"{item['name']}.json")
    os.makedirs(os.path.dirname(state_file), mode=0o700, exist_ok=True)
    try:
        with open(state_file) as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = {}
    now = time.time()
    for rname, (ok, summary, duration) in results.items():
        s = state.setdefault(rname, {})
        s["lastRun"] = now
        s["ok"] = ok
        if ok:
            s["lastSuccess"] = now
            s["duration"] = duration
            s["dataAdded"] = summary.get("data_added", 0)
    for rname in list(state):
        if rname not in item["repositories"]:
            del state[rname]
    tmp = state_file + ".tmp"
    with open(tmp, "w") as f:
        json.dump(state, f)
    os.rename(tmp, state_file)

    mdir = spec["metricsDir"]
    if not mdir:
        return
    os.makedirs(mdir, exist_ok=True)
    lines = []
    for metric, key, help_ in [
        ("last_success_timestamp_seconds", "lastSuccess", "When the item last backed up to the repository."),
        ("last_run_timestamp_seconds", "lastRun", "When the item last ran for the repository."),
        ("last_run_success", "ok", "Whether the last run worked (1) or not (0)."),
        ("duration_seconds", "duration", "How long the last successful backup took."),
        ("data_added_bytes", "dataAdded", "Data the last successful backup added to the repository."),
    ]:
        name = f"stratus_backup_{metric}"
        lines += [f"# HELP {name} {help_}", f"# TYPE {name} gauge"]
        for rname, s in sorted(state.items()):
            if key in s:
                value = int(s[key]) if isinstance(s[key], bool) else s[key]
                lines.append(f'{name}{{item="{item["name"]}",tier="{item["tier"]}",repository="{rname}"}} {value}')
    out = os.path.join(mdir, f"backup-{item['name']}.prom")
    with open(out + ".tmp", "w") as f:
        f.write("\n".join(lines) + "\n")
    # Read by the metrics collector, which runs as its own user.
    os.chmod(out + ".tmp", 0o644)
    os.rename(out + ".tmp", out)


def run_item(spec, item):
    try:
        with item_lock(spec, item["name"], f"backup-{item['name']}.service"):
            results = backup_item(spec, item, item["repos"], "scheduled")
    except PrepareFailed as e:
        write_metrics(spec, item, {d["name"]: (False, {}, 0) for d in item["repos"]})
        fail(str(e))
    write_metrics(spec, item, results)
    failed = [n for n, (ok, _, _) in results.items() if not ok]
    if failed:
        fail(f"{item['name']}: failed for {', '.join(failed)}")


def forget_args(d):
    r = d["retention"]
    args = ["forget", "--prune", "--group-by", "host,tags", "--tag", "scheduled"]
    for opt, key in [("--keep-within", "within"), ("--keep-daily", "daily"), ("--keep-weekly", "weekly"),
                     ("--keep-monthly", "monthly"), ("--keep-yearly", "yearly")]:
        if r[key] is not None:
            args += [opt, str(r[key])]
    if len(args) == 6:
        raise DestError(f"{d['name']}: retention keeps nothing; refusing to forget every snapshot")
    return args


def prune(spec, d):
    mounted(d)
    # Scheduled snapshots by the retention; a restore's safety snapshots
    # by their own (pre-restore, 30 days), never the scheduled rules.
    restic(spec, d, "forget", "--group-by", "host,tags", "--tag", "pre-restore",
           "--keep-within", spec["preRestoreKeep"])
    restic(spec, d, *forget_args(d))


class RestoreError(Exception):
    pass


def source(item, from_):
    """The first usable repository of the item, or the one asked for."""
    if from_ and from_ not in item["repositories"]:
        raise RestoreError(f"{item['name']} isn't backed up to {from_} (it goes to {', '.join(item['repositories'])})")
    errors = []
    for d in item["repos"]:
        if from_ and d["name"] != from_:
            continue
        try:
            usable(d)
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
    args = ["rsync", "-aHAX", "--numeric-ids"]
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
    with item_lock(spec, item["name"], f"backup-restore (pid {os.getpid()})"):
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
                                   + (f"; undo with: backup-restore {name} --snapshot {undo} --no-safety-backup --yes" if undo else ""))
    finally:
        start_units(stopped)
    shutil.rmtree(work, ignore_errors=True)
    log(f"{name}: restored {describe(snap)}"
        + (f"; undo with: backup-restore {name} --snapshot {undo} --no-safety-backup" if undo else ""))


def restore(spec, argv):
    import argparse

    ap = argparse.ArgumentParser(prog="backup-restore", description="Restore backed-up items.")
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
        fail("backup-restore runs as root")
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
                from_ = a.from_ if a.from_ in item["repositories"] else None
                if a.from_ and not a.all and not from_:
                    raise RestoreError(f"{name} isn't backed up to {a.from_} (it goes to {', '.join(item['repositories'])})")
                d = source(item, from_)
                restore_item(spec, item, d, snapshot(spec, item, d, "latest"), True, not a.no_safety_backup)
            except (RestoreError, DestError) as e:
                print(str(e), file=sys.stderr, flush=True)
                failed.append(name)
        if failed:
            fail(f"not restored: {', '.join(failed)}")
        return

    item = items[a.items[0]]
    try:
        d = source(item, a.from_)
        snap = snapshot(spec, item, d, a.snapshot)
        if a.path or a.target:
            restore_files(spec, item, d, snap, a.path, a.target)
        else:
            restore_item(spec, item, d, snap, a.yes, not a.no_safety_backup)
    except (RestoreError, DestError) as e:
        fail(str(e))


def main():
    modes = ("init", "item", "prune", "check", "restore")
    if len(sys.argv) < 3 or sys.argv[1] not in modes:
        fail("usage: backup.py init|item|prune|check|restore SPEC.json [ARGS]")
    with open(sys.argv[2]) as f:
        spec = json.load(f)
    mode = sys.argv[1]
    try:
        if mode == "init":
            init(spec, spec["repo"])
        elif mode == "item":
            run_item(spec, spec["item"])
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
