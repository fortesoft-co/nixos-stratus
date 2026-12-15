# The foundation

`nixosModules.foundation` · options under `services.stratus`

Every app brings this in; set it up once per host. It turns on
[nixos-firn](https://github.com/fortesoft-co/nixos-firn) with stratus's
defaults: names on your LAN, certificates, and Authentik with MFA. No app is
turned on with it: each has its own `enable`.

```nix
{
  security.acme = {
    acceptTerms = true;
    defaults.email = "admin@example.com";
  };

  services.stratus = {
    enable = true;
    domain = "example.com";
    address = "192.168.1.10";
    secrets.generate = true;
  };

  # Certificates: your DNS host's API token (Cloudflare here).
  services.firn.tunnelConfig.cloudflare.dnsTokenFile = "/run/secrets/cloudflare-dns";

  # The admin you sign in as, and the first one Authentik makes.
  services.firn.authentik = {
    users.firn_admin.passwordFile = "/run/secrets/firn-admin";
    bootstrap = {
      email = "admin@example.com";
      passwordFile = "/run/secrets/authentik-admin";
    };
  };
}
```

Then `https://auth.example.com` answers on your LAN, with a certificate, and
asks everyone for a second factor.

## Names

Each app is `<app>.<domain>`, and Authentik is `auth.<domain>`, whether it's
public or not. firn's DNS answers each of those names on your LAN with
`address`, so LAN traffic stays on the LAN. Point your LAN's devices at this
host for DNS (or your router at it, for the domain).

## Certificates

Every name gets a real certificate through ACME's DNS challenge, LAN-only names
too, so no port has to be open. That needs an API token for your DNS host, and
the build stops without one:

- **Cloudflare:** `services.firn.tunnelConfig.cloudflare.dnsTokenFile`, a token
  with Zone › DNS › Edit and Zone › Zone › Read.
- **Anyone else** of [lego's DNS providers](https://go-acme.github.io/lego/dns/):
  ```nix
  services.firn.web.acme = {
    dnsProvider = "desec";
    dnsCredentials.DESEC_TOKEN = "/run/secrets/desec";
  };
  ```

## Public apps

An app with `public = true` is reachable from the internet under the same name,
through a Cloudflare tunnel, with no port open on your side. Once any app is
public, Authentik's login is public too, on `auth.<domain>` (its admin interface
stays LAN-only), and the build asks for the tunnel's credentials:

```nix
services.firn.tunnelConfig.cloudflare.tunnel = {
  accountIdFile = "/run/secrets/cloudflare-account-id";
  apiTokenFile = "/run/secrets/cloudflare-tunnel";
};
```

Nothing public, nothing to set.

## Secrets

Every secret option takes a runtime path, and a Nix store path is refused. The
secret reaches only the unit that needs it, never a command line.

Some secrets nobody ever types: they're only passed between firn and the apps.
`secrets.generate` has to be chosen:

- **`true`:** stratus makes each of them on the host, the first time it's
  needed, in `secrets.dir`, readable by root only: Authentik's secret key and
  its outposts' tokens.
- **`false`:** you provide each one, under the option the build names.

A generated secret is never replaced. If a file turns up empty, the units that
need it don't start, and the log says which file; put the value back, or
delete the file to have a new one made. A path you set yourself (say
`services.firn.authentik.secrets.AUTHENTIK_SECRET_KEY`) always wins, and
nothing is made for it.

Back `secrets.dir` up with the rest of the host's state: a new secret key signs
everyone out. With [backups](backups.md) on, it is: the `stratus` item.

Passwords people type, and API tokens for services outside the host, always
come from you.

## Where state is kept

Set `stateDir` and everything stratus keeps is in that one folder, on the disk
you choose:

```nix
services.stratus.stateDir = "/srv/stratus";
```

```
/srv/stratus/
  authentik/    Authentik's files (its database is in PostgreSQL)
  app-access/   who each app has blocked
  secrets/      the generated secrets
  gitea/        each app's own folder (ntfy/, prometheus/, grafana/, …)
```

A reinstalled host with the same config and this path finds everything again.
The disk must be mounted by the host; the services wait for it. Without
`stateDir`, each is in its usual place under `/var/lib`.

With [backups](backups.md#what-stratus-backs-up) on, the foundation's state is
backed up as two items: `stratus` (the generated secrets and app-access state)
and `authentik` (Authentik's database, dumped while it runs, and its files).

## Signing in as admin

- **`firn_admin`** is the admin to sign in as, every day. Give it a password
  with `services.firn.authentik.users.firn_admin.passwordFile`; it's an initial
  password, yours to change after the first sign-in.
- **akadmin**, made by Authentik at the first start from `bootstrap`, is a
  spare.
- **Locked out?** As root on the host: `firn-users unlock firn_admin`, or
  `ak create_recovery_key 1 firn_admin` for a one-time sign-in link.

## What stratus ships

| Name | Number | |
|---|---|---|
| `stratus_monitor` | 29500 | Reads: in `stratus_monitoring_users` with [monitoring](monitoring.md#who-gets-in) on. No password, so nobody signs in as it until you give it one. [ntfy](ntfy.md#what-stratus-ships) has one of its own. |
| `stratus_git_users`, `stratus_git_admins` | 29501, 29502 | [Gitea](gitea.md#who-gets-in)'s groups. |
| `stratus_monitoring_users`, `stratus_monitoring_admins` | 29503, 29504 | [Monitoring](monitoring.md#who-gets-in)'s groups. |

Their names, IDs, numbers and groups are fixed, and the build stops if they're
changed. `stratus_monitor`'s password, email and display name are yours to set.
Each group is made with the app that uses it.

Names starting with `stratus` (any case, any separator) are kept for what
stratus ships, as names starting with `firn` are for firn: the build, the
invitation form and firn's checks refuse anyone else's. Numbers 29500-29999 are
stratus's, 29000-29499 firn's. Yours come from 20000-28999.

## Your settings win

Each value stratus sets under `services.firn` is a default. Set it there
yourself and yours is used:

```nix
services.firn.authentik.dashboard.domain = "sso.example.com";
services.firn.authentik.mfa.enforce = false;
```

What stratus turns on:

| Setting | Value |
|---|---|
| `services.firn.stateDir` | `stateDir` |
| `services.firn.dns` | on, for `domain`, answering with `address` |
| `services.firn.web` | on |
| `services.firn.authentik` | on, at `auth.<domain>` with a certificate |
| `…authentik.dashboard.publicDomain` | `auth.<domain>` once an app is public |
| `…authentik.mfa.enforce` | on |

## Options

Every option, with its type and default, and the units the foundation makes:
[the reference](reference/foundation.md).

| Option | Default | |
|---|---|---|
| `enable` | `false` | Turn the foundation on. |
| `domain` | required | Your domain: `<app>.<domain>`, `auth.<domain>`. |
| `address` | required | This host's LAN IPv4 address, for every name here. |
| `secrets.generate` | required | Make the secrets nobody types on the host. |
| `stateDir` | `null` | One folder for everything stratus keeps. |
| `secrets.dir` | `<stateDir>/secrets`, else `/var/lib/stratus/secrets` | Where they're kept. |
