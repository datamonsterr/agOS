"""The MCP server of agOS system commands (`agos mcp`), over JSON-RPC 2.0 stdio.

Exposes status, check, package search, config reading, apply, and undo to coding agents.
Uses only the Python standard library so startup stays instant and zero-dependency.
"""

import json
import os
import pathlib
import subprocess
import sys

INTRODUCTION = (
    "agOS system MCP server: inspect machine health, search the offline package index, "
    "read ~/agos/config/*.blood, apply Blood config changes, or undo the last generation."
)
CONFIG_DIR = pathlib.Path.home() / "agos" / "config"
MAX_OUTPUT = 32768


class Failed(Exception):
    """Expected operational error returned cleanly to the MCP client."""


def run_cmd(args, timeout=120, env=None):
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    try:
        done = subprocess.run(
            args,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=timeout,
            env=merged_env,
        )
    except FileNotFoundError as error:
        raise Failed(f"command not found: {args[0]}") from error
    except subprocess.TimeoutExpired as error:
        raise Failed(f"{args[0]} timed out after {timeout}s") from error
    out = (done.stdout or "") + (("\n" + done.stderr) if done.stderr else "")
    out = out.strip()
    if len(out) > MAX_OUTPUT:
        out = out[:MAX_OUTPUT] + "\n... (truncated)"
    return done.returncode, out


def tool_status():
    """Return machine hostname, agOS version, live system path, and `agos hello` summary."""
    version = ""
    try:
        version = pathlib.Path("/etc/agos/version").read_text(encoding="utf-8").strip()
    except OSError:
        pass
    hostname = ""
    try:
        hostname = pathlib.Path("/proc/sys/kernel/hostname").read_text(encoding="utf-8").strip()
    except OSError:
        pass
    current = os.path.realpath("/run/current-system") if os.path.exists("/run/current-system") else ""
    code, hello = run_cmd(["agos-hello"], timeout=20)
    lines = [
        f"hostname: {hostname or 'unknown'}",
        f"version: {version or 'unknown'}",
        f"system: {current or 'unknown'}",
    ]
    if hello:
        lines.append("")
        lines.append(hello)
    if code != 0 and not hello:
        lines.append(f"agos-hello exited with {code}")
    return "\n".join(lines)


def tool_check():
    """Run `agos-check` and return the health check results."""
    code, out = run_cmd(["agos-check"], timeout=60)
    if code != 0:
        raise Failed(out or f"agos-check failed with exit code {code}")
    return out or "ok"


def tool_search(query: str, limit: int = 30):
    """Search the offline agOS nixpkgs index by package or program name."""
    if not isinstance(query, str) or not query.strip():
        raise Failed("query must be a non-empty string")
    if not isinstance(limit, int) or limit < 1 or limit > 200:
        raise Failed("limit must be an integer between 1 and 200")
    code, out = run_cmd(["agos-search", query.strip()], timeout=20, env={"AGOS_LINES": str(limit)})
    if code != 0:
        return out or f'no packages matching "{query.strip()}"'
    return out


def tool_config_read(file: str = "machines.blood"):
    """Read a Blood config file under ~/agos/config/ (defaults to machines.blood)."""
    if not isinstance(file, str) or not file or "/" in file or "\\" in file or file in (".", ".."):
        raise Failed("file must be a plain filename under ~/agos/config")
    if not file.endswith(".blood"):
        raise Failed("file must end with .blood")
    target = CONFIG_DIR / file
    try:
        return target.read_text(encoding="utf-8")
    except FileNotFoundError as error:
        raise Failed(f"not found: {target}") from error
    except OSError as error:
        raise Failed(str(error)) from error


