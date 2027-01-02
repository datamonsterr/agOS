# Checks this machine and prints every result, also after a failure. Needs root.
# Each line: ok or FAIL, the ID in SPEC.md (or -), the name, the time.
#   agos-check         a few seconds, safe at any time. The updater relies on it
#   agos-check --all   also starts a container and lets a program run out of memory
[[ $EUID == 0 ]] || exec sudo -n "$0" "$@"
export LC_ALL=C
# Not in /tmp: agents fill that disk, and a check that cannot write must not pass.
out=$(mktemp -d -p /run)
trap 'rm -rf "$out"' EXIT

as_agent() { timeout 30 runuser -l agent -c "$1"; }

# With "ssh: false", sshd does not run at all.
ssh_is_off() { [[ /run/current-system/units/sshd.service -ef /dev/null ]]; }
ssh_refuses_passwords() {
  local reply
  if ssh_is_off; then
    reply=$(ss -Hltnp 'sport = :22')
    echo "$reply"
    [[ -z $reply ]]
    return
  fi
  # A user slice can deny even localhost. Test the machine's SSH server outside that slice.
  if [[ $(</proc/self/cgroup) == */user.slice/* ]]; then
    systemd-run --quiet --collect --wait --pipe -- "$0" --answers
    return
  fi
  # Ignore user and system SSH configs so a profile Host * block cannot break or execute as root.
  reply=$(ssh -F none -o BatchMode=yes -o PubkeyAuthentication=no -o ConnectTimeout=5 -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null agent@localhost true 2>&1) && return 1
  echo "$reply"
  grep -q 'Permission denied (publickey)' <<<"$reply"
}
sudo_without_password() { [[ $(as_agent 'sudo -n id -u') == 0 ]]; }
tools_start() {
  # A system with a config has the list of its tools. Without the list, this would test nothing.
  [[ -e /run/current-system/agos/tools || ! -e /run/current-system/base ]] || { echo "there is no list of the tools"; return 1; }
  # Unlike mcp list, features list reads the config without connecting to servers.
  # shellcheck disable=SC2016
  as_agent 'cd /tmp
  codex_settings() {
    local rules=/etc/codex/rules/profile.rules
    timeout 6 codex features list </dev/null >/dev/null || { echo "codex features list failed"; return 1; }
    if [[ -f $rules ]]; then
      timeout 6 codex execpolicy check --rules "$rules" true </dev/null >/dev/null ||
        { echo "codex execpolicy check failed"; return 1; }
    fi
  }
  for tool in $(cat /run/current-system/agos/tools) blood; do
    (
      if [[ $tool == codex ]]; then
        # Codex quotes the failing line. Only a failure without user settings is safe to print.
        if ! codex_settings >/dev/null 2>&1; then
          clean=$(mktemp -d) || { echo "could not check Codex without user settings"; exit 1; }
          if error=$(CODEX_HOME="$clean" codex_settings 2>&1); then
            echo "Warning: Codex works without the user settings. Check ~/.codex/config.toml." >&3
          else
            echo "$error"
          fi
          rm -rf -- "$clean"
        fi
        exit
      fi
      for ask in --version -V -v --help; do timeout 15 "$tool" $ask </dev/null >/dev/null 2>&1 && exit; done
      echo "does not start: $tool"
    ) &
  done
  keys=/run/current-system/home/agents/mcp-keys
  if [[ -f $keys ]]; then
    while read -r server variable _extra; do
      [[ $variable =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
      # Only exported variables reach the programs, even if a shell variable has the same name.
      [[ -n ${!variable-} && ${!variable@a} == *x* ]] || echo "MCP server $server needs $variable in the environment of the agent." >&3
    done <"$keys"
  fi
  wait' >"$out/broken" 3>"$out/agent-warnings"
  cat "$out/broken"
  [[ ! -s $out/broken ]]
}
foreign_program_starts() { as_agent "$FOREIGN --version"; }
stays_awake() {
  local way
  for way in CanSuspend CanHibernate CanHybridSleep CanSuspendThenHibernate; do
    busctl call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager "$way" | tee /dev/stderr | grep -qE '"(na|no)"'
  done
}
file_watchers() { [[ $(</proc/sys/fs/inotify/max_user_watches) -ge 524288 ]]; }
tmp_on_disk() { findmnt -no FSTYPE -T /tmp | grep -vx tmpfs; }
firewall_ports() {
  local table rules jump problem problems=() failed=0 ports=/run/current-system/agos/ports file legacy=1
  local jumps=('INPUT -j nixos-fw' 'nixos-fw -j agos-ports')
  # Before the first update a legacy system has no agos-forward chain or jumps.
  if [[ ! -e $ports ]]; then
    legacy=
    jumps+=('FORWARD -o podman+ -j agos-forward' 'FORWARD -m conntrack --ctstate DNAT -j agos-forward'
      'agos-forward -i podman+ -j RETURN' 'agos-forward -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN'
      'agos-forward -j DROP')
  fi
  for table in iptables ip6tables; do
    rules=$'\n'$("$table" -w -S)$'\n' || return 1
    for jump in "${jumps[@]}"; do
      [[ $rules == *$'\n-A '"$jump"$'\n'* ]] ||
        problems+=("$table is missing a firewall rule ($jump). See journalctl -u firewall and restart firewall.service.")
    done
    if [[ $rules == *$'\n-A agos-ports -j RETURN\n'* ]]; then
      file=$ports
      if [[ -z $legacy ]]; then
        if [[ $table == iptables ]]; then file=${ports}4; else file=${ports}6; fi
      fi
      problems+=("$table-restore failed to load $file. See journalctl -u firewall, fix the open ports and run agos apply.")
    fi
  done
  for problem in "${problems[@]}"; do
    grep -qxF "$problem" <<<"${AGOS_KNOWN_FAILED:-}" && continue
    echo "$problem"
    failed=1
  done
  return "$failed"
}
no_failed_service() {
  # agos-activate names the services that failed before it: they say nothing about the new system.
  # Mounts, RAID assembly units and swap disks in agos/mounts are reported separately and never count as failed.
  local failed ignore=${AGOS_KNOWN_FAILED:-none}
  if [[ -f /run/current-system/agos/mounts ]]; then
    ignore+=$'\n'$(</run/current-system/agos/mounts)
  fi
  failed=$(systemctl list-units --failed --plain --no-legend | cut -d' ' -f1 | grep -vxF "$ignore" || true)
  echo "$failed"
  [[ -z $failed ]]
}
# A key can arrive after systemd skipped the start. Its watcher waits for the
# switch lock, so only the recorded result of that key's condition can tell us.
key_was_missing() { # UNIT
  local bus=org.freedesktop.systemd1 path conditions key
  path=$(busctl call "$bus" /org/freedesktop/systemd1 "$bus.Manager" GetUnit s "$1") || return
  path=${path#*\"}
  conditions=$(busctl get-property "$bus" "${path%\"}" "$bus.Unit" Conditions) || return
  for key in ${keys[${1%.*}]}; do
    [[ $conditions != *"\"ConditionPathExists\" false false \"/run/agos/keys/$key\" -1"* ]] || return 0
  done
  return 1
}
# A service of the config runs when it listens on its ports, or did not end for half a second. systemd
# starts one that ends again and again, and never calls it failed.
service_runs() { # UNIT PORTS...
  local ctl=(systemctl) journal=(journalctl) user=''
  if [[ $1 == --user ]]; then
    shift
    user=1
    ctl=(runuser -u agent -- timeout -k 1 5 env XDG_RUNTIME_DIR="/run/user/$(id -u agent)" systemctl --user)
    journal=(runuser -u agent -- timeout -k 1 5 journalctl --user)
  fi
  local unit=$1 port protocol uptime value mine age delay start=$SECONDS
  local ActiveState='' ActiveEnterTimestampMonotonic='' NRestarts='' ConditionResult=''
  shift
  while ((SECONDS - start < 10)); do
    ActiveState='' delay=0.05
    for value in $("${ctl[@]}" show -p ActiveState,ActiveEnterTimestampMonotonic,NRestarts,ConditionResult "$unit"); do declare "$value"; done
    [[ -n $ActiveState ]] || { echo "${user:+user manager: }cannot read $unit"; return 1; }
    if [[ -z $user && -v AGOS_KNOWN_FAILED && $ActiveState == inactive && $ConditionResult == no && -n ${keys[${unit%.*}]-} ]]; then
      key_was_missing "$unit" && return 0
      break
    fi
    case $unit in
      *.timer | *.socket | *.path) [[ $ActiveState == active ]]; return ;;
    esac
    if [[ $ActiveState == active ]]; then
      mine=$# port=
      for port in "$@"; do
        protocol=-t
        [[ $port != */udp ]] || protocol=-u
        ss -Hln "$protocol" --cgroup "sport = :${port%/udp}" >"$out/$unit.port"
        [[ -s $out/$unit.port ]] || break
        # When another program has the port, this one is about to end.
        ! grep -q "/$unit" "$out/$unit.port" || mine=$((mine - 1))
        port=
      done
      read -r uptime _ </proc/uptime
      age=$((${uptime/./} - ActiveEnterTimestampMonotonic / 10000))
      if [[ -z $port ]] && ((age >= 50 || ($# > 0 && mine == 0))); then return 0; fi
      # Without a port, the next useful check is when this run is half a second old.
      if (($# == 0)); then printf -v delay '0.%02d' "$((50 - age))"; fi
    elif ((NRestarts > 1)) || [[ -n $user && $ActiveState != activating ]]; then
      break
    fi
    sleep "$delay"
  done
  echo "$unit does not run${port:+: nothing listens on port $port}. Its last lines:"
  "${journal[@]}" --unit "$unit" --lines 10 --output cat --no-pager
  return 1
}
# A server that the machine downloads itself runs long before it answers. It writes how it is in its folder.
says_how_it_is() { # UNIT
  local state=/var/lib/${1%.service}/agos-state
  local_path "$state" && [[ -e $state ]] || return 0
  state=$(<"$state")
  echo "-- ${1%.service}: $state"
  [[ $state != failed* ]]
}
services_run() {
  local list=/run/current-system/agos/services unit ports pid pids=() base=() failed=0
  local row key
  local -A waiting=() keys=()
  if [[ -e /run/current-system/agos/keys ]]; then
    while read -ra row; do
      keys[${row[0]}]=${row[*]:1}
      for key in "${row[@]:1}"; do
        [[ -e /run/agos/keys/$key ]] && continue
        echo "-- ${row[0]} is waiting for key $key"
        waiting[${row[0]}]=1
      done
    done </run/current-system/agos/keys
  fi
  # A base unit may have exited just after its start succeeded.
  read -ra base <<<"${AGOS_RESTARTED_BASE:-}"
  for unit in "${base[@]}"; do
    service_runs "$unit" &
    pids+=($!)
  done
  for unit in ${AGOS_STARTED_USER:-}; do
    service_runs --user "$unit" &
    pids+=($!)
  done
  [[ -e $list ]] || list=/dev/null
  while read -r unit ports; do
    # Timers stay armed even if the next run of the job has to wait.
    [[ $unit == *.timer || -z ${waiting[${unit%.*}]-} ]] || continue
    # As for no_failed_service
    ! grep -qxF "$unit" <<<"${AGOS_KNOWN_FAILED:-none}" || continue
    # shellcheck disable=SC2086
    { ran=0; service_runs "$unit" $ports || ran=1; says_how_it_is "$unit" && ((ran == 0)); } &
    pids+=($!)
  done <"$list"
  for pid in "${pids[@]}"; do wait "$pid" || failed=1; done
  return "$failed"
}
container_without_root() {
  as_agent "tar -C $SHELL_ROOT -c bin | podman import - agos-probe && podman run --rm agos-probe /bin/sh -c 'echo container-ok'; podman rmi agos-probe" |
    grep -x container-ok
}
# How agents and people reach the machine: over SSH, or on its console.
still_answers() { if ssh_is_off; then as_agent true; else ssh_refuses_passwords; fi; }
runaway_program_dies() {
  # Do not run the monitor inside user.slice while testing OOM and disk swap inside user.slice.
  if [[ $(</proc/self/cgroup) == */user.slice/* ]]; then
    systemd-run --quiet --collect --wait --pipe -- "$0" --runaway
    return
  fi
  # Nix builds have their limit in the service.
  [[ $(systemctl show -p MemoryMax --value nix-daemon) != infinity ]] || { echo "Nix builds have no limit"; return 1; }
  # Programs of agents, containers of root, and services from a config.
  for slice in user machine agos; do runaway_dies_in "$slice.slice"; done
}
runaway_dies_in() { # SLICE
  # This program asks for more memory than there is.
  local asked=0 result='' start
  start=$(date +%s)
  systemctl reset-failed agos-runaway 2>/dev/null || true
  systemd-run --quiet --unit=agos-runaway --slice="$1" -- tail /dev/zero
  while [[ $(systemctl is-active agos-runaway) == active ]] && ((asked < 200)); do
    timeout 5 "$0" --answers || { result="still running, and the machine did not answer in 5 s"; break; }
    asked=$((asked + 1))
    sleep 0.2
  done
  # Clean up first: the next check must not find a failed service.
  result=${result:-$(systemctl show -p Result --value agos-runaway)}
  systemctl stop agos-runaway 2>/dev/null || true
  systemctl reset-failed agos-runaway 2>/dev/null || true
  echo "$1: the machine answered $asked times. The program: $result"
  [[ $result == oom-kill && $asked -gt 0 ]]
  # Our limit did it, and not the kernel because the whole machine was full.
  journalctl --quiet --dmesg --since "@$start" --grep "oom_memcg=/$1" | tail -n 1 | grep .
}

if [[ ${1:-} == --answers ]]; then still_answers; exit; fi
if [[ ${1:-} == --firewall ]]; then firewall_ports; exit; fi
if [[ ${1:-} == --runaway ]]; then runaway_program_dies; exit; fi

run() {
  local id=$1 name=$2 start=${EPOCHREALTIME/./} status=ok
  # Not in a condition: that would turn off "set -e" inside the check.
  (set -e; "$name") >"$out/$name.log" 2>&1 &
  wait $! || status=FAIL
  printf '%-4s %-5s %s (%d ms)\n' "$status" "$id" "$name" $(((${EPOCHREALTIME/./} - start) / 1000)) >"$out/$name.result"
}
started=10
[[ ${1:-} != --all ]] || started=12
run S4.1 ssh_refuses_passwords &
run S4.1 sudo_without_password &
run S4.2 tools_start &
run S4.2 foreign_program_starts &
run S4.3 stays_awake &
run S4.3 file_watchers &
run S4.3 tmp_on_disk &
run - firewall_ports &
run - no_failed_service &
run - services_run &
[[ ${1:-} != --all ]] || run S4.5 container_without_root &
wait
# Alone, because it takes the memory of the others.
[[ ${1:-} != --all ]] || run S4.4 runaway_program_dies

failed=0
[[ ! -s $out/agent-warnings ]] || cat "$out/agent-warnings"
for result in "$out"/*.result; do
  read -r line <"$result"
  echo "$line"
  started=$((started - 1))
  if [[ $line == FAIL* ]]; then
    failed=1
    sed 's/^/      /' "${result%.result}.log" | tail -n 20
  elif [[ $result == */services_run.result ]]; then
    # With bash alone: this runs in each change of a config, and one process for each check was slower.
    while read -r line; do [[ $line != "-- "* ]] || echo "      ${line#-- }"; done <"${result%.result}.log"
  fi
done
((started == 0)) || { echo "FAIL -     some checks gave no result"; failed=1; }
if [[ -s /run/current-system/agos/mounts ]]; then
  mapfile -t mount_units </run/current-system/agos/mounts
  m_unit='' m_state='' m_where=''
  while IFS='=' read -r k v; do
    case $k in
      Id) m_unit=$v ;;
      ActiveState) m_state=$v ;;
      Where) m_where=$v ;;
      '')
        if [[ -n $m_unit && $m_state != active ]]; then
          echo "      mount not active: $m_unit${m_where:+ $m_where} ($m_state)"
        fi
        m_unit='' m_state='' m_where=''
        ;;
    esac
  done < <(systemctl show -p Id,ActiveState,Where "${mount_units[@]}"; echo)
fi
if [[ ! -v AGOS_KNOWN_FAILED && -f /run/current-system/home/steps ]] && local_path ~agent/.local/state/agos/steps; then
  runuser -u agent -- timeout -k 1 10 /run/current-system/agos/run-steps ~agent/.local/state/agos/steps --check ||
    echo "Could not read the results of the home steps"
fi
exit "$failed"
