"""Create or update Gitea's OIDC login source from config.

Run in gitea.service's preStart, after `gitea migrate`, as the gitea user:
  argv[1]   JSON config (non-secret): see sso.nix
  $CREDENTIALS_DIRECTORY/sso-client-secret   the OIDC client secret

`gitea admin auth add-oauth` only takes the secret as --secret, which any
local user can read from /proc, so this writes the login_source row the
way that command does (type 6, the oauth2.Source config as JSON) straight
into the database while Gitea is not running yet. Keys Gitea added that
config doesn't know about are kept as they are.

It then waits a while for the discovery document, since Gitea fetches it
once at startup and does not retry.
"""

import json
import os
import sys
import time
import urllib.error
import urllib.request

import gitea_db

OAUTH2 = 6

# Line-buffered, so the journal shows each step when it happens.
sys.stdout.reconfigure(line_buffering=True)

cfg = json.load(open(sys.argv[1]))
with open(os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "sso-client-secret")) as f:
    secret = f.read().rstrip("\n")

wanted = {
    "Provider": "openidConnect",
    "ClientID": cfg["clientId"],
    "ClientSecret": secret,
    "OpenIDConnectAutoDiscoveryURL": cfg["discoveryUrl"],
    "Scopes": cfg["scopes"],
    "GroupClaimName": cfg["groupClaimName"],
    "AdminGroup": cfg["adminGroup"],
    "RestrictedGroup": cfg["restrictedGroup"],
    "RequiredClaimName": cfg["requiredClaimName"],
    "RequiredClaimValue": cfg["requiredClaimValue"],
    "IconURL": cfg["iconUrl"],
}
defaults = {
    "CustomURLMapping": None,
    "GroupTeamMap": "",
    "GroupTeamMapRemoval": False,
    "SSHPublicKeyClaimName": "",
    "FullNameClaimName": "",
    "ExternalIDClaim": "",
}
policy = "skip" if cfg["skipLocalTwoFactor"] else ""
name = cfg["name"]


def merged(current):
    out = dict(defaults)
    out.update(current)
    out.update(wanted)
    return out


def fetch(db):
    rows = db.rows(
        "SELECT id, cfg, is_active, two_factor_policy FROM login_source WHERE name = ?",
        (name,),
    )
    return rows[0] if rows else None


def write(db, row_id, cfg_json):
    now = int(time.time())
    if row_id is None:
        db.run([(
            "INSERT INTO login_source (type, name, is_active, is_sync_enabled,"
            " two_factor_policy, cfg, created_unix, updated_unix)"
            " VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            (OAUTH2, name, True, False, policy, cfg_json, now, now),
        )])
    else:
        db.run([(
            "UPDATE login_source SET is_active = ?, two_factor_policy = ?,"
            " cfg = ?, updated_unix = ? WHERE id = ?",
            (True, policy, cfg_json, now, row_id),
        )])


db = gitea_db.connect(cfg["db"])
row = fetch(db)
if row is None:
    write(db, None, json.dumps(merged({})))
    print("login source %s: created" % name)
else:
    row_id, cur_json, active, cur_policy = row
    cur = json.loads(cur_json) if cur_json else {}
    if isinstance(cur, str):  # Gitea tolerates double-encoded configs
        cur = json.loads(cur)
    new = merged(cur)
    if new != cur or not active or cur_policy != policy:
        write(db, row_id, json.dumps(new))
        print("login source %s: updated" % name)
    else:
        print("login source %s: unchanged" % name)

deadline = time.time() + cfg["discoveryWait"]
while True:
    try:
        with urllib.request.urlopen(cfg["discoveryUrl"], timeout=5) as r:
            json.load(r)
        break
    except (urllib.error.URLError, OSError, ValueError) as e:
        if time.time() >= deadline:
            print("warning: %s not reachable (%s); sign-in through %s stays off"
                  " until Gitea restarts" % (cfg["discoveryUrl"], e, name))
            break
        time.sleep(2)
