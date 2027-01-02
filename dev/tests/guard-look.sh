# shellcheck shell=bash
# Stop the guard while a key is live. Then even the shortest look overlaps the whole trace.
trial_files() {
  in_vm 'mkdir -p eval && cat >eval/box.blood' <eval/box.blood || return
  in_vm 'sudo python3 -IS -' <<'PY'
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import time

folder = Path("/run/agos-guard")
grant, nonce = folder / "keys/agent", folder / "nonce"
trial = folder / "trial.json"
source = Path("eval/box.blood").read_text()
failed = []

def check(want, ok):
    print("--    " + ("ok " if ok else "FAIL ") + want, flush=True)
    if not ok:
        failed.append(want)

def wait(what, seconds=10):
    until = time.monotonic() + seconds
    while time.monotonic() < until:
        value = what()
        if value:
            return value
        time.sleep(.005)
    raise RuntimeError(what.__name__ + " timed out")

def value(path):
    try:
        return path.read_bytes()
    except FileNotFoundError:
        return b""

def run(*args):
    done = subprocess.run(args, stdin=subprocess.DEVNULL, capture_output=True, timeout=15)
    if done.returncode:
        err = done.stderr.decode(errors="replace").strip()
        raise RuntimeError(f"{args[0]} exited {done.returncode}: {err}")
    return done.stdout

def files():
    def literal(name):
        return source.split('const ' + name + ': str = r#"', 1)[1].split('"#', 1)[0]
    lines = run("bash", "-c", "set -o pipefail; kind=all; " + literal("OTHERS") + "; " + literal("TRACE"))
    names = {line for line in lines.splitlines() if line.startswith(b"file ")}
    assert len(names) > 100
    return names

def watcher():
    units = run("systemctl", "list-units", "--no-legend", "--plain", "--state=running", "agos-guard*.service").split()
    return int(run("systemctl", "show", "-P", "MainPID", units[0])) if units else 0

def stop(pid):
    wait(lambda: value(grant))
    os.kill(pid, signal.SIGSTOP)
    wait(lambda: b"State:\tT" in value(Path(f"/proc/{pid}/status")))
    assert value(grant) and value(nonce)

def clear():
    return not value(grant) and not value(nonce) and not (folder / "key").exists()

def restricted(pid):
    # The old guard has a named network. The new one has a child holding it and the private key.
    key, network = folder / "key", Path("/run/netns/agos-guard")
    if not key.exists():
        for task in Path(f"/proc/{pid}/task").iterdir():
            for child in value(task / "children").split():
                proc = Path("/proc") / child.decode()
                if (proc / "root/tmp/key").is_file():
                    key, network = proc / "root/tmp/key", proc / "ns/net"
    assert key.is_file() and key.stat().st_uid == 0 and key.stat().st_mode & 0o077 == 0
    host = json.loads(run("ip", "-j", "-4", "addr", "show", "dev", "agos-guard"))[0]["addr_info"][0]["local"]
    ssh = ["ssh", "-F", "none", "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes", "-o", "StrictHostKeyChecking=no",
           "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR", "-i", str(key)]
    said = run("nsenter", "--net=" + str(network), *ssh, "agent@" + host, "echo wrong")
    check("only the forced command runs", said.strip() == b"agos-guard" and value(grant).startswith(b'restrict,from="'))
    denied = subprocess.run([*ssh, "agent@localhost", "true"], capture_output=True, timeout=5)
    check("the same key from outside its network is refused", denied.returncode == 255 and b"Permission denied" in denied.stderr)
    return key

pid = watcher()
assert pid and trial.exists()
with (folder / "locks/outside").open() as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    before = files()
stop(pid)
try:
    first = value(grant), value(nonce)
    check("the first look adds no file to the trace", not files() - before)
finally:
    os.kill(pid, signal.SIGCONT)
wait(clear)
stop(pid)
try:
    check("the next look adds no file to the trace", not files() - before)
    check("another key and another challenge", value(grant) != first[0] and value(nonce) != first[1])
    key = restricted(pid)
finally:
    os.kill(pid, signal.SIGKILL)
wait(lambda: watcher() not in (0, pid), 5)
wait(clear, 4)
check("a restarted guard revokes the key", not key.exists() and trial.exists())
run("agos-guard", "accept")
wait(lambda: not watcher())
check("the trial ended without a grant", clear() and not trial.exists())

# apply starts this one before there is a service to restart it.
for how in (signal.SIGTERM, signal.SIGKILL):
    with subprocess.Popen(["agos-guard", "look"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL) as look:
        stop(look.pid)
        key = restricted(look.pid)
        look.send_signal(how)
        if how == signal.SIGTERM:
            look.send_signal(signal.SIGCONT)
        look.wait(5)
    until = time.monotonic() + 3
    while time.monotonic() < until and (not clear() or key.exists()):
        time.sleep(.02)
    check(how.name + " before the trial leaves no key", clear() and not key.exists())
    run("agos-guard", "look")
    check("the next look works and revokes its grant", json.loads(value(folder / "ways.json"))["own"] == 2 and clear())

# Even if the key holder dies with the parent, a start with no trial must revoke before returning.
with subprocess.Popen(["agos-guard", "look"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL) as look:
    stop(look.pid)
    key = restricted(look.pid)
    if key.parts[1] == "proc":
        os.kill(int(key.parts[2]), signal.SIGKILL)
    look.kill()
    look.wait(5)
wait(lambda: not key.exists() or key == folder / "key", 3)
check("the interrupted grant still needs revocation", bool(value(grant)))
run("agos-guard", "watch")
check("a restart without a trial revokes it", clear() and not key.exists())
raise SystemExit(bool(failed))
PY
}

tests() {
  expect S5.1 "a look has its own network and a key only while it runs" trial_files
}
