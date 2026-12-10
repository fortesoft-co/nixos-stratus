"""Publish one of the host's alerts to ntfy: firn's alert command.

firn's alert units (services.firn.alerts) run this with the alert as one
JSON object on stdin: event ("failed" or "recovered"), host, unit, at,
result, since, lines. It's published to the topic with every alert, and to
the unit's app's topic, or else the host's, as stratus_alerts with the
token systemd hands over as the credential ntfy-token.

  argv[1]   JSON config (non-secret): port, all, host, routes [{topic, units}]

A failed publish exits non-zero: firn then tries the whole alert again.
"""

import fnmatch
import json
import os
import sys
import urllib.request

cfg = json.load(open(sys.argv[1]))
alert = json.load(sys.stdin)
unit = alert["unit"]

with open(os.path.join(os.environ["CREDENTIALS_DIRECTORY"], "ntfy-token")) as f:
    token = f.read().strip()


def own_topic():
    # Units are named with their suffix; a pattern without one matches the
    # name without it too.
    bare = unit.rsplit(".", 1)[0]
    for route in cfg["routes"]:
        for pattern in route["units"]:
            if fnmatch.fnmatchcase(unit, pattern) or fnmatch.fnmatchcase(bare, pattern):
                return route["topic"]
    return cfg["host"]


if alert["event"] == "failed":
    title = "%s: %s failed" % (alert["host"], unit)
    body = "%s failed (%s) at %s." % (unit, alert.get("result", "failed"), alert["at"])
    if alert.get("lines"):
        body += "\n\n" + "\n".join(alert["lines"])
    priority, tags = "high", "red_circle"
else:
    title = "%s: %s recovered" % (alert["host"], unit)
    body = "%s works again at %s (failing since %s)." % (unit, alert["at"], alert.get("since", "?"))
    priority, tags = "low", "green_circle"

failed = False
for topic in [cfg["all"], own_topic()]:
    req = urllib.request.Request(
        "http://127.0.0.1:%d/%s" % (cfg["port"], topic),
        data=body.encode(),
        headers={
            "Authorization": "Bearer " + token,
            "Title": title,
            "Priority": priority,
            "Tags": tags,
        },
    )
    try:
        urllib.request.urlopen(req, timeout=30).read()
    except Exception as e:
        print("ntfy: couldn't publish to %s: %s" % (topic, e), file=sys.stderr)
        failed = True

sys.exit(1 if failed else 0)
