{
  description = "A suite of self-hosted apps for NixOS, with names, certificates, single sign-on and accounts already wired.";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  # The foundation, imported by every app's module: hosts get the revision
  # locked here, the one the tests run against.
  inputs.nixos-firn.url = "github:fortesoft-co/nixos-firn";
  inputs.nixos-firn.inputs.nixpkgs.follows = "nixpkgs";

  outputs =
    {
      self,
      nixpkgs,
      nixos-firn,
    }:
    let
      # An app, with the foundation under it. The keys make importing the
      # same module twice (two apps, or an app and default) harmless.
      foundation = {
        key = "nixos-stratus/foundation";
        imports = [
          nixos-firn.nixosModules.default
          ./modules/foundation
        ];
      };
      app = name: path: {
        key = "nixos-stratus/${name}";
        imports = [
          foundation
          path
        ];
      };
    in
    {
      nixosModules = {
        inherit foundation;
        gitea = app "gitea" ./modules/gitea;
        ntfy = app "ntfy" ./modules/ntfy;
        monitoring = app "monitoring" ./modules/monitoring;
        backups = app "backups" ./modules/backups;
        default = {
          key = "nixos-stratus/default";
          imports = [
            foundation
            self.nixosModules.gitea
            self.nixosModules.ntfy
            self.nixosModules.monitoring
            self.nixosModules.backups
          ];
        };
      };

      # The options reference in docs/reference, and the command that
      # writes it there: nix run .#update-reference
      packages.x86_64-linux.reference = import ./tools/reference {
        pkgs = nixpkgs.legacyPackages.x86_64-linux;
        inherit self;
      };
      apps.x86_64-linux.update-reference =
        let
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        in
        {
          type = "app";
          meta.description = "Write the options reference into docs/reference";
          program = toString (
            pkgs.writeShellScript "update-reference" ''
              set -eu
              [ -f flake.nix ] && [ -d docs ] || { echo "run this in the nixos-stratus checkout" >&2; exit 1; }
              rm -rf docs/reference
              cp -r ${self.packages.x86_64-linux.reference} docs/reference
              chmod -R u+w docs/reference
              echo "docs/reference updated"
            ''
          );
        };

      checks.x86_64-linux =
        let
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        in
        {
          docs = import ./tests/docs.nix { inherit pkgs self; };
          names = import ./tests/names.nix { inherit pkgs self; };
          foundation = import ./tests/foundation.nix { inherit pkgs self; };
          gitea = import ./tests/gitea.nix { inherit pkgs self; };
          ntfy = import ./tests/ntfy.nix { inherit pkgs self; };
          monitoring = import ./tests/monitoring.nix { inherit pkgs self; };
          backups = import ./tests/backups.nix { inherit pkgs self; };
          backups-apps = import ./tests/backups-apps.nix { inherit pkgs self; };
          backups-copies = import ./tests/backups-copies.nix { inherit pkgs self; };
          backups-zfs = import ./tests/backups-zfs.nix { inherit pkgs self; };
          backups-server = import ./tests/backups-server.nix { inherit pkgs self; };
          backups-sftp = import ./tests/backups-sftp.nix { inherit pkgs self; };
        };
    };
}
