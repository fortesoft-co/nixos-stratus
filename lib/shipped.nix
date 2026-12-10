# Every account and group stratus ships, with its fixed values: names start
# with stratus_, numbers come from 29500-29999 (firn's are 29000-29499).
# Each is made only with the module that uses it, but its name and number
# are kept here, so no two ever share one.
{
  users.stratus_monitor = {
    id = "470442a4-ca1d-4222-8acf-ab3e79dd2748";
    uidNumber = 29500;
    groups = [ ];
  };

  groups = {
    stratus_git_users.gidNumber = 29501;
    stratus_git_admins.gidNumber = 29502;
    stratus_monitoring_users.gidNumber = 29503;
    stratus_monitoring_admins.gidNumber = 29504;
  };
}
