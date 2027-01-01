"""agos box: a small agOS with a screen of its own, to try things in.

Each Git worktree has one box. The first command starts it, in about a second. Install and break
what you want: only the worktree is shared with the machine, at the same path. The box ends with its
worktree, or 30 minutes after its last use.

  agos box add gimp                           from nixpkgs, and also: npm install -g, pip install, AppImages
  agos box run --detach -- npm run dev        two boxes can use the same port
  agos box open http://localhost:3000         in Chromium
  agos box shot                               look at it, then click, type and drag
  agos box record start "The new button"      then do that, and "agos box record stop demo.mp4" is a video of it
"""

import argparse
import contextlib
import os
import re
import sys
import time

import mcp
from apps import add
from box import UID, Box, active_profile, boxes, clean, prepare
from forward import cdp, list_forwards, start_forward, stop_forward
from screen import ACTIONS, Failed, parameters

COMMANDS = {"add": add, "cdp": cdp, **ACTIONS}


def size(text):
    """With a few MB, a box only moves memory to the swap and back, and the whole machine waits."""
    number = re.fullmatch(r"([0-9]+)([MG])", text)
    if not number or int(number[1]) * (1 if number[2] == "M" else 1024) < 256:
        raise argparse.ArgumentTypeError("the least is 256M. Write it like 512M or 4G")
    return text


def show():
    prepare()
    found = boxes()
    if not found:
        print("no boxes")
    for box in found:
        with contextlib.suppress(OSError):
            minutes = int(time.time() - os.stat(f"{box.dir}/used").st_mtime) // 60
            try:
                used, most, killed = box.memory()
                memory = f"{used} MB of {most} MB" + (f", {killed} programs ended for lack of memory" if killed else "")
            except OSError:
                memory = "ended"
            profile = active_profile(box)
            tail = f"\tprofile:{profile}" if profile else ""
            print(f"{box.name}\t{memory}\tused {minutes} min ago\t{box.folder or '-'}{tail}")


def arguments():
    parser = argparse.ArgumentParser(prog="agos box", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--name", help="a second box for this worktree, or a box without a worktree")
    parser.add_argument("--profile", help="persist Chromium profile under ~/.local/share/agos-box-profiles/NAME")
    commands = parser.add_subparsers(dest="action", required=True, metavar="COMMAND")

    def command(name, text):
        new = commands.add_parser(name, help=text, description=text)
        new.add_argument("--name", default=argparse.SUPPRESS, help=argparse.SUPPRESS)  # agents write it here too
        new.add_argument("--profile", default=argparse.SUPPRESS, help=argparse.SUPPRESS)
        return new

    run = command("run", "run a command in the box: agos box run -- npm test")
    run.add_argument("--detach", action="store_true", help="do not wait for it. For servers and apps with a window")
    run.add_argument("--root", action="store_true", help="as root of the box")
    run.add_argument("--memory", type=size, metavar="SIZE", help="the most that the box may use, such as 4G. 2G without this")
    run.add_argument("--device", action="append", default=[], choices=("kvm", "gpu", "usbmux", "adb"),
                     help="pass a host device or socket into the box (repeatable): kvm, gpu, usbmux, adb")
    run.add_argument("command", nargs="+", metavar="-- COMMAND")
    shot = command("shot", "take a picture of the screen (1440x900) and print its path")
    shot.add_argument("file", nargs="?", help="a .png. Without it, a file that goes away with the box")
    for name, function in COMMANDS.items():
        text = " ".join(function.__doc__.split())
        new = command(name, text[0].lower() + text[1:])
        names, types, defaults, has_subtitle = parameters(function)
        for argument in names:
            optional = {"nargs": "?", "default": defaults[argument]} if argument in defaults else {}
            new.add_argument(argument, type=types[argument], **optional)
        if has_subtitle:
            new.add_argument("--say", default="", metavar="TEXT", help="what happens here, as a subtitle for agos box record")
    forward = command("forward", "forward a box TCP port to 127.0.0.1 on the host")
    forward.add_argument("--stay", action="store_true", help="run in the foreground until Ctrl+C or the box stops")
    forward.add_argument("--stop", action="store_true", help="stop forwarding this port")
    forward.add_argument("--list", action="store_true", help="list active forwards for this box")
    forward.add_argument("port", nargs="?", type=int, help="TCP port inside the box")
    forward.add_argument("host_port", nargs="?", type=int, default=None, help="host port on 127.0.0.1 (0 for ephemeral)")
    watch = command("watch", "look at the screen and take over the mouse, for people")
    watch.add_argument("--stay", action="store_true", help=argparse.SUPPRESS)
    watch.add_argument("box", nargs="?", help="any box that agos box list shows")
    command("list", "show the boxes of all agents")
    command("rm", "throw the box away").add_argument("--all", action="store_true", help="also the boxes of other agents")
    command("mcp", "the same commands as an MCP server: claude mcp add --scope user box -- agos box mcp")
    command("clean", "throw away the boxes that nobody needs. A timer does this")
    return parser.parse_args()


def main():
    args = vars(arguments())
    do = args.pop("action")
    extra, profile = args.pop("name"), args.pop("profile")
    if UID == 0:
        raise Failed("run this without sudo: a box belongs to the user of the agent")
    if do == "mcp":
        return mcp.serve(lambda: Box.here(extra), profile=profile)
    prepare()
    if do == "list":
        return show()
    if do == "clean":
        return clean()
    if do == "rm":
        for box in boxes() if args["all"] else [Box.here(extra)]:
            box.remove()
        return
    if do == "forward" and (args["list"] or args["stop"]):
        box = Box.here(extra)
        if not box.alive():
            if args["list"]:
                print("no forwards")
            elif args["port"] is None:
                raise Failed("give a port to stop, or use --list")
            else:
                stop_forward(box, args["port"])
            return
    elif do == "watch" and args["box"]:
        found = [box for box in boxes() if box.name == args["box"]]
        if not found:
            raise Failed(f"there is no box {args['box']}. See: agos box list")
        box = found[0]
    else:
        box = Box.here(extra)
        box.ensure(args.pop("memory", None), devices=args.pop("device", ()), profile=profile)
    with box.in_use():
        if do == "run" and not args["detach"]:
            return box.run(args["command"], args["root"])
        if do == "run":
            text = box.launch(args["command"], root=args["root"])
        elif do == "shot":
            text = box.shot(args["file"])
        elif do == "forward":
            if args["list"]:
                text = list_forwards(box)
            elif args["port"] is None:
                raise Failed("give a port to forward, or use --list")
            elif args["stop"]:
                stop_forward(box, args["port"])
                text = None
            else:
                text = start_forward(box, args["port"], host_port=args["host_port"], stay=args["stay"])
        elif do == "watch":
            text = box.watch(args["stay"])
        else:
            text = COMMANDS[do](box, **args)
    if text:
        print(text)


try:
    sys.exit(main())
except Failed as error:
    sys.exit(f"agos box: {error}")
except KeyboardInterrupt:
    sys.exit(130)
