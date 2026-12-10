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

The host's alerts ([firn's](https://github.com/fortesoft-co/nixos-firn), for
its own units and whichever you add to `services.firn.alerts.units`) go to the
`topics.alerts` topic, `alerts` unless you rename it. They're sent over
loopback, so they still get out when nginx, DNS or the tunnel is what broke.

They're published as **`stratus_alerts`**, an account that may only write to
that topic. Its token is made on the host with
[`secrets.generate`](foundation.md#secrets); otherwise set `alerts.tokenFile`.
To send the host's alerts somewhere else, set `alerts.enable = false`, or your
own `services.firn.alerts.urlsFile`, which wins.

[Monitoring](monitoring.md#alerts) sends its alerts as `stratus_alerts` too, to
the same topic unless you give it another.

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
| `topics.alerts` | `alerts` | Topic the host's alerts go to. |
| `alerts.enable` | `true` | Send the host's alerts to it. |
| `alerts.tokenFile` | generated, with `secrets.generate` | `stratus_alerts`'s token. |
| `users.<name>.passwordFile` | `null` | The account's password. |
| `users.<name>.tokens` | `{ }` | Its tokens, by label. |
| `users.<name>.access` | the alerts topic, read-only | Topics it may use. |
| `users.<name>.admin` | `false` | Every topic. |
