# How stratus sets nixos-firn's options: above firn's own defaults
# (mkDefault, 1000), below anything you set (100), so a value under
# services.firn always wins.
{ lib }:
{
  stratusDefault = lib.mkOverride 900;
}
