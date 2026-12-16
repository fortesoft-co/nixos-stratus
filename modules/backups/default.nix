# Backups on stratus: the generic part (generic/, usable on any NixOS
# host), and stratus's wiring of it (alerts, monitoring).
{
  imports = [
    ./generic
    ./stratus.nix
  ];
}
