# ntfy

`nixosModules.ntfy` · options under `services.stratus.ntfy` ·
[options reference](reference/ntfy.md)

[ntfy](https://ntfy.sh) push notifications behind nginx, at `ntfy.<domain>`,
with the host's alerts already sent to it: a unit failing, and working again.

```nix
services.stratus.ntfy = {
  enable = true;
  public = true; # notifications away from home

  users = {
    alice = {
      passwordFile = "/run/secrets/ntfy-alice";
      admin = true;
    };
    bob.tokens.phone = "/run/secrets/ntfy-bob-phone";
  };
};
```

Then subscribe to `alerts` on `https://ntfy.example.com` in ntfy's app, signed
in as alice, or as bob with his token in the password field and no username.

Signing in for a token (`/v1/account/token`, the web app's login) is on
firn web's `strict` rate limit, on top of ntfy's own limit on failed
logins; everything else is on the `default` level
([firn's rate limits](https://github.com/fortesoft-co/nixos-firn/blob/main/docs/web.md#rate-limits)).

ntfy's own request limits count by address, and loopback is exempt, so a
burst of the host's alerts is never turned away. Nobody else can claim
loopback: through nginx, ntfy takes the address nginx adds to
X-Forwarded-For, not one a client sends. The exception is a public ntfy with
firn web's `realIp.header` null, where every tunnel request comes from
loopback; there loopback stays limited, with a warning.

## Accounts

ntfy's apps sign in to ntfy itself, so it has its own accounts, separate from
Authentik. They're declared under `users.<name>`; nothing else gets in, nobody
can sign up, and nothing is open to anyone not signed in.

- **`users.<name>.passwordFile`:** for signing in to ntfy's apps and web app.
  ntfy only ever gets a hash of it.
- **`users.<name>.tokens`:** access tokens by label, one per device, so one can
  be revoked without the others: remove it here. A token is `tk_` and 29
  letters, digits, `-` or `_`; `ntfy token generate` makes one. Tokens don't
  sign in to the web app.
- Each account needs a password, a token, or both.
- **`users.<name>.access`:** topics the account may use, by name or pattern
  (`backups*`), each `read-only`, `write-only`, `read-write` or `deny`. By
  default, the alerts topic, read-only.
- **`users.<name>.admin`:** every topic, read and write; `access` doesn't
  apply.

An account removed here is removed from ntfy. Accounts made by hand with
`ntfy user add` stay, and so does their access.

A changed password or token file takes effect when stratus reads it again:
`systemctl restart ntfy-sh`.

## Alerts

The host's alerts ([firn's](https://github.com/fortesoft-co/nixos-firn): a unit
failing, and working again, for firn's own units and whichever you add to
`services.firn.alerts.units`) and [monitoring's](monitoring.md#alerts) are sent
over loopback, so they still get out when nginx, DNS or the tunnel is what
broke. Each goes to two topics:

| Topic | What's on it |
|---|---|
| `alerts` | Every alert. Subscribe to it for everything. |
| `alerts-<app>` | One app's: `alerts-gitea`, `alerts-ntfy`, `alerts-monitoring`, and `alerts-authentik` for sign-in and accounts. |
| `alerts-host` | Everything no app claims: the host and its foundation (web, DNS, tunnel, certificates), its disks, and the units you add. |

Every alert is on `alerts` and on exactly one of the others. So either
subscribe to `alerts`, or pick: `alerts-host` and the apps you care about.
Subscribed to both kinds, you'd get an alert twice. Each topic can also be
given to someone on its own, with `users.<name>.access`, so the person who
looks after Gitea can read `alerts-gitea` and nothing else.

Each app adds its own route, under `alerts.routes.<name>`: its `topic`
(`alerts-<name>` unless you rename it), the `units` whose failures are its own
(`*` matches any characters), and the monitoring entries (`watch`) whose
alerts are its own. Add one for a service of yours:

```nix
services.stratus.ntfy.alerts.routes.wiki.units = [ "wiki.service" ];
```

The other topics are `topics.alerts` and `topics.host`. Renaming one moves
everyone's access with it; subscribe to the new name.

They're published as **`stratus_alerts`**, an account that may only write to
these topics. Its token is made on the host with
[`secrets.generate`](foundation.md#secrets); otherwise set `alerts.tokenFile`.
To send the host's alerts somewhere else, set `alerts.enable = false`, or your
own `services.firn.alerts.command`, which wins. Your own
`services.firn.alerts.urlsFile` gets them too, besides ntfy.

## What stratus ships

| Account | |
|---|---|
| `stratus_alerts` | Publishes the host's alerts. Write-only, to the alerts topic. |
| `stratus_monitor` | Reads the alerts. Dormant until you give it a password or a token: `users.stratus_monitor.passwordFile`. |

Names starting with `stratus` or `firn` are kept for these.

## Data

Its folder is `ntfy/` in the foundation's
[`stateDir`](foundation.md#where-state-is-kept) when that's set, else
`/var/lib/ntfy-sh`. ntfy's own settings stay on `services.ntfy-sh.settings`.

With [backups](backups.md#what-stratus-backs-up) on, the `ntfy` item keeps its
accounts, tokens and access (`user.db`), copied while ntfy runs. Messages and
attachments aren't backed up: they expire within hours.

**iPhones:** without Apple's push service, iOS only checks for messages now and
then. ntfy can relay a wake-up through ntfy.sh, which then sees each message's
ID, not its content: `services.ntfy-sh.settings.upstream-base-url =
"https://ntfy.sh"`. Off by default. Android needs no relay.

## Options

| Option | Default | |
|---|---|---|
| `enable` | `false` | Turn ntfy on. |
| `domain` | `ntfy.<domain>` | Name it's served under. |
| `public` | `false` | Reachable from the internet, through the tunnel. |
| `port` | `2586` | Loopback port. |
| `metricsPort` | `2587` | Loopback port of its metrics, with [monitoring](monitoring.md) on. |
| `topics.alerts` | `alerts` | Topic with every alert. |
| `topics.host` | `alerts-host` | Topic with the alerts no app claims. |
| `alerts.enable` | `true` | Send the host's alerts to it. |
| `alerts.tokenFile` | generated, with `secrets.generate` | `stratus_alerts`'s token. |
| `alerts.routes.<name>.topic` | `alerts-<name>` | An app's topic. |
| `alerts.routes.<name>.units` | `[ ]` | Units whose alerts are its. |
| `alerts.routes.<name>.watch` | `[ ]` | Monitoring entries whose alerts are its. |
| `users.<name>.passwordFile` | `null` | The account's password. |
| `users.<name>.tokens` | `{ }` | Its tokens, by label. |
| `users.<name>.access` | the alerts topic, read-only | Topics it may use. |
| `users.<name>.admin` | `false` | Every topic. |
