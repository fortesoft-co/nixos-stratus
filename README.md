# nixos-stratus

**stratus** */ˈstreɪtəs/* *(n.)* — the cloud that stays low, sometimes all the
way down to the ground. Most of what gets called "the cloud" is far overhead,
in somebody else's sky: you rent a piece of it, and you can't reach it. This
one is close to home, and it's yours.

Here: **S**elf-hosted **T**ech **R**eplacing **A**ll **T**hose
**U**nnecessary **S**ubscriptions.

nixos-stratus is a suite of self-hosted apps for NixOS that arrive already
working together: one account for everything, a name and a real certificate for
each app, and access decided by group. You bring the values that are yours (a
domain, a secret, who gets in) and turn an app on.

> **Status:** pre-1.0, with one app so far. Options may still change between
> commits. Tested against nixos-unstable.

## Apps

| App | Options | What it's wired to |
|---|---|---|
| [Gitea](docs/gitea.md) | `services.stratus.gitea` | A vhost with a certificate, public or LAN-only; sign-in only through Authentik, gated by group; accounts that follow the directory; git over the host's sshd |

An app's own NixOS options (`services.gitea`, …) are still there for everything
else: package, database, where its data lives. stratus only sets defaults, plus
the few settings sign-in depends on.

## The foundation

The apps need something underneath them to answer for names, certificates,
users and sign-in. That's
[nixos-firn](https://github.com/fortesoft-co/nixos-firn), a web gateway. It
comes with stratus, at the revision the apps were tested against, so there's
nothing to import or keep in step. You set it up once per host, under
`services.firn`: its
[README](https://github.com/fortesoft-co/nixos-firn#readme) shows how. Each app
you turn on here then registers itself with it.

Already importing nixos-firn on the host? Remove that import and its flake
input: two different revisions of it can't be loaded together.

## Quick start

```nix
# flake.nix
{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  inputs.nixos-stratus.url = "github:fortesoft-co/nixos-stratus";

  outputs = { nixpkgs, nixos-stratus, ... }: {
    nixosConfigurations.server = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        # Every app, all off; or pick one, e.g. nixosModules.gitea.
        nixos-stratus.nixosModules.default
        ./foundation.nix # services.firn: see The foundation
        ./apps.nix
      ];
    };
  };
}
```

```nix
# apps.nix
{
  services.stratus.gitea = {
    enable = true;
    domain = "git.lan.example.com";
    sso.clientSecretFile = "/run/secrets/gitea-oidc";
  };

  services.firn.directory.users.alice.groups = [ "git-users" "git-admins" ];
}
```

## Secrets

Every secret option takes a runtime path, and a Nix store path is refused. The
secret reaches only the unit that needs it, never a command line.

## Tests

```sh
nix flake check
```

| Check | What it proves |
|---|---|
| `gitea` | Served under its name, with nothing shown before sign-in; large pushes over HTTPS with a token; git over sshd, with the Gitea user held to its keys and other users unaffected; the Authentik client and Gitea's login source come from config; a full sign-in creates the account; someone outside the group gets none; a changed provider ID still lands on the same account; leaving the group blocks sign-in and tokens, and coming back lifts it, while an admin's block stays; every name Gitea holds is published; the client secret is on no command line |
| `docs` | Every option is in its app's page; every link resolves (no VM) |

The VM tests need KVM.

## License

[AGPL-3.0](LICENSE).
