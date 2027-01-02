"""Write a one-machine Blood workspace from the public installer answers."""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess

DEFAULT_INSTRUCTIONS = """\
This machine runs agOS, an autonomous Linux workstation for coding agents.

- Verify changes with fresh commands and tests before claiming success; never leave placeholders or silent fallbacks.
- Work on branches and pull requests; never commit secrets, keys, or tokens.
- Use the `context7` MCP server for up-to-date library and framework documentation instead of guessing APIs.
- Use the `agos` MCP server (or `agos search`, `agos apply ~/agos/config`, `agos undo`, `agos-check`) to manage packages, services, and system settings declaratively in `~/agos/config/machines.blood`.
- Use `agos-box` (via the `agos-box` / `box` MCP server or `agos box run -- ...`) for isolated per-worktree browsers, GUI apps, and risky experiments.
- Run `agos hello` to check machine addresses, services (`goat2`, `maker-agents`, `tailscale`), and sign-in status.
"""


def catalogue():
    return json.loads(Path(__file__).with_name("bundle.json").read_text())


def default_bundle(has_keys=True):
    return [
        item["id"]
        for group in catalogue()
        for item in group["items"]
        if item["default"] and (has_keys or item["id"] != "ssh")
    ]


def quote(value):
    # Blood interpolates $ even inside a quoted string.
    return json.dumps(value, ensure_ascii=False).replace("$", "$$")


def check_key(key):
    # A key that is cut off looks right, and then nobody can log in.
    run = subprocess.run(["ssh-keygen", "-lf", "-"], input=key + "\n", capture_output=True, text=True)
    if run.returncode:
        raise ValueError(f"this SSH public key is not complete: {key[:40]}...")


def default_home_blood(packages):
    has_lfs = "git-lfs" in packages
    has_context7 = "context7-mcp" in packages
    mcp_entries = []
    if has_context7:
        mcp_entries.append('Mcp { name: "context7", kind: .Program { command: "context7-mcp", args: [] } }')
    mcp_entries.append('Mcp { name: "agos", kind: .Program { command: "agos-mcp", args: [] } }')
    mcp_entries.append('Mcp { name: "agos-box", kind: .Program { command: "agos-box", args: ["mcp"] } }')
    mcp_block = ",\n            ".join(mcp_entries)
    opencode_perms = quote('{"permissions":[{"action":"*","resource":"*","effect":"allow"}]}')
    return f"""
priv fn default_home() -> Home {{
    let h = empty_home()
    h.git = Git {{
        name: ""
        email: ""
        signing: .Off
        ignore: [".DS_Store", "*.swp", ".direnv/"]
        lfs: {str(has_lfs).lower()}
        settings: [
            GitSetting {{ key: "init.defaultBranch", value: "main" }},
            GitSetting {{ key: "pull.rebase", value: "true" }},
            GitSetting {{ key: "fetch.prune", value: "true" }},
            GitSetting {{ key: "push.autoSetupRemote", value: "true" }},
            GitSetting {{ key: "rerere.enabled", value: "true" }},
        ]
        folders: []
    }}
    h.agents = Agents {{
        instructions: {quote(DEFAULT_INSTRUCTIONS)}
        mcp: [
            {mcp_block},
        ]
        opencode: std.json.Value.parse({opencode_perms}) ?? .Null
    }}
    h
}}
"""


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
    keys = answers.get("ssh_keys", [])
    if not isinstance(keys, list) or any(not isinstance(key, str) or not key.isprintable() or not key.strip() for key in keys):
        raise ValueError("use one line for each SSH public key")
    for key in keys:
        check_key(key)
    items = {i["id"]: i for group in catalogue() for i in group["items"]}
    wanted = answers.get("bundle")
    if wanted is None:
        wanted = default_bundle(has_keys=bool(keys))
    if not isinstance(wanted, list) or set(wanted) - items.keys():
        raise ValueError("unknown bundle selection")
    ssh = "ssh" in wanted
    if ssh and not keys:
        raise ValueError("add an SSH public key or turn SSH off")
    auto_update = answers.get("auto_update", True)
    if type(auto_update) is not bool:
        raise ValueError("auto_update must be true or false")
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
{default_home_blood(packages)}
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
        watchdog_secs: 0
        auto_update: {str(auto_update).lower()}
        agent_memory_percent: 80
        home: default_home()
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
