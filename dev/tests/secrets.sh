# shellcheck shell=bash disable=SC2034,SC2154
# Secret Service (U37) in a real VM using oo7-server as a home user service.
builds=(oo7-server libsecret strace^out)
# shellcheck source=dev/tests/home-session.bash
. dev/tests/home-session.bash

oo7_unit=''
word_file=''
keyring_file=''
st_bin=''
strace_bin=''
stored_val=''
stored_gh=''

secret_body() {
  cat <<'EOF'
namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.services = [secret_service()]
    h
}
EOF
}

find_unit() {
  oo7_unit=$(in_vm '
    set -eu
    match=$(grep -l "oo7-daemon" /run/systemd/user/*.service 2>/dev/null | head -n 1 || true)
    if [[ -z $match ]]; then
      echo "no user unit runs oo7-daemon" >&2
      ls -la /run/systemd/user 2>/dev/null || true
      exit 1
    fi
    basename "$match"
  ' </dev/null) || return
  [[ -n $oo7_unit ]] || { echo "empty oo7 unit name"; return 1; }
}

wait_for_bus() {
  in_vm '
    set -eu
    unit='"$oo7_unit"'
    for _ in $(seq 1 60); do
      if busctl --user status org.freedesktop.secrets >/dev/null 2>&1; then
        echo BUS_READY
        exit 0
      fi
      sleep 0.1
    done
    echo "org.freedesktop.secrets did not appear on session bus"
    systemctl --user status "$unit" --no-pager || true
    journalctl --user-unit "$unit" --no-pager -n 30 -o cat || true
    exit 1
  ' </dev/null
}

find_word_and_keyring() {
  local info
  info=$(in_vm '
    set -eu
    word=$(find ~/.local/state ~/.local/share ~/.config -maxdepth 3 -type f -perm 0600 \
      ! -path "*/keyrings/*" ! -path "*/agos/*" ! -path "*/agos-box/*" ! -path "*/gh/*" ! -path "*/codex/*" ! -path "*/claude/*" \
      ! -name ".*" 2>/dev/null | head -n 1 || true)
    if [[ -z $word ]]; then
      word=$(find ~/.local/state ~/.local/share ~/.config -maxdepth 3 -type f -perm 0600 \
        ! -name "login.keyring" ! -path "*/agos/*" ! -path "*/agos-box/*" ! -path "*/gh/*" ! -path "*/codex/*" ! -path "*/claude/*" 2>/dev/null | head -n 1 || true)
    fi
    if [[ -z $word ]]; then
      echo "could not find 0600 random word file in ~/.local/state, ~/.local/share or ~/.config" >&2
      find ~/.local/state ~/.local/share -maxdepth 3 -ls 2>/dev/null || true
      exit 1
    fi
    kr=$(find ~/.local/share/keyrings ~/.local/state -maxdepth 4 -type f -name "login.keyring" 2>/dev/null | head -n 1 || true)
    printf "WORD=%s\nKEYRING=%s\n" "$word" "$kr"
  ' </dev/null) || return
  word_file=$(sed -n 's/^WORD=//p' <<<"$info")
  keyring_file=$(sed -n 's/^KEYRING=//p' <<<"$info")
  [[ -n $word_file ]] || { echo "word file path empty: $info"; return 1; }
}

secret_tool_fails_without_service() {
  apply_session "$(user_svc_body '' '')" || return
  local out rc=0
  out=$(in_vm "printf 'probe' | '$st_bin' store --label=pre app agos-pre" </dev/null 2>&1) || rc=$?
  if ((rc == 0)); then
    echo "secret-tool unexpectedly succeeded without secret_service"
    return 1
  fi
  if ! grep -qE "org\.freedesktop\.secrets|The name is not activatable" <<<"$out"; then
    echo "secret-tool failed for an unexpected reason (rc=$rc): $out"
    return 1
  fi
}

sigkill_while_making_word() {
  apply_session "$(secret_body)" || return
  find_unit || return
  wait_for_bus || return
  find_word_and_keyring || return

  check_vm SIGKILL_RECOVER_OK '
    set -eu
    unit='"$oo7_unit"'
    word='"$word_file"'
    st='"$st_bin"'
    strace='"$strace_bin"'
    word_dir=$(dirname "$word")
    kr_dir=~/.local/share/keyrings

    systemctl --user stop "$unit"
    rm -rf "$word" "$kr_dir"
    if [[ -e $word ]]; then echo "failed to remove word file before SIGKILL test"; exit 1; fi

    orig=$(grep "^ExecStart=" "/run/systemd/user/$unit" | head -n 1 | sed "s/^ExecStart=//")
    if [[ -z $orig ]]; then echo "no ExecStart= found in /run/systemd/user/$unit"; exit 1; fi
    drop_dir="$HOME/.config/systemd/user/$unit.d"
    log=/tmp/agos-u37-sigkill.log
    rm -f "$log"
    mkdir -p "$drop_dir"
    cat >"$drop_dir/zz-test-sigkill.conf" <<EOF
[Service]
Restart=no
ExecStart=
ExecStart=$strace -f -s 4096 -e trace=openat,fsync,fdatasync,sync,syncfs,rename,renameat,renameat2,chmod,fchmod -e inject=fsync,fdatasync,sync,syncfs:signal=SIGKILL -o $log $orig
EOF
    cleanup() {
      rm -f "$drop_dir/zz-test-sigkill.conf"
      rmdir "$drop_dir" 2>/dev/null || true
      systemctl --user daemon-reload || true
    }
    trap cleanup EXIT
    systemctl --user daemon-reload
    systemctl --user reset-failed "$unit" 2>/dev/null || true
    systemctl --user start "$unit" || true
    for _ in $(seq 1 50); do
      st_now=$(systemctl --user show -P ActiveState "$unit")
      if [[ $st_now != active && $st_now != activating ]]; then break; fi
      sleep 0.1
    done
    st_now=$(systemctl --user show -P ActiveState "$unit")
    if [[ $st_now == active || $st_now == activating ]]; then
      echo "unit stayed $st_now under SIGKILL injection during sync"
      systemctl --user stop "$unit" || true
      cat "$log" 2>/dev/null || true
      exit 1
    fi
    if ! grep -q "killed by SIGKILL" "$log"; then
      echo "strace did not kill word generation at fsync/fdatasync/sync/syncfs:"
      cat "$log" 2>/dev/null || true
      exit 1
    fi
    if ! grep -qF "$word_dir" "$log"; then
      echo "word generation did not write inside $word_dir:"
      cat "$log" 2>/dev/null || true
      exit 1
    fi
    if [[ -e $word ]]; then
      echo "final word file appeared even though sync received SIGKILL"
      ls -la "$word_dir"
      cat "$log" 2>/dev/null || true
      exit 1
    fi

    cleanup
    trap - EXIT
    systemctl --user reset-failed "$unit" 2>/dev/null || true
    systemctl --user start "$unit"
    for _ in $(seq 1 60); do
      if busctl --user status org.freedesktop.secrets >/dev/null 2>&1; then break; fi
      sleep 0.1
    done
    if ! busctl --user status org.freedesktop.secrets >/dev/null 2>&1; then
      echo "oo7-daemon did not start cleanly after SIGKILL"
      journalctl --user-unit "$unit" --no-pager -n 30 -o cat || true
      exit 1
    fi
    if [[ ! -s $word ]]; then
      echo "word file missing or empty after recovery start"
      exit 1
    fi
    if [[ $(stat -c "%a %U" "$word") != "600 agent" ]]; then
      echo "word file mode/owner wrong after recovery: $(stat -c "%a %U" "$word")"
      exit 1
    fi
    tok="recover-$((6 * 7))"
    printf "%s" "$tok" | "$st" store --label="u37-recover" app u37-recover
    got=$("$st" lookup app u37-recover)
    if [[ $got != "$tok" ]]; then
      echo "secret-tool lookup mismatch after recovery: got=[$got] want=[$tok]"
      exit 1
    fi
    rm -f "$log"
    echo SIGKILL_RECOVER_OK
  '
}

word_and_daemon_setup() {
  find_unit || return
  find_word_and_keyring || return
  check_vm SETUP_OK '
    set -eu
    unit='"$oo7_unit"'
    word='"$word_file"'
    st='"$st_bin"'
    systemctl --user is-active "$unit"
    busctl --user status org.freedesktop.secrets >/dev/null
    alias_path=$(busctl --user call org.freedesktop.secrets /org/freedesktop/secrets org.freedesktop.Secret.Service ReadAlias s default)
    echo "default alias: $alias_path"
    if [[ $alias_path != *"/org/freedesktop/secrets/collection/login"* ]]; then
      echo "expected default collection login, got: $alias_path"
      exit 1
    fi
    if [[ $word == /run/* || $word == /tmp/* ]]; then
      echo "word file must survive restart, not live in $word"
      exit 1
    fi
    if [[ $(stat -c "%a %U" "$word") != "600 agent" ]]; then
      echo "expected 600 agent on $word, got $(stat -c "%a %U" "$word")"
      exit 1
    fi
    size=$(stat -c "%s" "$word")
    if ((size < 16)); then
      echo "word file too short ($size bytes)"
      exit 1
    fi
    if ! grep -q "oo7-daemon" "/run/systemd/user/$unit"; then
      echo "unit does not run oo7-daemon"
      exit 1
    fi
    if grep -qE "^(After=.*(network\.target|agos-home\.service)|WorkingDirectory=|Slice=agos\.slice)" "/run/systemd/user/$unit"; then
      echo "unexpected machine-unit directive in user unit"
      exit 1
    fi
    if [[ ! -s ~/.local/share/keyrings/v1/login.keyring ]]; then
      printf "init-%s" "$((6 * 7))" | "$st" store --label="u37-init" app u37-init
    fi
    if [[ ! -s ~/.local/share/keyrings/v1/login.keyring ]]; then
      echo "login.keyring was not created under ~/.local/share/keyrings/v1/"
      exit 1
    fi
    echo SETUP_OK
  ' || return
  find_word_and_keyring
}

word_kept_with_keyring() {
  find_unit || return
  find_word_and_keyring || return
  [[ -n $keyring_file ]] || { echo "no login.keyring found before word_kept_with_keyring"; return 1; }
  check_vm WORD_KEPT_OK '
    set -eu
    unit='"$oo7_unit"'
    word='"$word_file"'
    kr='"$keyring_file"'
    st='"$st_bin"'

    val="kept-$((7 * 6))-$(date +%s%N)"
    printf "%s" "$val" | "$st" store --label="u37-kept" app u37-kept
    inode_before=$(stat -c "%i" "$word")
    hash_before=$(sha256sum "$word" | awk "{print \$1}")

    systemctl --user restart "$unit"
    for _ in $(seq 1 60); do
      if busctl --user status org.freedesktop.secrets >/dev/null 2>&1; then break; fi
      sleep 0.1
    done
    inode_after=$(stat -c "%i" "$word")
    hash_after=$(sha256sum "$word" | awk "{print \$1}")
    if [[ $inode_before != "$inode_after" || $hash_before != "$hash_after" ]]; then
      echo "word file changed on restart: inode $inode_before->$inode_after"
      exit 1
    fi
    got=$("$st" lookup app u37-kept)
    if [[ $got != "$val" ]]; then
      echo "secret lost across service restart"
      exit 1
    fi

    # Opposite: remove the word while login.keyring exists. It must never generate a new word.
    saved=$(mktemp ~/.local/state/u37-saved.XXXXXX)
    mv "$word" "$saved"
    trap "mv -f \"$saved\" \"$word\" 2>/dev/null || true; systemctl --user restart \"$unit\" || true" EXIT
    systemctl --user stop "$unit"
    systemctl --user reset-failed "$unit" 2>/dev/null || true
    systemctl --user start "$unit" 2>/dev/null || true
    sleep 0.5
    if [[ -e $word ]]; then
      echo "word file was regenerated even though keyring $kr exists"
      rm -f "$word"
      mv "$saved" "$word"
      exit 1
    fi

    mv "$saved" "$word"
    trap - EXIT
    systemctl --user reset-failed "$unit" 2>/dev/null || true
    systemctl --user restart "$unit"
    for _ in $(seq 1 60); do
      if busctl --user status org.freedesktop.secrets >/dev/null 2>&1; then break; fi
      sleep 0.1
    done
    got2=$("$st" lookup app u37-kept)
    if [[ $got2 != "$val" ]]; then
      echo "restoring original word failed to unlock keyring"
      exit 1
    fi
    echo WORD_KEPT_OK
  '
}

logins_survive_restart() {
  find_unit || return
  find_word_and_keyring || return
  local boot_before boot_after
  stored_val="u37-secret-$((6 * 7))-$(date +%s%N)"
  stored_gh="u37-gh-login-$((7 * 6))-$(date +%s%N)"
  boot_before=$(in_vm cat /proc/sys/kernel/random/boot_id </dev/null) || return

  check_vm STORED_OK '
    set -eu
    st='"$st_bin"'
    val='"$stored_val"'
    tok='"$stored_gh"'
    kr='"$keyring_file"'

    printf "%s" "$val" | "$st" store --label="u37-restart" app u37-restart user agent
    mkdir -p ~/.config/gh
    cat >~/.config/gh/hosts.yml <<EOF
github.com:
    git_protocol: https
    users:
        octotest:
    user: octotest
EOF
    printf "%s" "$tok" | "$st" store --label="gh:github.com" service gh:github.com username octotest

    got_val=$("$st" lookup app u37-restart user agent)
    if [[ $got_val != "$val" ]]; then
      echo "secret-tool lookup mismatch before restart"
      exit 1
    fi
    got_gh=$(gh auth token --hostname github.com --no-refresh)
    if [[ $got_gh != "$tok" ]]; then
      echo "gh auth token mismatch before restart"
      exit 1
    fi
    if grep -rqF "$tok" ~/.config/gh; then
      echo "gh token was stored in plain text under ~/.config/gh"
      exit 1
    fi
    if grep -aqF "$val" "$kr"; then
      echo "secret-tool value appeared in plain text inside keyring"
      exit 1
    fi
    sync -f ~
    echo STORED_OK
  ' || return

  halt
  up "$(<"$state/vm")" || return
  boot_after=$(in_vm cat /proc/sys/kernel/random/boot_id </dev/null) || return
  if [[ -z $boot_after || $boot_after == "$boot_before" ]]; then
    echo "VM did not restart: boot_id $boot_before -> $boot_after"
    return 1
  fi

  wait_for_bus || return
  check_vm U37_RESTART_OK '
    set -eu
    st='"$st_bin"'
    val='"$stored_val"'
    tok='"$stored_gh"'
    kr='"$keyring_file"'

    got_val=$("$st" lookup app u37-restart user agent)
    if [[ $got_val != "$val" ]]; then
      echo "secret-tool lookup after restart did not return stored value"
      exit 1
    fi
    got_gh=$(gh auth token --hostname github.com --no-refresh)
    if [[ $got_gh != "$tok" ]]; then
      echo "gh auth token after restart did not return stored login"
      exit 1
    fi
    if grep -rqF "$tok" ~/.config/gh; then
      echo "gh token appeared in plain text under ~/.config/gh after restart"
      exit 1
    fi
    if grep -aqF "$val" "$kr"; then
      echo "secret-tool value appeared in plain text inside keyring after restart"
      exit 1
    fi
    echo U37_RESTART_OK
  '
}

not_in_box() {
  check_vm BOX_ISOLATED_OK '
    set -eu
    st='"$st_bin"'
    val='"$stored_val"'
    # Opposite: on the machine outside the box, Secret Service answers.
    got=$("$st" lookup app u37-restart user agent)
    if [[ $got != "$val" ]]; then
      echo "secret-tool failed outside box before checking box"
      exit 1
    fi
    mkdir -p ~/dev/app
    cd ~/dev/app
    if [[ ! -d .git ]]; then
      git init -q
      git config user.name "An Agent"
      git config user.email agent@example.org
      git commit -q --allow-empty -m start
    fi
    rc=0
    out=$(agos box run -- "$st" lookup app u37-restart user agent </dev/null 2>&1) || rc=$?
    if ((rc == 0)); then
      echo "Secret Service was reachable inside a box"
      agos box rm || true
      exit 1
    fi
    if grep -qF "$val" <<<"$out"; then
      echo "stored secret leaked inside a box"
      agos box rm || true
      exit 1
    fi
    if ! grep -qE "org\.freedesktop\.secrets|The name is not activatable|Cannot autolaunch|Cannot spawn a message bus|Could not connect|No address" <<<"$out"; then
      echo "unexpected box error (rc=$rc): $out"
      agos box rm || true
      exit 1
    fi
    if agos box run -- test -S /run/user/1000/bus </dev/null 2>/dev/null; then
      echo "host session bus socket is exposed inside a box"
      agos box rm || true
      exit 1
    fi
    agos box rm || true
    echo BOX_ISOLATED_OK
  '
}

undo_and_restore() {
  apply_session "$(user_svc_body '' '')" || return
  check_vm UNDONE_OK '
    set -eu
    st='"$st_bin"'
    word='"$word_file"'
    kr='"$keyring_file"'
    rc=0
    out=$("$st" lookup app u37-restart user agent 2>&1) || rc=$?
    if ((rc == 0)); then
      echo "secret-tool still answered after removing secret_service"
      exit 1
    fi
    if ! grep -qE "org\.freedesktop\.secrets|The name is not activatable" <<<"$out"; then
      echo "unexpected error after removing secret_service (rc=$rc): $out"
      exit 1
    fi
    if [[ ! -s $word || ! -s $kr ]]; then
      echo "removing secret_service deleted word or keyring"
      exit 1
    fi
    echo UNDONE_OK
  ' || return
  undo_within 1 || return
  wait_for_bus || return
  check_vm RESTORED_OK '
    set -eu
    st='"$st_bin"'
    val='"$stored_val"'
    tok='"$stored_gh"'
    got_val=$("$st" lookup app u37-restart user agent)
    if [[ $got_val != "$val" ]]; then
      echo "secret-tool value lost after undo"
      exit 1
    fi
    got_gh=$(gh auth token --hostname github.com --no-refresh)
    if [[ $got_gh != "$tok" ]]; then
      echo "gh login lost after undo"
      exit 1
    fi
    echo RESTORED_OK
  '
}

tests() {
  know "${built[@]}" || return
  st_bin="${built[1]}/bin/secret-tool"
  strace_bin="${built[2]}/bin/strace"
  in_vm 'mkdir -p ~/.local/state' </dev/null || return
  expect - "secret-tool fails before secret_service is added" secret_tool_fails_without_service
  expect - "SIGKILL while making the word leaves the next start working" sigkill_while_making_word
  expect - "secret_service creates a 0600 random word atomically and starts oo7-daemon" word_and_daemon_setup
  expect - "the word is never made again while a keyring exists" word_kept_with_keyring
  expect U37 "secret-tool and gh keep their logins across a restart without a password" logins_survive_restart
  expect - "the Secret Service is not reachable inside a box" not_in_box
  expect - "removing secret_service stops it and keeps the keyring until it returns" undo_and_restore
}
