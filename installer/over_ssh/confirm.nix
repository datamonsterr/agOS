# In both installed bases. It does nothing on a machine that was not installed over SSH.
{ pkgs, ... }:
let
  # Without the tools of the config: it can have others, or none.
  path = [
    pkgs.bash
    pkgs.curl
    pkgs.grub2
    pkgs.iproute2
    pkgs.jq
    "/run/current-system/sw"
  ];
  alive = time: interval: probes: ''
    ${pkgs.procps}/bin/sysctl -q net.ipv4.tcp_keepalive_time=${time} net.ipv4.tcp_keepalive_intvl=${interval} net.ipv4.tcp_keepalive_probes=${probes}
  '';
in
{
  # A new base writes a new boot menu, and the way back to the installer is in the one of now.
  systemd.services.agos-update.unitConfig.ConditionPathExists = "!/.agos-remote/confirm";
  systemd.services.agos-way-in = {
    description = "Restart when nobody can get in, while the installer is still on the disk";
    wantedBy = [ "multi-user.target" ];
    # A connection takes the times that are there when it begins.
    before = [ "sshd.service" ];
    unitConfig.ConditionPathExists = "/.agos-remote/confirm";
    restartIfChanged = false;
    stopIfChanged = false;
    inherit path;
    preStart = alive "60" "20" "6";
    script = ''
      ${builtins.readFile ./reach.sh}
      ${builtins.readFile ./way-in.sh}
    '';
    # As the kernel has them by itself.
    postStop = alive "7200" "75" "9";
  };
  systemd.services.agos-confirm = {
    description = "Show that this machine works, or give way to the installer";
    # With UEFI, systemd says that a start was good when it reaches this target.
    requiredBy = [ "boot-complete.target" ];
    before = [ "boot-complete.target" ];
    wantedBy = [ "multi-user.target" ];
    unitConfig.ConditionPathExists = "/.agos-remote/confirm";
    restartIfChanged = false;
    stopIfChanged = false;
    inherit path;
    serviceConfig = {
      Type = "oneshot";
      TimeoutStartSec = "infinity";
    };
    script = ''
      ${builtins.readFile ./reach.sh}
      ${builtins.readFile ./confirm.sh}
    '';
  };
}
