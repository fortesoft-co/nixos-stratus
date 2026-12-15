"""Backups with restic, one mode per unit.

`init DEST.json`: make sure the destination's repository exists and opens.
Nothing is touched unless the repository's disk is mounted; a missing
repository is created only in an empty or new folder; a password is made
for it (once, never replaced) when it has none of its own; the recovery
secret is added as a second key.

`item ITEM.json`: run the item's prepare step into its staging folder,
back it up to each of its destinations, and record the results. A failure
at one destination doesn't stop the others; the item fails if any did.

`prune DEST.json`: forget snapshots outside the retention, and prune.

`check DEST.json`: check the repository, reading a share of its data.
"""

import base64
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


def item_args(item, staging, filelist):
    args = ["backup", "--json", "--tag", f"item:{item['name']}", "--tag", f"tier:{item['tier']}"]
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


def backup_to(spec, item, d, args):
    mounted(d)
    if not exists(d):
        raise DestError(f"{d['name']}: no repository at {d['repository']} (see backups-init-{d['name']}.service)")
    if not os.path.isfile(d["passwordFile"]):
        raise DestError(f"{d['name']}: the password file {d['passwordFile']} doesn't exist")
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


def write_metrics(spec, item, results):
    state_file = os.path.join(spec["stateDir"], "items", f"{item['name']}.json")
    os.makedirs(os.path.dirname(state_file), mode=0o700, exist_ok=True)
    try:
        with open(state_file) as f:
            state = json.load(f)
    except (OSError, ValueError):
        state = {}
    now = time.time()
    for dest, (ok, summary, duration) in results.items():
        s = state.setdefault(dest, {})
        s["lastRun"] = now
        s["ok"] = ok
        if ok:
            s["lastSuccess"] = now
            s["duration"] = duration
            s["dataAdded"] = summary.get("data_added", 0)
    for dest in list(state):
        if dest not in item["destinations"]:
            del state[dest]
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
        ("last_success_timestamp_seconds", "lastSuccess", "When the item last backed up to the destination."),
        ("last_run_timestamp_seconds", "lastRun", "When the item last ran for the destination."),
        ("last_run_success", "ok", "Whether the last run worked (1) or not (0)."),
        ("duration_seconds", "duration", "How long the last successful backup took."),
        ("data_added_bytes", "dataAdded", "Data the last successful backup added to the repository."),
    ]:
        name = f"stratus_backup_{metric}"
        lines += [f"# HELP {name} {help_}", f"# TYPE {name} gauge"]
        for dest, s in sorted(state.items()):
            if key in s:
                value = int(s[key]) if isinstance(s[key], bool) else s[key]
                lines.append(f'{name}{{item="{item["name"]}",tier="{item["tier"]}",destination="{dest}"}} {value}')
    out = os.path.join(mdir, f"backup-{item['name']}.prom")
    with open(out + ".tmp", "w") as f:
        f.write("\n".join(lines) + "\n")
    # Read by the metrics collector, which runs as its own user.
    os.chmod(out + ".tmp", 0o644)
    os.rename(out + ".tmp", out)


def run_item(spec, item):
    staging = os.path.join(spec["stateDir"], "staging", item["name"])
    results, failed = {}, []
    stopped = []
    try:
        if item["prepare"]:
            shutil.rmtree(staging, ignore_errors=True)
            os.makedirs(staging, mode=0o700)
            r = subprocess.run([item["prepare"]], env={**os.environ, "BACKUP_STAGING": staging}, cwd=staging)
            if r.returncode != 0:
                for d in item["dests"]:
                    results[d["name"]] = (False, {}, 0)
                write_metrics(spec, item, results)
                fail(f"{item['name']}: prepare failed ({r.returncode}); nothing backed up")

        filelist = None
        if item["include"]:
            files = list(walk_included(item))
            if not files and not item["prepare"]:
                log(f"{item['name']}: no file matches {item['include']}; nothing to back up")
                for d in item["dests"]:
                    results[d["name"]] = (True, {}, 0)
                write_metrics(spec, item, results)
                return
            fd, filelist = tempfile.mkstemp(prefix="files.", dir=spec["stateDir"])
            with os.fdopen(fd, "w") as f:
                f.write("".join(p + "\n" for p in files))

        for unit in item["stopUnits"]:
            if subprocess.run(["systemctl", "is-active", "--quiet", unit]).returncode == 0:
                subprocess.run(["systemctl", "stop", unit], check=True)
                stopped.append(unit)

        args = item_args(item, staging, filelist)
        for d in item["dests"]:
            try:
                summary, duration = backup_to(spec, item, d, args)
                results[d["name"]] = (True, summary, duration)
            except DestError as e:
                print(str(e), file=sys.stderr, flush=True)
                results[d["name"]] = (False, {}, 0)
                failed.append(d["name"])
        if filelist:
            os.unlink(filelist)
    finally:
        for unit in reversed(stopped):
            subprocess.run(["systemctl", "start", unit])
    write_metrics(spec, item, results)
    if failed:
        fail(f"{item['name']}: failed for {', '.join(failed)}")


def forget_args(d):
    r = d["retention"]
    args = ["forget", "--prune", "--group-by", "host,tags"]
    for opt, key in [("--keep-within", "within"), ("--keep-daily", "daily"), ("--keep-weekly", "weekly"),
                     ("--keep-monthly", "monthly"), ("--keep-yearly", "yearly")]:
        if r[key] is not None:
            args += [opt, str(r[key])]
    if len(args) == 4:
        raise DestError(f"{d['name']}: retention keeps nothing; refusing to forget every snapshot")
    return args


def main():
    if len(sys.argv) != 3 or sys.argv[1] not in ("init", "item", "prune", "check"):
        fail("usage: backup.py init|item|prune|check SPEC.json")
    with open(sys.argv[2]) as f:
        spec = json.load(f)
    mode = sys.argv[1]
    try:
        if mode == "init":
            init(spec, spec["dest"])
        elif mode == "item":
            run_item(spec, spec["item"])
        elif mode == "prune":
            d = spec["dest"]
            mounted(d)
            restic(spec, d, *forget_args(d))
        elif mode == "check":
            d = spec["dest"]
            mounted(d)
            extra = ["--read-data-subset", d["readDataSubset"]] if d["readDataSubset"] else []
            restic(spec, d, "check", *extra)
    except DestError as e:
        fail(str(e))


main()
