# The docs keep up with the modules: every option appears, in backticks, in
# its module's page (docs/<app>.md, or docs/foundation.md for the rest), and
# every relative link and #anchor in README.md and docs/ resolves.
# Evaluation only, no VM.
{
  pkgs,
  self,
}:
let
  inherit (pkgs) lib;

  options =
    (import "${pkgs.path}/nixos/lib/eval-config.nix" {
      system = pkgs.stdenv.hostPlatform.system;
      # Twice on purpose: an app and default together must evaluate.
      modules = [
        self.nixosModules.default
        self.nixosModules.gitea
        self.nixosModules.ntfy
        self.nixosModules.monitoring
        self.nixosModules.backups
        self.nixosModules.foundation
      ];
    }).options.services.stratus;

  names = map (o: o.name) (
    lib.filter (o: o.visible && !o.internal) (lib.optionAttrSetToDocList options)
  );
  # Containers (an option with options under it) are documented by their
  # leaves.
  leaves = lib.filter (n: !lib.any (m: lib.hasPrefix "${n}." m) names) names;

  apps = lib.attrNames (
    removeAttrs self.nixosModules [
      "default"
      "foundation"
    ]
  );

  # services.stratus.<app>.<rest> → the app's page, and how it names the
  # option; services.stratus.<rest> → the foundation's.
  entry =
    name:
    let
      parts = lib.splitString "." name;
      app = lib.elemAt parts 2;
    in
    if lib.elem app apps then
      {
        page = "${app}.md";
        written = lib.concatStringsSep "." (lib.drop 3 parts);
      }
    else
      {
        page = "foundation.md";
        written = lib.concatStringsSep "." (lib.drop 2 parts);
      };

  expected = pkgs.writeText "stratus-options.json" (builtins.toJSON (map entry leaves));
in
pkgs.runCommand "stratus-docs"
  {
    nativeBuildInputs = [ pkgs.python3 ];
    docs = lib.fileset.toSource {
      root = ../.;
      fileset = lib.fileset.unions [
        ../README.md
        ../LICENSE
        ../docs
        # Link targets for the reference.
        ../modules
        ../lib
      ];
    };
  }
  ''
    python3 -I ${./docs.py} "$docs" ${expected}
    if ! diff -r ${
      self.packages.${pkgs.stdenv.hostPlatform.system}.reference
    } "$docs/docs/reference" > reference.diff; then
      head -40 reference.diff
      echo "docs/reference is out of date: run nix run .#update-reference"
      exit 1
    fi
    touch $out
  ''
