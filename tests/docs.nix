# The docs keep up with the modules: every option appears, in backticks, in
# its module's page (docs/<app>.md), and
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
      ];
    }).options.services.stratus;

  names = map (o: o.name) (
    lib.filter (o: o.visible && !o.internal) (lib.optionAttrSetToDocList options)
  );
  # Containers (an option with options under it) are documented by their
  # leaves.
  leaves = lib.filter (n: !lib.any (m: lib.hasPrefix "${n}." m) names) names;

  # services.stratus.<app>.<rest> → the page, and how it names the option.
  entry =
    name:
    let
      parts = lib.splitString "." name;
    in
    {
      page = "${lib.elemAt parts 2}.md";
      written = lib.concatStringsSep "." (lib.drop 3 parts);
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
      ];
    };
  }
  ''
    python3 -I ${./docs.py} "$docs" ${expected}
    touch $out
  ''
