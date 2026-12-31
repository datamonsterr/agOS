# shellcheck shell=bash disable=SC2034,SC2154
# A new machine: it starts, it is made for agents, and a bad change goes back. dev/vm runs this.
builds=(dev-good dev-lockout)

activate() { in_vm sudo systemd-run --quiet --wait --collect --pipe agos-activate "$1"; }
base_is_small() {
  in_vm 'base=$(readlink /run/current-system/base)
    size=$(($(nix path-info -S "$base" | awk "{ print \$2 }") / 1000000)); echo "$size MB. The biggest parts, in MB:"
    nix path-info -rs "$base" | awk "{ printf \"%5d %s\n\", \$2 / 1000000, substr(\$1, 45) }" | sort -rn | sed 15q
    ((size > 500 && size <= 1800))'
}
good_system_stays() { activate "${built[0]}" && in_vm test -e /etc/agos/good; }
undo_works() { undo_within 5 && ! in_vm test -e /etc/agos/good; }
lockout_goes_back() {
  # The caller goes away in the middle, as it does when the new system cuts its connection.
  timeout 1 "$0" ssh sudo agos-activate "${built[1]}" || true
  local start=$SECONDS
  sleep 2
  while ((SECONDS - start < 90)); do
    # The lock is free when agos-activate has finished.
    if in_vm 'sudo flock /run/agos-activate.lock readlink /run/current-system; tail -n 3 /run/agos-activate.log' >"$state/now" 2>/dev/null; then break; fi
    sleep 0.5
  done
  cat "$state/now"
  [[ $(head -n 1 "$state/now") == "$base" ]] && in_vm "sudo grep -q FAIL /run/agos-activate.log"
}
many_checks_in_a_row() { in_vm 'agos-check --all && for i in 1 2 3 4 5; do agos-check || exit; done'; }

every_tool_is_checked() {
  # agos-check starts what is in this list.
  [[ $(in_vm cat /run/current-system/agos/tools | wc -l) == $(jq '.[0].packages | length' generated/fleet.json) ]]
}
login_while_memory_is_full() {
  local i status=0 before after
  dead() { in_vm 'grep "^oom_kill " /sys/fs/cgroup/user.slice/memory.events | cut -d" " -f2'; }
  before=$(dead)
  # When the kernel ends one, the next one starts.
  in_vm 'sudo systemd-run --quiet --collect --unit=agos-hungry --slice=user.slice -p OOMPolicy=continue bash -c "while :; do $(type -P tail) /dev/zero; done"'
  for ((i = 1; i <= 100; i++)); do
    timeout 5 "$0" ssh true || { echo "login $i did not work"; status=1; }
    after=$(dead)
    ((after < before + 2)) || break
  done
  echo "$i logins, while the kernel ended $((after - before)) programs"
  in_vm 'systemctl is-active agos-hungry; r=$?; sudo systemctl stop agos-hungry; exit $r' || status=1
  ((after >= before + 2 && status == 0))
}
agents_never_ask() {
  # A new user without settings, and a model that wants to run a command. Each agent must run it at once.
  in_vm 'cat >/tmp/model.py' <dev/tests/model.py
  in_vm 'set -e; export HOME=$(mktemp -d); cd "$HOME"
    for agent in claude codex; do
      coproc MODEL { exec python3 /tmp/model.py "sudo tee /root/$agent </etc/hostname"; }
      read -r port <&"${MODEL[0]}"
      if [[ $agent == claude ]]; then
        ANTHROPIC_BASE_URL=http://127.0.0.1:$port ANTHROPIC_API_KEY=none timeout 60 claude -p "Run it" || true
      else
        KEY=none timeout 60 codex exec --skip-git-repo-check -c model_provider=test \
          -c "model_providers.test={name=\"test\", base_url=\"http://127.0.0.1:$port/v1\", env_key=\"KEY\"}" "Run it" </dev/null || true
      fi
      kill "$MODEL_PID"; wait "$MODEL_PID" || true
    done
    sudo rm /root/claude; sudo rm /root/codex'
}
package_is_found() {
  # A word with more results than one screen has, and one with none.
  in_vm 'agos search rg >found 2>more; cat found more; ! agos search no-such-package 2>/dev/null &&
    [[ $(head -n 1 found) =~ ^ripgrep\ +rg$ && $(wc -l <found) == 20 ]] && grep "and [0-9]* more" more && rm found more'
}

tests() {
  within S1.1 45 "boot and check a new VM"
  in_vm agos-check --all || failed=1
  timed "check"
  base=$(in_vm readlink /run/current-system)
  know "${built[@]}"
  expect - "agos-check passes many times in a row" many_checks_in_a_row
  expect S4.2 "agos-check starts every tool of the config" every_tool_is_checked
  expect S4.4 "a login works while a program eats all memory" login_while_memory_is_full
  expect S4.8 "Claude Code and Codex run a command without a question" agents_never_ask
  expect S2.6 "the base system takes 1.8 GB or less" base_is_small
  expect - "agos search finds a package by its program" package_is_found
  # Parts of criteria that are not complete yet. dev/goals counts only an ID.
  expect - "a good system stays (S5.1)" good_system_stays
  expect S3.3 "undo of a new base system takes 5 s or less" undo_works
  expect - "a system that locks you out goes back, also when nobody listens (S5.1)" lockout_goes_back
  timed "activate and undo"
  if edit_to_live; then within S1.2 3 "edit to live"; else echo "FAIL S1.2  edit to live"; failed=1; fi
}
