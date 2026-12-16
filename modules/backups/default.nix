# Backups on stratus: the generic part (generic/, usable on any NixOS
# host), stratus's wiring of it (alerts, the backup server's name), and
# its monitoring.
{
  imports = [
    ./generic
    ./stratus.nix
    ./monitoring.nix
  ];
}
