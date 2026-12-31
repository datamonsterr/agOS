# In both installed bases. It does nothing on a machine that was not installed over SSH.
{ config, pkgs, ... }:
{
  systemd.services.agos-confirm = {
    description = "Show that this machine works, or give way to the installer";
    # With UEFI, systemd says that a start was good when it reaches this target.
    requiredBy = [ "boot-complete.target" ];
    before = [ "boot-complete.target" ];
    wantedBy = [ "multi-user.target" ];
    unitConfig.ConditionPathExists = "/.agos-remote/confirm";
    restartIfChanged = false;
    stopIfChanged = false;
    path = [ "/run/current-system/sw" ];
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "infinity";
    };
    script = ''
      export PATH=$PATH:/run/current-system/tools/bin:${pkgs.grub2}/bin:/run/wrappers/bin
      ${builtins.readFile ./confirm.sh}
    '';
  };
}
