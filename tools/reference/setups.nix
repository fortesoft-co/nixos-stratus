# A host that turns on everything stratus has, for the reference's lists of
# units and commands. Evaluated only, never built.
{ self }:
{
  declared = {
    imports = [ self.nixosModules.default ];

    boot.loader.grub.enable = false;
    fileSystems."/" = {
      device = "/dev/sda";
      fsType = "ext4";
    };
    system.stateVersion = "26.05";

    services.stratus = {
      enable = true;
      domain = "example.com";
      address = "192.168.1.10";
      secrets.generate = true;
    };
    services.firn.tunnelConfig.cloudflare.dnsTokenFile = "/run/secrets/cloudflare";
    services.stratus.ntfy.enable = true;
    services.stratus.monitoring.enable = true;
    services.stratus.backups = {
      enable = true;
      recoveryKeyFile = "/run/secrets/backup-recovery";
      destinations.usb.repository = "/mnt/backup/restic";
      items.documents.paths = [ "/srv/documents" ];
    };
  };
}
