"""ntfy's declared accounts, as root.

`accounts` (ntfy's ExecStartPre, at every start): reads each account's
password and token files and writes what ntfy takes from its environment,
NTFY_AUTH_USERS (name:bcrypt-hash:role) and NTFY_AUTH_TOKENS
(name:token:label), into a root-only file systemd hands to ntfy. A
password's hash is kept (root-only) and reused while the password still
matches it, so ntfy doesn't see a changed account at every start.

`alert-url`: writes the Apprise URL firn's alerts publish with.

`bridge-auth OUT`: writes the alerts account's token as an
alertmanager-ntfy config file (monitoring's alerts publish with it).
"""

import json
import os
import re
import secrets
import sys

import bcrypt

TOKEN_RE = re.compile(r"^tk_[-_A-Za-z0-9]{29}$")
COST = 10

mode = sys.argv[1]
cfg = json.load(open(sys.argv[2]))
problems = []


def read(path, what):
    try:
        with open(path) as f:
            value = f.read().strip()
    except OSError as e:
        problems.append(f"{what}: can't read {path}: {e.strerror}")
        return None
    if not value:
        problems.append(f"{what}: {path} is empty")
        return None
    return value


def token(path, what, derive=False):
    value = read(path, what)
    if value is None:
        return None
    if derive:
        # A secret stratus generated: 64 URL-safe characters, cut to ntfy's
        # token form.
        value = "tk_" + value[:29]
    if not TOKEN_RE.match(value):
        problems.append(
            f"{what}: {path} isn't an ntfy token (tk_ and 29 letters, digits, - or _; `ntfy token generate` makes one)"
        )
        return None
    return value


try:
    with open(cfg["cacheFile"]) as f:
        cache = json.load(f)
except (OSError, ValueError):
    cache = {}


def hashed(name, password):
    pw = password.encode()
    if len(pw) > 72:
        problems.append(f"user {name}: the password is longer than 72 bytes, which bcrypt can't take")
        return None
    old = cache.get(name)
    if old and bcrypt.checkpw(pw, old.encode()):
        return old
    return bcrypt.hashpw(pw, bcrypt.gensalt(COST)).decode()


def write(path, text):
    tmp = path + ".new"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(text)
    os.replace(tmp, path)


if mode in ("alert-url", "bridge-auth"):
    a = cfg["alerts"]
    t = token(a["tokenFile"], f"user {a['user']}", a["derive"])
    if t is None:
        for p in problems:
            print(p, file=sys.stderr)
        sys.exit(1)
    if mode == "alert-url":
        write(a["urlsFile"], f"ntfy://{t}@127.0.0.1:{a['port']}/{a['topic']}\n")
    else:
        # The token is letters, digits, - and _ only: safe in YAML quotes.
        write(sys.argv[3], f'ntfy:\n  auth:\n    token: "{t}"\n')
    sys.exit(0)

users, tokens, kept = [], [], {}
for u in cfg["users"]:
    name = u["name"]
    if u["passwordFile"]:
        password = read(u["passwordFile"], f"user {name}")
    else:
        # Token-only: a password nobody knows, kept so it stays the same.
        password = cache.get(f"{name}#unusable") or secrets.token_urlsafe(32)
        kept[f"{name}#unusable"] = password
    if password is None:
        continue
    h = hashed(name, password)
    if h is None:
        continue
    kept[name] = h
    users.append(f"{name}:{h}:{u['role']}")
    for label, path in sorted(u["tokens"].items()):
        t = token(path, f"user {name}, token {label}", u.get("derive", False))
        if t:
            tokens.append(f"{name}:{t}:{label}")

if problems:
    for p in problems:
        print(p, file=sys.stderr)
    sys.exit(1)


os.makedirs(os.path.dirname(cfg["envFile"]), mode=0o700, exist_ok=True)
os.makedirs(os.path.dirname(cfg["cacheFile"]), mode=0o700, exist_ok=True)
# systemd's EnvironmentFile: single quotes keep each value as written.
write(
    cfg["envFile"],
    f"NTFY_AUTH_USERS='{','.join(users)}'\nNTFY_AUTH_TOKENS='{','.join(tokens)}'\n",
)
write(cfg["cacheFile"], json.dumps(kept))
print(f"{len(users)} accounts, {len(tokens)} tokens")
