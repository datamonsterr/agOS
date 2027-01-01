# shellcheck shell=bash disable=SC2154
# File replacements and folders.
# shellcheck source=dev/tests/files.bash
. dev/tests/files.bash

u4_mode_owner_text_and_defaults() {
  local part_600 part_640 part_two before
  part_600='Part { files: [File { path: "/etc/agos-file-test/secret.conf", text: "top\n", mode: "0600", owner: "agent", group: "users" }, File { path: "/etc/agos-file-test/plain.conf", text: "open\n" }, File { path: "/etc/agos-file-test/owned.conf", text: "own\n", owner: "agent" }] }'
  part_640='Part { files: [File { path: "/etc/agos-file-test/secret.conf", text: "top\n", mode: "0640", owner: "agent", group: "users" }, File { path: "/etc/agos-file-test/plain.conf", text: "open\n" }, File { path: "/etc/agos-file-test/owned.conf", text: "own\n", owner: "agent" }] }'
  part_two='Part { files: [File { path: "/etc/agos-file-test/secret.conf", text: "two\n", mode: "0640", owner: "agent", group: "users" }, File { path: "/etc/agos-file-test/plain.conf", text: "open\n" }, File { path: "/etc/agos-file-test/owned.conf", text: "own\n", owner: "agent" }] }'
  config_files "$part_600" || return
  in_vm '[[ $(stat -c "%U %G %a" /etc/agos-file-test/secret.conf) == "agent users 600" ]] &&
    [[ ! -L /etc/agos-file-test/secret.conf ]] &&
    [[ $(cat /etc/agos-file-test/secret.conf) == "top" ]] &&
    [[ $(stat -c "%U %G %a" /etc/agos-file-test/owned.conf) == "agent root 644" ]] &&
    [[ -L /etc/agos-file-test/plain.conf ]] &&
    [[ $(readlink /etc/agos-file-test/plain.conf) == /etc/static/* ]]' || return
  # Only the mode changes.
  config_files "$part_640" || return
  in_vm '[[ $(stat -c "%U %G %a" /etc/agos-file-test/secret.conf) == "agent users 640" ]]' || return
  # Only the text of a copied file changes.
  config_files "$part_two" || return
  in_vm '[[ $(cat /etc/agos-file-test/secret.conf) == "two" ]]' || return
  undo_within 1 || return
  in_vm '[[ $(cat /etc/agos-file-test/secret.conf) == "top" && $(stat -c "%a" /etc/agos-file-test/secret.conf) == "640" ]]' || return
  # Unknown owner or group and sidecar suffixes are refused before anything changes.
  before=$(system) || return
  [[ -n $before ]] || return
  ! config_files 'Part { files: [File { path: "/etc/agos-file-test/bad.conf", text: "x", mode: "0600", owner: "no_such_user" }] }' >/dev/null 2>&1 || return
  ! config_files 'Part { files: [File { path: "/etc/agos-file-test/bad.conf", text: "x", mode: "0600", group: "no_such_group" }] }' >/dev/null 2>&1 || return
  ! config_files 'Part { files: [File { path: "/etc/agos-file-test/bad.conf.mode", text: "0600" }] }' >/dev/null 2>&1 || return
  [[ $(system) == "$before" ]] || return
  config_files "" || return
  in_vm '! test -e /etc/agos-file-test/secret.conf && ! test -e /etc/agos-file-test/plain.conf'
}

u4_replace_sshd_and_logrotate() {
  local base_sshd good_sshd allow_sshd noport_sshd before
  base_sshd=$(in_vm cat /etc/ssh/sshd_config) || return
  good_sshd=$(blood_str "${base_sshd}"$'\nPort 2222\n') || return
  allow_sshd=$(blood_str "${base_sshd}"$'\nAllowUsers root\n') || return
  noport_sshd=$(blood_str "$(sed '/^Port /d' <<<"$base_sshd")"$'\nPort 2222\n') || return
  in_vm '! ss -Hlt "sport = :2222" | grep -q .' || return
  config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $good_sshd }] }" || return
  in_vm 'ss -Hlt "sport = :2222" | grep -q .' || return
  before=$(system) || return
  [[ -n $before ]] || return
  # Lock-outs are refused before the switch, not rolled back after it.
  ! config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $allow_sshd }] }" >"$state/refused" 2>&1 || return
  ! grep -q 'so this machine is back on' "$state/refused" && [[ $(system) == "$before" ]] || return
  ! config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $noport_sshd }] }" >"$state/refused" 2>&1 || return
  ! grep -q 'so this machine is back on' "$state/refused" && [[ $(system) == "$before" ]] || return
  # Replacing a base copy (logrotate.conf) without a mode makes it a symlink so text changes go live.
  config_files 'Part { files: [File { path: "/etc/logrotate.conf", text: "ours-1\n" }] }' || return
  in_vm '[[ -L /etc/logrotate.conf && $(cat /etc/logrotate.conf) == "ours-1" ]]' || return
  config_files 'Part { files: [File { path: "/etc/logrotate.conf", text: "ours-2\n" }] }' || return
  in_vm '[[ $(cat /etc/logrotate.conf) == "ours-2" ]]' || return
  config_files "" || return
  in_vm '! ss -Hlt "sport = :2222" | grep -q .'
}

file_in_the_way() {
  local before
  before=$(system) || return
  in_vm 'sudo mkdir /etc/agos-blocked && echo mine | sudo tee /etc/agos-blocked/note' || return
  ! config_files 'Part { files: [File { path: "/etc/agos-blocked", text: "new" }], services: [Service { name: "not-started", run: "touch started; exec sleep infinity" }] }' >"$state/refused" 2>&1 || return
  grep -qE 'could not|may fail' "$state/refused" && [[ $(system) == "$before" ]] &&
    in_vm 'grep -x mine /etc/agos-blocked/note && ! sudo test -e /var/lib/not-started/started'
}

u10_folder_age_and_undo() {
  local before
  in_vm 'sudo rm -rf /srv/agos-dir-test /srv/agos-dir-keep && ! test -e /srv/agos-dir-test' || return
  config_files 'folder("/srv/agos-dir-test", "agent", "0750", "2s"), folder("/srv/agos-dir-keep", "agent", "0750")' || return
  in_vm '[[ $(stat -c "%U %a" /srv/agos-dir-test) == "agent 750" ]] &&
    [[ $(stat -c "%U %a" /srv/agos-dir-keep) == "agent 750" ]] &&
    touch /srv/agos-dir-test/old /srv/agos-dir-keep/old &&
    sleep 3' || return
  # A switch only creates; it must not delete old files.
  config_files 'folder("/srv/agos-dir-test", "agent", "0750", "2s"), folder("/srv/agos-dir-keep", "agent", "0750"), Part { files: [File { path: "/etc/agos-file-test/tick", text: "1\n" }] }' || return
  in_vm 'test -e /srv/agos-dir-test/old &&
    sudo flock -n /run/agos-activate.lock systemctl start systemd-tmpfiles-clean.service &&
    test -e /srv/agos-dir-test/old &&
    touch /srv/agos-dir-test/new &&
    sudo systemctl start systemd-tmpfiles-clean.service &&
    ! test -e /srv/agos-dir-test/old &&
    test -e /srv/agos-dir-test/new &&
    test -e /srv/agos-dir-keep/old' || return
  before=$(system) || return
  ! config_files 'folder("/srv/agos-dir-bad", "agent", "0750", "0")' >/dev/null 2>&1 || return
  ! config_files 'folder("/srv/agos-dir-bad", "agent", "0750", "10")' >/dev/null 2>&1 || return
  ! config_files 'folder("/home/agent", "agent", "0700", "1d")' >/dev/null 2>&1 || return
  ! config_files 'folder("/var/lib", "root", "0755", "1d")' >/dev/null 2>&1 || return
  [[ $(system) == "$before" ]] || return
  undo_within 1 || return
  in_vm 'test -d /srv/agos-dir-test && test -e /srv/agos-dir-test/new'
}

home_folders() {
  in_vm 'mkdir -m 0700 ~/agos-private && ! test -e ~/agos-tree' || return
  config_files 'folder("/home/agent/agos-tree/shared/a", "agent", "0750"),
    folder("/home/agent/agos-tree/shared/b"), folder("/home/agent/agos-private/c"),
    folder("/home/agent/agos-tree/explicit/d"), folder("/home/agent/agos-tree/explicit", "agent", "0710")' || return
  in_vm 'bash -se' <<'SH' | grep -Fx created || return
[[ $(stat -c "%U %a" ~/agos-tree) == "agent 755" ]]
[[ $(stat -c "%U %a" ~/agos-tree/shared) == "agent 755" ]]
[[ $(stat -c "%U %a" ~/agos-tree/shared/a) == "agent 750" ]]
[[ $(stat -c "%U %a" ~/agos-tree/explicit) == "agent 710" ]]
[[ $(stat -c "%U %a" ~/agos-private) == "agent 700" ]]
touch ~/agos-tree/shared/{a,b}/mine ~/agos-tree/explicit/d/mine ~/agos-private/c/mine
echo created
SH
  undo_within 1 && in_vm 'test -f ~/agos-tree/shared/a/mine && test -f ~/agos-private/c/mine'
}

u2_sshd_part() {
  local base_sshd good_sshd bad_sshd before deny
  base_sshd=$(in_vm cat /etc/ssh/sshd_config) || return
  good_sshd=$(blood_str "${base_sshd}"$'\nPort 2223\n') || return
  config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $good_sshd }] }" || return
  in_vm 'ss -Hlt "sport = :2223" | grep -q .' || return
  before=$(system) || return
  [[ -n $before ]] || return
  for deny in 'AllowUsers no_such_user' 'DenyUsers agent' 'AllowGroups root' 'DenyGroups users' 'PubkeyAuthentication no' 'AuthorizedKeysFile none'; do
    bad_sshd=$(blood_str "$deny"$'\n'"$base_sshd"$'\n') || return
    ! config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $bad_sshd }] }" >"$state/refused" 2>&1 || return
    grep -q 'keep port 22 and public key login' "$state/refused" || { cat "$state/refused"; return 1; }
    ! grep -q 'so this machine is back on' "$state/refused" || return
  done
  [[ $(system) == "$before" ]] && in_vm 'ss -Hlt "sport = :2223" | grep -q .'
}

tests() {
  expect U4 "a file of the agent has mode, owner, group, text updates, 0644 default and refusals" u4_mode_owner_text_and_defaults
  expect U4 "replacing sshd_config adds a port, lock-outs are refused pre-switch, and logrotate becomes a link" u4_replace_sshd_and_logrotate
  expect U4 "a directory with a local file blocks a replacement before the new service starts" file_in_the_way
  expect U10 "a folder has owner and mode, 2 s age deletes only old files, bad ages and paths are refused, undo keeps it" u10_folder_age_and_undo
  expect U10 "nested home folders get writable parents and preserve existing and explicit permissions" home_folders
  expect U2 "sshd_config replacement adds a port and refuses login restrictions before switching" u2_sshd_part
}
