"""Write a one-machine Blood workspace from the public installer answers."""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess


def catalogue():
    return json.loads(Path(__file__).with_name("bundle.json").read_text())


def quote(value):
    # Blood interpolates $ even inside a quoted string.
    return json.dumps(value, ensure_ascii=False).replace("$", "$$")


def check_key(key):
    # A key that is cut off looks right, and then nobody can log in.
    run = subprocess.run(["ssh-keygen", "-lf", "-"], input=key + "\n", capture_output=True, text=True)
    if run.returncode:
        raise ValueError(f"this SSH public key is not complete: {key[:40]}...")


def machine(answers, firmware):
    if type(answers["version"]) is not int or answers["version"] != 1:
        raise ValueError("expected answers version 1")
    name, zone, disk = (answers[k] for k in ("name", "timezone", "disk"))
    if not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", name):
        raise ValueError("use a short host name with lower-case letters, digits and hyphens")
    if name == "vm":
        raise ValueError('take another name: "vm" is the test machine of agOS')
    if not re.fullmatch(r"[A-Za-z0-9_+-]+(?:/[A-Za-z0-9_+-]+)*", zone):
        raise ValueError("use a time zone such as Asia/Ho_Chi_Minh")
    if (not disk.startswith("/dev/") or not disk.isprintable()
            or any(part in ("", ".", "..") for part in disk[5:].split("/"))):
        raise ValueError("expected a disk under /dev")
    boot = ".Uefi" if firmware == "uefi" else f".Bios {{ disk: {quote(disk)} }}"
    keys = answers["ssh_keys"]
    if not isinstance(keys, list) or any(not key.isprintable() or not key.strip() for key in keys):
        raise ValueError("use one line for each SSH public key")
    for key in keys:
        check_key(key)
    items = {i["id"]: i for group in catalogue() for i in group["items"]}
    wanted = answers["bundle"]
    if not isinstance(wanted, list) or set(wanted) - items.keys():
        raise ValueError("unknown bundle selection")
    ssh = "ssh" in wanted
    if ssh and not keys:
        raise ValueError("add an SSH public key or turn SSH off")
    selected = [item for key, item in items.items() if key in wanted]
    packages = dict.fromkeys(p for item in selected for p in item["packages"])
    services = [item["service"] + "()" for item in selected if item["service"]]
    old = answers.get("old_user", "agent")
    if not re.fullmatch(r"[a-z_][a-z0-9_-]{0,31}", old):
        raise ValueError("invalid old username")
    files = ""
    if old != "agent":
        alias = quote(f"L /home/{old} - - - - /home/agent\n")
        files = f'\n        files: [File {{ path: "/etc/tmpfiles.d/agos-old-home.conf", text: {alias} }}]'
    tools = ",\n            ".join(quote(p) for p in packages)
    if tools:
        tools = "\n            " + tools + ",\n        "
    return f"""namespace fleet

pub fn machines() -> Vec<Machine> {{
    [Machine {{
        name: {quote(name)}
        role: .Agent
        boot: {boot}
        state_version: "26.11"
        timezone: {quote(zone)}
        ssh: {str(ssh).lower()}
        ssh_keys: [{", ".join(map(quote, keys))}]
        open_ports: []
        packages: [{tools}]
        services: [{", ".join(services)}]{files}
        watchdog_secs: 25
        auto_update: false
        agent_memory_percent: 80
    }}]
}}
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("answers", type=Path)
    parser.add_argument("firmware", choices=("uefi", "bios"))
    parser.add_argument("out", type=Path)
    parser.add_argument("--schema", type=Path, default=Path(__file__).resolve().parents[1] / "schema")
    args = parser.parse_args()
    try:
        text = machine(json.loads(args.answers.read_text()), args.firmware)
    except (KeyError, ValueError, TypeError, AttributeError) as error:
        parser.error(f"invalid installer answers ({error})")
    folder = args.out / "config"
    folder.mkdir(parents=True, exist_ok=True)
    shutil.copytree(args.schema, args.out / "schema", copy_function=shutil.copyfile, dirs_exist_ok=True)
    (args.out / "workspace.blood").write_text('Workspace { members: ["config", "schema"] }\n')
    (folder / "package.blood").write_text("""Package {
    name: "config"
    version: "0.1.0"
    caps: []
    deps: [Dep { name: "schema", source: .Path { path: "../schema" }, caps: [] }]
}
""")
    (folder / "machines.blood").write_text(text)


if __name__ == "__main__":
    main()
