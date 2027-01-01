"""Wake waiting units and refresh running services without reading any key."""
import fcntl
import os
import subprocess
import time


def ready(services):
    changed = {}
    for name, keys in services.items():
        try:
            # A rename changes ctime even when the file was written long ago.
            changed[name] = max(os.stat("/run/agos/keys/" + key).st_ctime_ns for key in keys)
        except FileNotFoundError:
            continue
    return changed


def refresh(changed, wanted):
    units = {name + ".service" for name in changed}
    units.update(wanted[name] for name in changed if name in wanted)
    fields = "Id,ActiveState,ConditionResult,InactiveExitTimestampMonotonic,InvocationID"
    states = subprocess.check_output(["systemctl", "show", "--all", "-p", fields, *units], text=True)
    boot = time.time_ns() - time.monotonic_ns()
    start, restart, stops = [], [], []
    for block in states.strip().split("\n\n"):
        state = dict(line.split("=", 1) for line in block.splitlines())
        unit = state["Id"]
        name, kind = unit.split(".")
        if state["ActiveState"] == "inactive" and state["ConditionResult"] == "no" and wanted.get(name) == unit:
            start.append(unit)
        if kind != "service" or state["ActiveState"] != "active":
            continue
        # Activation begins before systemd reads the credentials.
        if changed[name] > boot + int(state["InactiveExitTimestampMonotonic"]) * 1000:
            restart.append(unit)
            if os.path.exists("units/agos-failed@" + unit):
                stops.append(state["InvocationID"])

    if stops:
        # As in agos-activate, a deliberate stop must not call on_fail.
        with open("/run/agos-stopped", "a") as f:
            for invocation in stops:
                print(invocation, file=f)
    # A failed job must not prevent the other users from getting their keys.
    failed = False
    for action, batch in (("try-restart", restart), ("start", start)):
        if batch and subprocess.run(["systemctl", action, *batch]).returncode:
            failed = True
    return failed


with open("/run/agos-activate.lock", "a") as lock:
    fcntl.flock(lock, fcntl.LOCK_SH)
    os.chdir("/run/current-system")
    if os.path.exists("agos/keys"):
        wanted = {}
        if os.path.exists("agos/services"):
            with open("agos/services") as f:
                for line in f:
                    unit = line.split()[0]
                    wanted[unit.split(".")[0]] = unit
        with open("agos/keys") as f:
            services = {name: keys for name, *keys in map(str.split, f) if wanted.get(name) != name + ".timer"}

        # A second rename can arrive while systemctl is waiting for a stop.
        previous = {}
        failed = False
        while True:
            current = ready(services)
            changes = {name: t for name, t in current.items() if previous.get(name) != t}
            if not changes:
                break
            failed |= refresh(changes, wanted)
            previous = current
        if failed:
            raise SystemExit(1)
