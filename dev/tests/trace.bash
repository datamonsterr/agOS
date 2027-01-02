# shellcheck shell=bash disable=SC2154
# For the tests of boxes: a small project, and a look at what a box leaves behind.

make_project() {
  # The daily and hourly jobs of the machine write files too, and must not start during a test.
  in_vm 'systemctl list-units --plain --no-legend "*.timer" | cut -d" " -f1 | grep -v ^agos | xargs sudo systemctl stop'
  # And agos-guard looks after the change that made this machine, with files and a network of its own.
  # A look that is under way ends first, and then the network goes, which has a lock of its own.
  in_vm 'agos guard accept && sudo flock -w 30 /run/agos-guard/locks/watch flock -w 30 /run/agos-guard/locks/outside true' || { echo "FAIL -     agos-guard does not end its look"; exit 1; }
  in_vm 'mkdir -p ~/dev/app && cd ~/dev/app && git init -q && git config --global user.name "An Agent" &&
    git config --global user.email agent@example.org && git commit -q --allow-empty -m start'
}
# Runs a script as the agent, in a worktree of that project.
as_agent() { in_vm 'set -eu; cd ~/dev/app; '"$1"; }

# Everything that a box could leave behind, also in other mount namespaces.
trace() {
  in_vm 'sudo bash -c "
    ps -eo uid=,comm= | awk \"\\\$1 >= 1000 {print \\\"process\\\", \\\$2}\"
    cat /proc/[0-9]*/mounts 2>/dev/null | grep agos-box | sed \"s/^/mount /\"
    ss -Hlntu | awk \"{print \\\"port\\\", \\\$1, \\\$5}\"
    ls /run/user/1000/netns 2>/dev/null | sed \"s/^/network /\"
    find / /run /tmp -xdev \\( -path /nix -o -path /var/log -o -path /run/log -o -path /run/systemd -o -path /run/udev -o -path /proc \\) -prune -o -print | sed \"s/^/file /\"
  "' | sort -u >"$1"
}
# What is there now, and was not there before the first box of this test. The caches of the package
# managers belong to the machine, and boxes only use them.
nothing_left() {
  trace "$state/now"
  [[ $(wc -l <"$state/now") -gt 100 ]] || { echo "the trace is empty"; return 1; }
  # The programs of the trace itself come and go, and systemd makes new folders after a restart.
  comm -13 "$state/before" "$state/now" | grep -vE '^process (awk|bash|cat|find|grep|ls|ps|sed|sort|ss|sshd-.*|sudo|\(sd-pam\))$|^file (/run/sudo|/home/agent/\.npm/|(/home/agent|/root)/\.cache(/(electron|ms-playwright|nix|pip|uv)(/|$)|$)|/var/\.updated|(/var)?/tmp/(systemd-private-|\.[A-Z0-9a-z]+-unix$))' >"$state/left"
  cat "$state/left"
  [[ ! -s $state/left ]]
}
