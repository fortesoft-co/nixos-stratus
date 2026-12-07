# foundation: options reference

<!-- Generated from the modules by `nix run .#update-reference`. Don't edit. -->

Every option under `services.stratus`, grouped by the file that declares it, with the systemd units and commands each file makes. How to use them: [foundation](../foundation.md).

| File | Options | Units and commands |
|---|---|---|
| [options](#options) | 6 | 0 |
| [secrets](#secrets) | 0 | 1 |

## options

[`modules/foundation/options.nix`](../../modules/foundation/options.nix)

### `address`

This host's LAN IPv4 address: what every name here resolves to on the
LAN.

- Type: string
- Example: `"192.168.1.10"`

### `domain`

Your domain. Apps are named `<app>.<domain>`, and Authentik
`auth.<domain>`, on the LAN and, for public apps, from the internet.

- Type: string
- Example: `"example.com"`

### `enable`

Whether to enable the stratus foundation: firn's DNS, web and Authentik with MFA, under one
domain. No apps: each is turned on by itself.

- Type: boolean
- Default: `false`
- Example: `true`

### `secrets.dir`

Where generated secrets are kept, readable by root only. Back it up
with the rest of the host's state: a new secret key signs everyone
out.

- Type: string
- Default: `if stateDir != null then "${stateDir}/secrets" else "/var/lib/stratus/secrets"`

### `secrets.generate`

Whether stratus makes the secrets nobody types: Authentik's secret key
and its outposts' tokens. Made once, in `dir`, and never replaced.
`false`: you provide each one, as its option says. Must be chosen.

- Type: null or boolean
- Default: `null`

### `stateDir`

One folder for everything stratus keeps, on a disk of your choosing:
firn's state (authentik/, app-access/), the generated secrets
(secrets/), and each app's folder (gitea/, …). A reinstalled host
with the same config and this path finds everything again. The
parent must be mounted by the host. null = each in its usual place
under /var/lib.

- Type: null or string
- Default: `null`
- Example: `"/srv/stratus"`

## secrets

[`modules/foundation/secrets.nix`](../../modules/foundation/secrets.nix)

Makes `stratus-secrets.service`.
