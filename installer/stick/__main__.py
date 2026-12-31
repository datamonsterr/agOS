"""The installer of the USB stick: python3 installer/stick. It needs root, and shows its page on
http://127.0.0.1:7878, which only this computer can open."""

import http.server
import json
import mimetypes
import os
import pathlib
import socket
import subprocess
import threading
import traceback

import disks
import flow
import install
import net
import saved
import sizes

HERE = os.path.dirname(os.path.abspath(__file__))
PORT = 7878
ZONES = os.environ.get("AGOS_ZONES", "/etc/zoneinfo/zone.tab")


class Machine:
    """This computer. The tests have another one."""

    other_disks = install.Changed
    expected = (install.Failed, saved.Bad, net.NoNetwork, OSError)

    def __init__(self, counted):
        self.sizes = counted
        self.stick = saved.Stick(saved.mounted)
        self.firmware = install.firmware()

    def memory(self):
        return os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES")

    def scan(self, say=lambda text: None):
        subprocess.run(["udevadm", "settle", "--timeout=10"], check=False)
        found = disks.scan(say)
        return disks.internal(found), disks.raid_hides_disks(disks.pci_classes()), disks.sticks(found), disks.no_choice(found)

    def zone(self):
        return net.zone_of_network(disks.read(ZONES))

    addresses = staticmethod(net.addresses)
    has_address = staticmethod(net.has_address)
    probe = staticmethod(net.probe)
    correct_clock = staticmethod(net.correct_clock)
    names_in_use = staticmethod(net.names_in_use)
    connect = staticmethod(net.connect)

    def install(self, *given):
        return install.install(*given, self.sizes.check)

    def restart(self, left, stopped, names=None):
        install.restart_when_pulled(names or [self.stick_disk()], left, stopped)

    def stick_disk(self):
        """Its name in /sys/block."""
        source = install.run("findmnt", "-no", "SOURCE", "/iso").strip()
        return (install.run("lsblk", "-no", "PKNAME", source).split() or [os.path.basename(source)])[0]

    def reboot(self):
        install.restart(install.lock_in_memory())


def zone_names():
    names = (line.split("\t")[2] for line in disks.read(ZONES).splitlines() if line and line[0] != "#")
    return sorted({*names, "UTC"})


class Page(http.server.BaseHTTPRequestHandler):
    flow = None
    sizes = None
    trouble = None
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        """Nothing: a request can have a password in it."""

    def answer(self, body, kind="application/json", status=200):
        if kind == "application/json":
            body = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.guarded(self.get)

    def do_POST(self):
        self.guarded(self.post)

    def guarded(self, work):
        """The page shows whatever goes wrong here."""
        # A page of somebody else can use a name of its own for this address.
        if self.headers.get("Host") != f"127.0.0.1:{self.server.server_port}":
            self.close_connection = True
            return self.answer({"error": "not this page"}, status=403)
        try:
            work()
        except ConnectionError:
            self.close_connection = True
        except Exception as error:
            text = traceback.format_exc()
            # The page asks again all the time.
            if text != Page.trouble:
                Page.trouble = text
                self.flow.note(text)
            self.answer({"error": f"{type(error).__name__}: {error}"}, status=500)

    def get(self):
        path = self.path.split("?")[0]
        if path == "/api/state":
            return self.answer(self.flow.state())
        if path == "/api/wifi":
            return self.answer(net.wifi())
        if path == "/api/zones":
            return self.answer(zone_names())
        if path == "/api/sizes":
            return self.answer(self.sizes.known())
        if path == "/api/log":
            return self.answer("\n".join(self.flow.log).encode(), "text/plain; charset=utf-8")
        file = {"/": "index.html", "/app.js": "app.js", "/style.css": "style.css"}.get(path)
        if not file:
            return self.answer({"error": "not found"}, status=404)
        with open(f"{HERE}/ui/{file}", "rb") as page:
            return self.answer(page.read(), f"{mimetypes.guess_type(file)[0]}; charset=utf-8")

    def post(self):
        # Another page in a browser cannot send this kind without asking first.
        if self.headers.get("Content-Type") != "application/json":
            return self.answer({"error": "not JSON"}, status=415)
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        try:
            return self.answer(self.act(self.path, json.loads(body or b"{}")) or {})
        except (saved.Bad, net.NoNetwork) as error:
            return self.answer({"error": str(error)}, status=400)
        except (KeyError, TypeError, ValueError) as error:
            self.flow.note(traceback.format_exc())
            return self.answer({"error": f"This page sent something wrong: {error!r}"}, status=400)

    def act(self, path, given):
        run = self.flow
        match path:
            case "/api/wifi/scan":
                net.scan_wifi()
            case "/api/wifi":
                run.join_wifi(given["ssid"], given["password"])
            case "/api/keys/github":
                return net.github_keys(given["user"].strip())
            case "/api/keys/show":
                return [net.show_key(key) for key in given["keys"]]
            case "/api/warnings":
                return run.warnings(given["bundle"])
            case "/api/disks":
                run.look_again()
            case "/api/install":
                run.begin(given, given.pop("seen", None))
            case "/api/stop":
                run.stop()
            case "/api/change":
                run.change()
            case "/api/again":
                run.again()
            case "/api/stay":
                run.stay()
            case "/api/keep":
                run.keep(given["secrets"] is True, given["erase"] is True)
            case "/api/restart":
                run.restart_now()
            case _:
                raise saved.Bad("not found")
        return None


def serve(run, counted, port=PORT):
    Page.flow, Page.sizes = run, counted
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Page)
    server.daemon_threads = True
    return server


def main():
    bundle, presets = (json.loads(pathlib.Path(install.TOOLS, name).read_text()) for name in ("bundle.json", "presets.json"))
    counted = sizes.Sizes(bundle, os.environ["AGOS_BASE"])
    run = flow.Flow(Machine(counted), bundle, presets)
    server = serve(run, counted)
    threading.Thread(target=run.start, daemon=True).start()
    if "NOTIFY_SOCKET" in os.environ:
        # Now there is a page to show.
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as systemd:
            systemd.sendto(b"READY=1", os.environ["NOTIFY_SOCKET"].replace("@", "\0", 1))
    server.serve_forever()


if __name__ == "__main__":
    main()