def tool_apply(folder: str = ""):
    """Evaluate and apply the agOS Blood configuration (defaults to ~/agos/config; must stay under ~/agos)."""
    if not isinstance(folder, str):
        raise Failed("folder must be a path string")
    base = CONFIG_DIR.parent.resolve()
    target = CONFIG_DIR.resolve() if not folder.strip() else pathlib.Path(folder).expanduser().resolve()
    if target != base and base not in target.parents:
        raise Failed(f"folder must be inside {base}")
    code, out = run_cmd(["agos-apply", str(target)], timeout=180)
    if code != 0:
        raise Failed(out or f"agos-apply exited with {code}")
    return out or "applied"


def tool_undo():
    """Roll back agOS to the previous system generation."""
    code, out = run_cmd(["agos-undo"], timeout=60)
    if code != 0:
        raise Failed(out or f"agos-undo exited with {code}")
    return out or "undone"


TOOLS = {
    "status": (
        tool_status,
        "Show machine hostname, agOS version, live system path, addresses, and server/agent states.",
        {"type": "object", "properties": {}, "required": []},
    ),
    "check": (
        tool_check,
        "Run agos-check to verify SSH, sudo, tools, firewall, and services.",
        {"type": "object", "properties": {}, "required": []},
    ),
    "search": (
        tool_search,
        "Search the offline agOS package index for a package or program name.",
        {
            "type": "object",
            "properties": {
                "query": {"type": "string", "description": "Substring of package or program name."},
                "limit": {"type": "integer", "description": "Maximum results (1-200, default 30)."},
            },
            "required": ["query"],
        },
    ),
    "config_read": (
        tool_config_read,
        "Read a .blood configuration file from ~/agos/config/.",
        {
            "type": "object",
            "properties": {
                "file": {"type": "string", "description": "Filename under ~/agos/config (default machines.blood)."},
            },
            "required": [],
        },
    ),
    "apply": (
        tool_apply,
        "Validate and apply the agOS Blood configuration (default ~/agos/config).",
        {
            "type": "object",
            "properties": {
                "folder": {"type": "string", "description": "Optional config folder path (default ~/agos/config)."},
            },
            "required": [],
        },
    ),
    "undo": (
        tool_undo,
        "Roll back agOS to the previous system generation.",
        {"type": "object", "properties": {}, "required": []},
    ),
}


def handle(message):
    """Handle one parsed JSON-RPC 2.0 request and return a response dict, or None for notifications."""
    number = message.get("id")
    method = message.get("method")
    params = message.get("params") or {}
    if number is None or method is None:
        return None
    reply = {"jsonrpc": "2.0", "id": number}
    if method == "initialize":
        reply["result"] = {
            "protocolVersion": params.get("protocolVersion", "2025-06-18"),
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "agos", "version": "1"},
            "instructions": INTRODUCTION,
        }
    elif method == "tools/list":
        reply["result"] = {
            "tools": [
                {"name": name, "description": desc, "inputSchema": schema}
                for name, (_, desc, schema) in TOOLS.items()
            ]
        }
    elif method == "ping":
        reply["result"] = {}
    elif method == "tools/call":
        name = params.get("name")
        arguments = params.get("arguments") or {}
        if name not in TOOLS:
            reply["result"] = {"content": [{"type": "text", "text": f"there is no tool {name}"}], "isError": True}
        else:
            fn = TOOLS[name][0]
            try:
                text = fn(**arguments)
                reply["result"] = {"content": [{"type": "text", "text": text or "ok"}]}
            except (Failed, TypeError) as error:
                reply["result"] = {"content": [{"type": "text", "text": str(error)}], "isError": True}
            except Exception as error:
                reply["result"] = {
                    "content": [{"type": "text", "text": f"{type(error).__name__}: {error}"}],
                    "isError": True,
                }
    else:
        reply["error"] = {"code": -32601, "message": f"no method {method}"}
    return reply


def serve(stream=None, out=None):
    stream = stream or sys.stdin
    out = out or sys.stdout
    for line in stream:
        try:
            message = json.loads(line)
        except ValueError:
            continue
        if not isinstance(message, dict):
            continue
        reply = handle(message)
        if reply is not None:
            print(json.dumps(reply), file=out, flush=True)


if __name__ == "__main__":
    serve()
