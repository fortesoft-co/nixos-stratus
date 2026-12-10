# ntfy: options reference

<!-- Generated from the modules by `nix run .#update-reference`. Don't edit. -->

Every option under `services.stratus.ntfy`, grouped by the file that declares it, with the systemd units and commands each file makes. How to use them: [ntfy](../ntfy.md).

| File | Options | Units and commands |
|---|---|---|
| [modules/ntfy](#modulesntfy) | 0 | 1 |
| [options](#options) | 18 | 0 |

## modules/ntfy

[`modules/ntfy/default.nix`](../../modules/ntfy/default.nix)

Makes `stratus-ntfy-alerts-token.service`.

## options

[`modules/ntfy/options.nix`](../../modules/ntfy/options.nix)

### `alerts.enable`

Send the host's alerts (services.firn.alerts: a unit failing, and
working again) to ntfy over loopback, so they still get out when
nginx, DNS or the tunnel is what broke: each to `topics.alerts`,
and to its app's topic (`alerts.routes`) or else `topics.host`.
They're published as `stratus_alerts`, an account that may only
write to those topics.

- Type: boolean
- Default: `true`

### `alerts.routes`

Alerts that belong to an app, each also sent to the app's own
topic instead of `topics.host`, so someone can follow only that
app, or be given only its topic. Each stratus app adds its own
(`gitea`, `ntfy`, `monitoring`), and stratus adds `authentik`.

- Type: attribute set of (submodule)
- Default: `{ }`
- Example:

  ```nix
  {
    # Gitea's alerts to a topic of another name.
    gitea.topic = "git-alerts";
    # A service of yours, with a topic of its own.
    wiki.units = [ "wiki.service" ];
  }
  ```

### `alerts.routes.<name>.topic`

Topic this app's alerts go to.

- Type: string matching the pattern [-_A-Za-z0-9]{1,64}
- Default: `"alerts-<name>"`

### `alerts.routes.<name>.units`

Units whose failures are this app's, by name; `*`
matches any characters. They're watched when
services.firn.alerts watches them.

- Type: list of string
- Default: `[ ]`
- Example:

  ```nix
  [
    "wiki.service"
    "wiki-*"
  ]
  ```

### `alerts.routes.<name>.watch`

Monitoring's entries (services.stratus.monitoring.watch)
whose alerts are this app's.

- Type: list of string
- Default: `[ ]`

### `alerts.tokenFile`

Runtime path to a file holding `stratus_alerts`'s access token,
readable by root. Made on the host with
`services.stratus.secrets.generate`; otherwise required, as an ntfy
token: `tk_` and 29 letters, digits, `-` or `_` (`ntfy token
generate` makes one).

- Type: null or absolute path to a runtime secret file (a string, outside the Nix store)
- Default: `"${services.stratus.secrets.dir}/ntfy-alerts-token" with secrets.generate, else null`

### `domain`

Name ntfy is served under, over HTTPS.

- Type: string
- Default: `"ntfy.${services.stratus.domain}"`

### `enable`

Whether to enable ntfy, push notifications, with the host's alerts sent to it.

- Type: boolean
- Default: `false`
- Example: `true`

### `metricsPort`

Loopback port ntfy serves its metrics on, with monitoring on.

- Type: 16 bit unsigned integer; between 0 and 65535 (both inclusive)
- Default: `2587`

### `port`

Loopback port ntfy listens on.

- Type: 16 bit unsigned integer; between 0 and 65535 (both inclusive)
- Default: `2586`

### `public`

Reachable from the internet under the same name, through the tunnel,
so phones get notifications away from home. On the LAN it's reached
directly either way.

- Type: boolean
- Default: `false`

### `topics.alerts`

Every alert: the host's (services.firn.alerts) and monitoring's.
Subscribe to it for everything. Renaming it moves everyone's
access with it; subscribe to the new name.

- Type: string matching the pattern [-_A-Za-z0-9]{1,64}
- Default: `"alerts"`

### `topics.host`

The alerts no app claims (`alerts.routes`): the host and its
foundation (web, DNS, tunnel, certificates), its disks, and the
units you add. With each app's topic, every alert is on exactly
one of them, besides `topics.alerts`.

- Type: string matching the pattern [-_A-Za-z0-9]{1,64}
- Default: `"alerts-host"`

### `users`

ntfy's accounts, declared: ntfy has its own, separate from
Authentik, since its apps sign in to ntfy directly. Each needs a
password, a token, or both. Accounts removed here are removed from
ntfy, and accounts made by hand in ntfy are left alone.
`stratus_monitor` comes with stratus: set its password and it can
read the alerts.

- Type: attribute set of (submodule)
- Default: `{ }`
- Example:

  ```nix
  {
    alice = {
      passwordFile = "/run/secrets/ntfy-alice";
      admin = true;
    };
    bob.tokens.phone = "/run/secrets/ntfy-bob-phone";
    stratus_monitor.passwordFile = "/run/secrets/ntfy-monitor";
  }
  ```

### `users.<name>.access`

Topics this account may use, by name or pattern (`*`
matches any characters). Nothing else is open to it, nor to
anyone not signed in.

- Type: attribute set of (one of "read-write", "read-only", "write-only", "deny")
- Default: `{ ${topics.alerts} = "read-only"; }`
- Example:

  ```nix
  {
    alerts = "read-only";
    "backups*" = "read-write";
  }
  ```

### `users.<name>.admin`

An ntfy admin: every topic, read and write. `access` doesn't apply.

- Type: boolean
- Default: `false`

### `users.<name>.passwordFile`

Runtime path to a file holding the password, readable by
root. For signing in to ntfy's apps and web app; ntfy gets
only a hash of it.

- Type: null or absolute path to a runtime secret file (a string, outside the Nix store)
- Default: `null`

### `users.<name>.tokens`

Access tokens, by label: runtime paths to files holding
each, readable by root, as `tk_` and 29 letters, digits, `-`
or `_` (`ntfy token generate`). In ntfy's apps, a token goes
in the password field, with no username. One per device, to
revoke one without the others.

- Type: attribute set of absolute path to a runtime secret file (a string, outside the Nix store)
- Default: `{ }`
- Example:

  ```nix
  {
    phone = "/run/secrets/ntfy-bob-phone";
  }
  ```
