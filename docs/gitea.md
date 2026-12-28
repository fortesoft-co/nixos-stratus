# Gitea

`nixosModules.gitea` · options under `services.stratus.gitea` ·
[options reference](reference/gitea.md)

[Gitea](https://about.gitea.com) behind nginx, at `git.<domain>`, with
sign-in through Authentik. Both come from the [foundation](foundation.md).

```nix
services.stratus.gitea = {
  enable = true;
  public = true;
};

services.firn.authentik.users.alice.groups = [
  "firn_members"
  "stratus_git_users"
  "stratus_git_admins"
];
```

With [`secrets.generate`](foundation.md#secrets), the client secret Gitea and
Authentik share is made on the host. Otherwise, set `sso.clientSecretFile`
(`openssl rand -hex 32` makes one).

Gitea's own settings stay on `services.gitea`:

```nix
services.gitea.lfs.enable = true;
```

Its folder is `gitea/` in the foundation's
[`stateDir`](foundation.md#where-state-is-kept) when that's set, else
`/var/lib/gitea`; `services.gitea.stateDir` wins over both.

## Who gets in

- **`stratus_git_users` may sign in.** Authentik checks it, then Gitea does. The
  first sign-in creates the account, under the person's ID, so it's theirs
  even if they're renamed. To let someone in, add them to the group in config
  or in Authentik, or invite them with `{"groups": ["stratus_git_users"]}`.
- **Everyone needs an email address** in Authentik: Gitea won't make an
  account without one (`services.firn.authentik.users.<name>.email`, or the
  invitation form).
- **`stratus_git_admins` are Gitea admins**, set on every sign-in. They need
  `stratus_git_users` too.
- Both groups come with stratus, with fixed numbers (29501, 29502). Rather
  your own? Set `sso.requiredGroup` and `sso.adminGroup` to groups you
  declare.
- **No passwords in Gitea.** There is no local sign-up, form or password basic
  auth; git over HTTPS uses access tokens, and SSH uses keys. Nothing is visible
  without signing in.
- **Leaving the group blocks the account**, and so does being disabled:
  sign-in, SSH keys and tokens, within minutes. Nothing is deleted, and coming
  back lifts the block (one an admin set in Gitea stays). This goes through
  firn's
  [app access](https://github.com/fortesoft-co/nixos-firn/blob/main/docs/app-access.md),
  which starts as a dry run: read `journalctl -u firn-app-access-gitea`, then
  set `services.firn.appAccess.gitea.dryRun = false`.
- **Names Gitea holds stay taken.** Someone joining can't pick the name of an
  existing Gitea account or organization.

**Break-glass:** `gitea admin` on the host works without Authentik.

Gitea reads the provider's discovery document once, at startup. It waits a while
for Authentik; if sign-in is still missing afterwards, restart Gitea.

## Git over SSH

Clones use the host's own sshd, as the `gitea` user, which gets no password,
forwarding or terminal. The tunnel doesn't carry SSH, so for a public Gitea,
clones over SSH work on the LAN, where `git.<domain>` is answered with this
host. If your sshd has `AllowGroups`, add the `gitea` user to one of them.

## Uploads

nginx sets no size limit and doesn't buffer requests. Cloudflare's tunnel does
limit request size (100 MB on its free plan), so push large files from the LAN
or over SSH.

## Backups

With [backups](backups.md#what-stratus-backs-up) on, Gitea is the `gitea` item:
its folder (repositories, LFS objects, attachments), folders moved out of it,
and a copy of its database made while Gitea runs (SQLite, or PostgreSQL when
this host made the database). `stratus-restore gitea` puts all of it back.

## Moving an existing Gitea over

- Keep `sso.name` if you already have an OIDC login source: accounts belong to
  it by name.
- Set `sso.passwordSignIn = true` until people have linked their account under
  Settings → Security → Linked accounts. Accounts are never linked by email.

## Options

Every option, with its type and default: [the reference](reference/gitea.md).

| Option | Default | |
|---|---|---|
| `enable` | `false` | Turn it on. |
| `domain` | `git.<domain>` | Name Gitea is served under, over HTTPS. |
| `public` | `false` | Same name from the internet, through the tunnel. |
| `port` | `3000` | Loopback port Gitea listens on. |
| `ssh.enable` | sshd is on | Git over the host's sshd. |
| `ssh.domain` | `domain` | Name in SSH clone URLs. |
| `sso.enable` | firn's Authentik is on | Sign-in through an OIDC provider. |
| `sso.name` | `"Authentik"` | Login source name, in the button and the callback URL. |
| `sso.callbackUrl` | read-only | Redirect URI; registered with Authentik for you. |
| `sso.clientId` | `"gitea"` | OAuth2 client ID. |
| `sso.clientSecretFile` | made on the host with `secrets.generate` | Runtime path to the client secret. |
| `sso.discoveryUrl` | firn's Authentik | OIDC discovery document. |
| `sso.discoveryWait` | `60` | Seconds Gitea's start waits for it. |
| `sso.scopes` | `openid email profile` | Scopes Gitea requests. |
| `sso.groupClaimName` | `"groups"` | Claim holding the user's groups. |
| `sso.requiredGroup` | `"stratus_git_users"` | Who may sign in. `null` = everyone with a login. |
| `sso.adminGroup` | `"stratus_git_admins"` | Who is a Gitea admin. `null` = managed in Gitea. |
| `sso.restrictedGroup` | `null` | Who is a restricted Gitea user. |
| `sso.autoRegister` | `true` | Create the account on first sign-in. |
| `sso.iconUrl` | `null` | Icon on the sign-in button. |
| `sso.skipLocalTwoFactor` | `true` | Leave MFA to the provider. |
| `sso.appAccess` | firn's Authentik is on | Keep accounts in line with who may use Gitea. |
| `sso.passwordSignIn` | `false` | Keep Gitea's password form and basic auth. |
