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
        default = {
          key = "nixos-stratus/default";
          imports = [ self.nixosModules.gitea ];
        };
      };

      checks.x86_64-linux =
        let
          pkgs = nixpkgs.legacyPackages.x86_64-linux;
        in
        {
          docs = import ./tests/docs.nix { inherit pkgs self; };
          foundation = import ./tests/foundation.nix { inherit pkgs self; };
          gitea = import ./tests/gitea.nix { inherit pkgs self; };
        };
    };
}
