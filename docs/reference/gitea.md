# gitea: options reference

<!-- Generated from the modules by `nix run .#update-reference`. Don't edit. -->

Every option under `services.stratus.gitea`, grouped by the file that declares it, with the systemd units and commands each file makes. How to use them: [gitea](../gitea.md).

| File | Options | Units and commands |
|---|---|---|
| [options](#options) | 23 | 0 |

## options

[`modules/gitea/options.nix`](../../modules/gitea/options.nix)

### `domain`

Name Gitea is served under, over HTTPS.

- Type: string
- Default: `"git.${services.stratus.domain}"`

### `enable`

Whether to enable Gitea, with sign-in through Authentik.

- Type: boolean
- Default: `false`
- Example: `true`

### `port`

Loopback port Gitea listens on.

- Type: 16 bit unsigned integer; between 0 and 65535 (both inclusive)
- Default: `3000`

### `public`

Reachable from the internet under the same name, through the tunnel.
On the LAN it's reached directly either way.

- Type: boolean
- Default: `false`

### `ssh.domain`

Name in SSH clone URLs. The tunnel doesn't carry SSH, so a public
Gitea's clones over SSH work on the LAN, where the name is answered
with this host.

- Type: string
- Default: `domain`

### `ssh.enable`

Git over the host's sshd, with Gitea's user held to its keys: no
password, forwarding or terminal. Off: Gitea offers no SSH.

- Type: boolean
- Default: `config.services.openssh.enable`

### `sso.adminGroup`

Members of this group are Gitea admins: on every sign-in through
this source Gitea grants or revokes admin to match. They need
requiredGroup too, to get in. null = manage admins in Gitea.

- Type: null or string
- Default: `"stratus_git_admins"`

### `sso.appAccess`

Keep Gitea's accounts in line with who may use it, through
services.firn.appAccess.gitea: someone who leaves requiredGroup, or
is disabled, is blocked in Gitea (sign-in, SSH keys, tokens). It
starts as a dry run, like every app there; set
services.firn.appAccess.gitea.dryRun = false once its journal reads
right.

- Type: boolean
- Default: `services.firn.authentik.enable && requiredGroup != null`

### `sso.autoRegister`

Create the Gitea account on someone's first sign-in through this
source, named after their preferred_username. Accounts then only
come from the provider: Gitea's own sign-up form stays off, and a
sign-in never attaches to an existing local account (account
linking off), so a matching email can't take one over. Pair with
requiredGroup.

- Type: boolean
- Default: `true`

### `sso.callbackUrl`

Redirect URI to register with the provider.

- Type: string
- Read-only
- Default: `"${ROOT_URL}user/oauth2/${name}/callback"`

### `sso.clientId`

OAuth2 client ID.

- Type: string
- Default: `"gitea"`

### `sso.clientSecretFile`

Runtime path to a file holding the client secret, readable by root.
Authentik and Gitea both read it; it reaches gitea.service as a
systemd credential. Made on the host with
`services.stratus.secrets.generate`; required otherwise.

- Type: null or absolute path to a runtime secret file (a string, outside the Nix store)
- Default: `"${services.stratus.secrets.dir}/gitea-oidc" with secrets.generate, else null`

### `sso.discoveryUrl`

OIDC discovery document. Gitea fetches it once at startup, and the
URLs in it are where browsers are sent, so both this host and users'
browsers must reach it.

- Type: string
- Default: `"${services.firn.authentik.url}/application/o/gitea/.well-known/openid-configuration"`
- Example: `"https://auth.example.com/application/o/gitea/.well-known/openid-configuration"`

### `sso.discoveryWait`

Seconds Gitea's start waits for the discovery document. Gitea does
not retry it later, so a provider that comes up after Gitea leaves
sign-in off until Gitea restarts. It counts against the unit's
start timeout, which nixpkgs sets to 3 minutes.

- Type: integer between 0 and 150 (both inclusive)
- Default: `60`

### `sso.enable`

Gitea sign-in through an OIDC provider.

- Type: boolean
- Default: `config.services.firn.authentik.enable`

### `sso.groupClaimName`

Claim holding the user's groups.

- Type: null or string
- Default: `"groups" when adminGroup, restrictedGroup or requiredGroup is set, else null`

### `sso.iconUrl`

Icon on the sign-in button.

- Type: null or string
- Default: `null`

### `sso.name`

Login source name. Gitea shows it on the sign-in button and puts it
in the callback URL, so changing it means re-registering that URL
with the provider and cuts existing accounts off from the source.

- Type: string matching the pattern [A-Za-z0-9_-]+
- Default: `"Authentik"`

### `sso.passwordSignIn`

Keep Gitea's username/password form and password basic auth. Off,
local accounts are reachable only through `gitea admin` on the
host, and git over HTTPS uses access tokens. Moving an existing
Gitea over: keep it on until people have linked their account
(Settings → Security → Linked accounts).

- Type: boolean
- Default: `false`

### `sso.requiredGroup`

Only members of this group may sign in through this source:
checked by Authentik and again by Gitea, so a slip on one side
doesn't open Gitea to everyone with an account. Invitations may
give it. null = everyone who can sign in to Authentik.

- Type: null or string
- Default: `"stratus_git_users"`

### `sso.restrictedGroup`

Members of this group become restricted Gitea users.

- Type: null or string
- Default: `null`

### `sso.scopes`

Scopes Gitea requests.

- Type: list of string
- Default:

  ```nix
  [
    "openid"
    "email"
    "profile"
  ]
  ```

### `sso.skipLocalTwoFactor`

Don't ask for Gitea's own 2FA after signing in through this source; the provider handles MFA.

- Type: boolean
- Default: `true`
