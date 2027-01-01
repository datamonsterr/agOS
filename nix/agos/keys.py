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
    fields = "Id,Type,ActiveState,ConditionResult,InactiveExitTimestampMonotonic,InvocationID"
    fields += ",Result,StateChangeTimestampMonotonic,SubState,RemainAfterExit"
    states = subprocess.check_output(["systemctl", "show", "--all", "-p", fields, *units], text=True)
    boot = time.time_ns() - time.monotonic_ns()
    start, restart, stops = [], [], []
    retry = 0
    for block in states.strip().split("\n\n"):
        state = dict(line.split("=", 1) for line in block.splitlines())
        unit = state["Id"]
        name, kind = unit.split(".")
        active = state["ActiveState"]
        waiting = active == "inactive" and state["ConditionResult"] == "no"
        failed_trigger = active == "failed" and kind in ("socket", "path")
        if wanted.get(name) == unit and (waiting or failed_trigger):
            # systemd keeps the two-second trigger limit even across a restart.
            if failed_trigger and state["Result"] == "trigger-limit-hit":
                until = int(state["StateChangeTimestampMonotonic"]) / 1e6 + 2
                if until > time.monotonic():
                    retry = max(retry, until)
                    continue
            start.append(unit)
        if kind != "service":
            continue
        # Let a running job finish. A service may have read its key or be waiting to retry.
        job = (
            state["Type"] == "oneshot"
            and state["RemainAfterExit"] == "no"
            and state["SubState"] != "auto-restart"
        )
        starting = active == "activating" and not job
        if active != "active" and not starting:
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
    # Queue the jobs under the lock. A start can itself need the switch lock.
    for action, batch in (("try-restart", restart), ("start", start)):
        if batch:
            subprocess.run(["systemctl", "--no-block", action, *batch])
    return retry


def check():
    with open("/run/agos-activate.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_SH)
        os.chdir("/run/current-system")
        if not os.path.exists("agos/keys"):
            return
        wanted = {}
        if os.path.exists("agos/services"):
            with open("agos/services") as f:
                for line in f:
                    unit = line.split()[0]
                    wanted[unit.split(".")[0]] = unit
        with open("agos/keys") as f:
            services = {name: keys for name, *keys in map(str.split, f) if wanted.get(name) != name + ".timer"}

        changed = ready(services)
        if changed:
            return refresh(changed, wanted)


# A switch can change the list of services while we wait without the lock.
while retry_at := check():
    time.sleep(max(0, retry_at - time.monotonic()))
