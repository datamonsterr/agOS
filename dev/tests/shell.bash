# shellcheck shell=bash disable=SC2154
system() { in_vm readlink /run/current-system; }

check_vm() { # MARKER SCRIPT
  local marker=$1 out
  out=$(in_vm "$2" </dev/null 2>&1) || { printf '%s\n' "$out"; return 1; }
  grep -Fxq "$marker" <<<"$out" || { echo "missing marker $marker in output:"; printf '%s\n' "$out"; return 1; }
}

try=$state/try
apply_shell() { # BODY [PACKAGES_CSV] [SERVICE]
  local body=$1 pkgs=${2:-} service=${3:-}
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  printf '%s\n' "$body" >"$try/config/shell_test.blood"
  sed -i '0,/open_ports: .*/s//&, home: test_home()/' "$try/config/machines.blood"
  if [[ -n $service ]]; then
    printf '\npub fn reader() -> Service { %s }\n' "$service" >>"$try/config/shell_test.blood"
    sed -i '0,/open_ports: .*/s//&, services: [reader()]/' "$try/config/machines.blood"
  fi
  if [[ -n $pkgs ]]; then
    sed -i "s/\"uv\",/\"uv\", $pkgs,/" "$try/config/machines.blood"
  fi
  apply "$try"
}

# Launch the same executable in both cases. An extra "env -u" only in the baseline hides the cost of BASH_ENV.
shell_speed() {
  in_vm "python3 - $1" <<'PYTHON'
import os, statistics, subprocess, sys, time

active = dict(os.environ)
plain = dict(active)
hook = plain.pop("BASH_ENV", None)
assert bool(hook) == (sys.argv[1] == "projects"), f"unexpected BASH_ENV={hook!r}"
cwd = os.path.expanduser("~/noenv" if hook else "~")
# A cost of ours is there in each round. A busy computer of CI is not, so only three slow rounds fail.
for _ in range(3):
    samples = [[], []]
    # Keep 100 alternating pairs. With 40, even two identical launches differed by 1.22 ms in CI.
    for pair in range(106):
        for i in (pair % 2, 1 - pair % 2):
            t0 = time.perf_counter_ns()
            subprocess.run(["bash", "-c", ":"], cwd=cwd, env=(plain, active)[i], check=True, stdin=subprocess.DEVNULL)
            if pair >= 6:
                samples[i].append((time.perf_counter_ns() - t0) / 1e6)
    base, profile = map(statistics.median, samples)
    delta = profile - base
    print(f"--    bash -c ({sys.argv[1]}, no .envrc): {base:.2f} ms without, {profile:.2f} ms with profile ({delta:+.2f} ms)")
    if delta <= 1.0:
        break
else:
    raise AssertionError(f"shell overhead {delta:.2f} ms exceeds 1.0 ms in each of three rounds")
PYTHON
}
