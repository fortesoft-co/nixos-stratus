# Gitea

`nixosModules.gitea` · options under `services.stratus.gitea`

[Gitea](https://about.gitea.com) behind nginx, with sign-in through
Authentik. Both come from the [foundation](../README.md#the-foundation).

```nix
services.stratus.gitea = {
  enable = true;
  domain = "git.example.com";
  public = true;
  sso.clientSecretFile = "/run/secrets/gitea-oidc"; # e.g. openssl rand -hex 32
};

services.firn.directory.users.alice.groups = [ "git-users" "git-admins" ];
```

Gitea's own settings stay on `services.gitea`:

```nix
services.gitea = {
  stateDir = "/srv/gitea";
  lfs.enable = true;
};
```

## Who gets in

- **`git-users` may sign in.** Authentik checks it, then Gitea does. The first
  sign-in creates the account. To let someone in, add them to the group in the
  directory, or invite them with `{"groups": ["git-users"]}`.
- **`git-admins` are Gitea admins**, set on every sign-in. They need `git-users`
  too.
- **No passwords in Gitea.** There is no local sign-up, form or password basic
  auth; git over HTTPS uses access tokens, and SSH uses keys. Nothing is visible
  without signing in.
- **Leaving the group blocks the account**: sign-in, SSH keys and tokens, within
  10 minutes. Nothing is deleted. This goes through firn's
  [accounts](https://github.com/fortesoft-co/nixos-firn/blob/main/docs/accounts.md),
  which starts as a dry run: read `journalctl -u firn-accounts-gitea`, then set
  `services.firn.accounts.gitea.dryRun = false`.

**Break-glass:** `gitea admin` on the host works without Authentik.

Gitea reads the provider's discovery document once, at startup. It waits a while
for Authentik; if sign-in is still missing afterwards, restart Gitea.

## Git over SSH

Clones use the host's own sshd, as the `gitea` user, which gets no password,
forwarding or terminal. An HTTP tunnel doesn't carry SSH, so clone URLs use the
LAN name (`ssh.domain`). If your sshd has `AllowGroups`, add the `gitea` user to
one of them.

## Uploads

nginx sets no size limit and doesn't buffer requests. Cloudflare's tunnel does
limit request size (100 MB on its free plan), so push large files from the LAN
or over SSH.

## Moving an existing Gitea over

- Keep `sso.name` if you already have an OIDC login source: accounts belong to
  it by name.
- Set `sso.passwordSignIn = true` until people have linked their account under
  Settings → Security → Linked accounts. Accounts are never linked by email.

## Options

| Option | Default | |
|---|---|---|
| `enable` | `false` | Turn it on. |
| `domain` | required | Name Gitea is served under, over HTTPS. |
| `public` | `false` | Same name from the internet, through firn's tunnel. |
| `port` | `3000` | Loopback port Gitea listens on. |
| `ssh.enable` | sshd is on | Git over the host's sshd. |
| `ssh.domain` | `gitea.<internal zone>`, else `domain` | Name in SSH clone URLs. |
| `sso.enable` | firn's Authentik is on | Sign-in through an OIDC provider. |
| `sso.name` | `"Authentik"` | Login source name, in the button and the callback URL. |
| `sso.callbackUrl` | read-only | Redirect URI; registered with firn's Authentik for you. |
| `sso.clientId` | `"gitea"` | OAuth2 client ID. |
| `sso.clientSecretFile` | required | Runtime path to the client secret. |
| `sso.discoveryUrl` | firn's Authentik | OIDC discovery document. |
| `sso.discoveryWait` | `60` | Seconds Gitea's start waits for it. |
| `sso.scopes` | `openid email profile` | Scopes Gitea requests. |
| `sso.groupClaimName` | `"groups"` | Claim holding the user's groups. |
| `sso.requiredGroup` | `"git-users"` | Who may sign in. `null` = everyone with a login. |
| `sso.adminGroup` | `"git-admins"` | Who is a Gitea admin. `null` = managed in Gitea. |
| `sso.restrictedGroup` | `null` | Who is a restricted Gitea user. |
| `sso.autoRegister` | `true` | Create the account on first sign-in. |
| `sso.iconUrl` | `null` | Icon on the sign-in button. |
| `sso.skipLocalTwoFactor` | `true` | Leave MFA to the provider. |
| `sso.accounts` | firn's directory is on | Keep accounts in line with the directory. |
| `sso.passwordSignIn` | `false` | Keep Gitea's password form and basic auth. |
