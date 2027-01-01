"""The MCP server of "agos box", for Claude Code and Codex. Its tools are the commands of "agos box", and
a picture comes right in the answer.

An agent starts one for each session and keeps it, so it uses only the standard library. The protocol
part is from T3OS (https://github.com/pingdotgg/t3os), see LICENSE.t3os.
"""

import base64
import json
import sys

from apps import add
from forward import cdp, start_forward
from screen import ACTIONS, Failed, parameters

INTRODUCTION = """A box: a small Linux with a screen of its own, where you can try apps, servers and web pages.
Only the current Git worktree is shared with it. It starts at your first use. In the shell, use
"agos box run -- COMMAND" to run something in it, and "agos box --help" for the rest."""


def screenshot(box):
    """Take a picture of the screen (1440x900). All other tools use the places in this picture."""
    with open(box.shot(), "rb") as file:
        return {"type": "image", "data": base64.b64encode(file.read()).decode(), "mimeType": "image/png"}


def launch(box, command: str):
    """Start an app or a server in the box, in the worktree. Does not wait for it."""
    return box.launch(["bash", "-c", command], command.split()[0] if command.split() else "launch")


def forward(box, port: int, host_port: int = 0):
    """Forward a TCP port of the box to 127.0.0.1 on the host. host_port 0 picks a free port."""
    return start_forward(box, port, host_port=host_port if host_port else None)


TOOLS = {"screenshot": screenshot, "launch": launch, "add": add, "cdp": cdp, "forward": forward, **ACTIONS}


def describe(name, function):
    names, kinds, defaults, has_subtitle = parameters(function)
    types = {int: "integer", str: "string"}
    properties = {each: {"type": types[kinds[each]]} for each in names}
    if has_subtitle:
        properties["say"] = {"type": "string"}
    return {"name": name, "description": " ".join(function.__doc__.split()),
            "inputSchema": {"type": "object", "required": [each for each in names if each not in defaults],
                            "properties": properties}}


def serve(find_box, profile=None):
    """Answers JSON-RPC requests, one on each line."""
    had_box = False

    def call(name, arguments):
        nonlocal had_box
        if name not in TOOLS:
            raise Failed(f"there is no tool {name}")
        box = find_box()
        new = box.ensure(profile=profile)
        with box.in_use():
            result = TOOLS[name](box, **arguments)
        content = [result if isinstance(result, dict) else {"type": "text", "text": result or "ok"}]
        if new and had_box:
            content.append({"type": "text", "text": "Your old box has ended. This one is new and empty: start your apps again."})
        had_box = True
        return content

    for line in sys.stdin:
        try:
            message = json.loads(line)
        except ValueError:
            continue
        number, method, params = message.get("id"), message.get("method"), message.get("params") or {}
        if number is None or method is None:
            continue
        reply = {}
        if method == "initialize":
            reply["result"] = {"protocolVersion": params.get("protocolVersion", "2025-06-18"), "capabilities": {"tools": {}},
                               "serverInfo": {"name": "box", "version": "1"}, "instructions": INTRODUCTION}
        elif method == "tools/list":
            reply["result"] = {"tools": [describe(name, tool) for name, tool in TOOLS.items()]}
        elif method == "ping":
            reply["result"] = {}
        elif method == "tools/call":
            try:
                reply["result"] = {"content": call(params.get("name"), params.get("arguments") or {})}
            except Exception as error:  # the agent can do something about it, and the server goes on
                text = str(error) if isinstance(error, Failed) else f"{type(error).__name__}: {error}"
                reply["result"] = {"content": [{"type": "text", "text": text}], "isError": True}
        else:
            reply["error"] = {"code": -32601, "message": f"no method {method}"}
        print(json.dumps({"jsonrpc": "2.0", "id": number, **reply}), flush=True)
