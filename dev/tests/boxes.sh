# shellcheck shell=bash disable=SC2034,SC2154
# Boxes: ready fast, and gone without a trace. dev/vm runs this.
builds=()
# shellcheck source=dev/tests/trace.bash
. dev/tests/trace.bash

# --- S8.1

starts_fast() {
  # A new connection to anywhere fails, so a download would too.
  in_vm sudo iptables -I OUTPUT ! -o lo -m conntrack --ctstate NEW -j REJECT
  as_agent 'for i in 1 2 3; do
      agos box rm
      start=${EPOCHREALTIME/./}
      agos box run -- true
      ms=$(((${EPOCHREALTIME/./} - start) / 1000))
      echo "start $i: $ms ms"
      ((ms <= 2000)) || bad=1
    done
    [[ -z ${bad:-} ]]'
  local result=$?
  in_vm sudo iptables -D OUTPUT ! -o lo -m conntrack --ctstate NEW -j REJECT
  return "$result"
}
uses_little_memory() {
  as_agent 'agos box run -- true; agos box list; mb=$(agos box list | cut -f2 | cut -d" " -f1); ((mb > 0 && mb <= 80))'
}
runs_without_root() {
  # Every process of the box, as the machine sees it.
  as_agent 'group=$(systemctl --user show --value -p ControlGroup "agos-box-*.service")
    pids=$(find "/sys/fs/cgroup$group" -name cgroup.procs -exec cat {} +)
    ps -o uid=,comm= -p "$(echo $pids | tr " " ,)" | tee /tmp/uids
    (($(wc -l </tmp/uids) >= 4)) && ! awk "{print \$1}" /tmp/uids | grep -x 0'
}
screen_shows_a_window() {
  as_agent 'agos box run --detach -- xterm -bg "#12ab34" -geometry 80x24+100+100
    for i in $(seq 50); do
      agos box shot /tmp/screen.ppm >/dev/null
      python3 -c "
data = open(\"/tmp/screen.ppm\", \"rb\").read()
assert data.startswith(b\"P6\"), data[:20]
found = data.count(bytes.fromhex(\"12ab34\"))
print(found, \"pixels of the window\")
raise SystemExit(found < 50000)" && break
      sleep 0.1
    done
    file "$(agos box shot)" | tee /dev/stderr | grep -q "PNG image data, 1440 x 900"
    rm /tmp/screen.ppm'
}
tools_of_the_config() { as_agent 'agos box run -- rg --version && agos box run -- git --version'; }

says_that_it_ended() {
  as_agent 'agos box run -- sleep 100 2>/tmp/message & sleep 1; agos box rm
    if wait $!; then exit 1; fi
    cat /tmp/message; grep -q "the box ended before the command did" /tmp/message; rm /tmp/message
    agos box list | grep "no boxes"; ! ls /run/user/1000/agos-box/*.lock'
}

# --- S8.5

# A box that has something in it: a file, an app and a server.
used_box() {
  as_agent 'agos box run -- sh -c "echo hello >~/file"
    agos box run --detach -- xterm
    agos box run --detach -- python3 -m http.server 3000
    sleep 1; agos box run -- curl -fsS -o /dev/null http://localhost:3000' && ! nothing_left >/dev/null
}
clean() { in_vm systemctl --user start agos-box-clean; }
last_use() { as_agent 'touch -d "-'"$1"' minutes" ~/.local/share/agos-box/live/*/used'; }

removed() { used_box && as_agent 'agos box rm' && nothing_left; }
worktree_gone() {
  as_agent 'git worktree add -q ../app-two && cd ../app-two && agos box run -- true && cd ../app && git worktree remove ../app-two && git branch -q -D app-two' &&
    ! nothing_left >/dev/null && clean && nothing_left
}
agent_killed() {
  as_agent 'systemd-run --user --quiet --collect --unit=test-agent bash -c "cd ~/dev/app; agos box run --detach -- xterm; agos box run -- sleep 1000"
    for i in $(seq 100); do agos box list | grep -q MB && agos box run -- pgrep sleep && break; sleep 0.1; done
    systemctl --user kill --signal=KILL test-agent' || return
  # It outlives the program that started it, and goes 30 minutes after the last use.
  last_use 28 && clean
  as_agent 'agos box list | grep MB' || { echo "the box ended too early"; return 1; }
  last_use 31 && clean && nothing_left
}
long_command_is_a_use() {
  as_agent '(agos box run -- sleep 3 && echo done >/tmp/long) & sleep 1.5
    touch -d "-31 minutes" ~/.local/share/agos-box/live/*/used; systemctl --user start agos-box-clean
    wait; cat /tmp/long; rm /tmp/long; agos box rm'
}
failed_start() {
  # Podman has made its mounts when it sees that the first program is not there.
  as_agent 'start=$(ls -d ~/.local/share/agos-box/*-agos-box-skeleton)/start
    mv "$start" /tmp/start
    if agos box run -- true 2>/tmp/message; then started=1; fi
    mv /tmp/start "$start"
    cat /tmp/message
    [[ -z ${started:-} ]] && grep -q "did not start" /tmp/message && rm /tmp/message' && nothing_left
}
power_cut() {
  used_box || return
  in_vm 'echo b | sudo tee /proc/sysrq-trigger' >/dev/null 2>&1
  sleep 1
  local start=$SECONDS
  until ssh_wait=2 in_vm systemctl --user is-active timers.target >/dev/null 2>&1; do ((SECONDS - start < 60)) || return 1; sleep 0.3; done
  in_vm 'uptime; for i in $(seq 50); do [[ -e /run/user/1000/agos-box/ready ]] && exit; sleep 0.2; done; echo "the timer did not run"; exit 1' && nothing_left &&
    as_agent 'agos box run -- true && agos box rm'
}

# --- S8.6

# For the scripts below: puts something in the box, and looks if it is still the same box.
marks='mark() { agos box run -- touch /tmp/mark; agos box run --detach -- xterm; }
still_there() { agos box run -- sh -c "ls /tmp/mark && pgrep -l xterm"; }
'
starter_restarts() {
  as_agent "$marks"'mkdir -p ~/.config/systemd/user
    printf "[Service]\nExecStart=/run/current-system/sw/bin/bash -lc \"cd ~/dev/app && agos box run -- true && exec sleep 1000\"\n" >~/.config/systemd/user/test-goat.service
    systemctl --user daemon-reload; systemctl --user start test-goat
    for i in $(seq 100); do agos box list | grep -q MB && break; sleep 0.1; done
    mark
    systemctl --user restart test-goat; systemctl --user daemon-reexec; sleep 1; systemctl --user stop test-goat
    rm -r ~/.config/systemd; systemctl --user daemon-reload
    still_there'
}
other_agent_cleans_up() {
  as_agent "$marks"'mark
    podman create --rootfs "$(mktemp -d)" true; podman ps -aq | grep -q .
    podman rm -af; podman system prune -af; podman system reset -f
    [[ -z $(podman ps -aq) ]]; still_there'
}
machine_changes() {
  local old
  as_agent "$marks"mark || return
  old=$(in_vm realpath /run/current-system)
  edit_to_live || { echo "the edit failed"; return 1; }
  # As a cleanup does: first the old systems, and then what nobody needs. Without the box, the same
  # command deletes it.
  as_agent "$marks"'[[ $(realpath /run/current-system) != '"$old"' ]]
    sudo nix-env -p /nix/var/nix/profiles/system --delete-generations old
    # During the trial of a change, the old system stays too.
    agos guard accept
    if nix-store --delete '"$old"'; then echo "the cleanup deleted the system of the box"; exit 1; fi
    still_there; agos box run -- rg --version
    agos box rm; nix-store --delete '"$old"
}
out_of_memory() {
  as_agent "$marks"'mark
    git worktree add -q ../app-two; cd ../app-two; agos box run --memory 300M -- true; agos box run --detach -- xterm
    agos box run -- python3 -c "all = []
while True: all.append(bytearray(b\"x\" * 10**7))" 2>/tmp/message </dev/null && exit 1
    cat /tmp/message; grep -q "agos box run --memory" /tmp/message; rm /tmp/message
    agos box list
    # Its other programs go on, and the box next to it too.
    agos box run -- pgrep -l xterm; agos box rm; cd ../app; git worktree remove ../app-two; git branch -q -D app-two; still_there'
}

tests() {
  make_project
  expect S8.1 "a box starts in 2 s, without a download" starts_fast
  expect S8.1 "it uses 80 MB or less" uses_little_memory
  expect S8.1 "it runs without root" runs_without_root
  expect S8.1 "it has a screen" screen_shows_a_window
  expect - "it has the tools of the config" tools_of_the_config
  expect - "a command says when its box ended" says_that_it_ended
  in_vm 'cd ~/dev/app && agos box rm'
  timed "start"
  expect S8.6 "a restart of what started a box does not end it" starter_restarts
  expect S8.6 "\"podman system reset\" by another agent does not end it" other_agent_cleans_up
  expect S8.6 "an update of the machine and a cleanup do not end it" machine_changes
  expect S8.6 "without memory, only the biggest program of the box ends" out_of_memory
  in_vm 'cd ~/dev/app && agos box rm'
  timed "stay"
  trace "$state/before"
  expect S8.5 "nothing is left of a box that was thrown away" removed
  expect S8.5 "nothing is left when its worktree is gone" worktree_gone
  expect S8.5 "nothing is left 30 minutes after its agent was killed" agent_killed
  expect S8.5 "a long command counts as a use" long_command_is_a_use
  expect S8.5 "nothing is left of a box that did not start" failed_start
  expect S8.5 "nothing is left after a power cut" power_cut
  timed "leave nothing behind"
}
