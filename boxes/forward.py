"""Port forwarding and Chrome DevTools Protocol (CDP) helpers for a box.

Every forwarded port uses a Unix domain socket inside /run/box (which is already bind-mounted
between the box and the host) bridged by socat. That keeps default box startup and idle RAM
untouched, avoids host port collisions between boxes, and leaves nothing behind when the box ends.
"""

import contextlib
import json
import os
import signal
import socket
import subprocess
import time

from box import quiet, systemctl
from screen import Failed

DEFAULT_CDP_PORT = 9222
SOCAT = "@tools@/socat"


def _check_port(port, allow_zero=False):
    low = 0 if allow_zero else 1
    if not isinstance(port, int) or port < low or port > 65535:
        raise Failed(f"port must be between {low} and 65535, got {port}")


def socket_path(box, port):
    return f"{box.dir}/fwd-{port}.sock"


def port_file(box, port):
    return f"{box.dir}/fwd-{port}.port"


def unit_name(box, port):
    return f"agos-box-fwd-{box.name}-{port}.service"


def _unix_alive(path):
    if not os.path.exists(path):
        return False
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as probe:
        probe.settimeout(0.5)
        try:
            probe.connect(path)
            return True
        except OSError:
            return False


def _tcp_alive(host_port):
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.settimeout(0.2)
        try:
            probe.connect(("127.0.0.1", host_port))
            return True
        except OSError:
            return False


def _read_active_port(box, port):
    try:
        with open(port_file(box, port)) as file:
            value = int(file.read().strip())
    except (OSError, ValueError):
        return None
    return value if _tcp_alive(value) else None


def _pick_free_port(preferred=None):
    if preferred is not None:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
            probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                probe.bind(("127.0.0.1", preferred))
                return preferred
            except OSError:
                pass
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def _choose_host_port(port, host_port):
    if host_port is None:
        return _pick_free_port(port)
    _check_port(host_port, allow_zero=True)
    return _pick_free_port() if host_port == 0 else host_port


def _socat_args(listen_port, unix_sock):
    return [
        SOCAT,
        "-d1",
        f"TCP-LISTEN:{listen_port},bind=127.0.0.1,fork,reuseaddr",
        f"UNIX-CONNECT:{unix_sock}",
    ]


def ensure_box_socket(box, port):
    """Starts socat inside the box to expose 127.0.0.1:PORT as /run/box/fwd-PORT.sock."""
    _check_port(port)
    sock = socket_path(box, port)
    if _unix_alive(sock):
        return sock
    script = (
        'sock=$1; pidfile=$2; port=$3; '
        'if [ -S "$sock" ] && [ -s "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then exit 0; fi; '
        'rm -f "$sock"; '
        'setsid --fork sh -c \'echo $$ >"$1"; exec socat "UNIX-LISTEN:$2,fork,reuseaddr,mode=0600" "TCP:127.0.0.1:$3"\' '
        'sh "$pidfile" "$sock" "$port" </dev/null >/run/box/fwd-"$port".log 2>&1'
    )
    done = quiet(*box.exec(), "sh", "-c", script, "sh", f"/run/box/fwd-{port}.sock", f"/run/box/fwd-{port}.pid", str(port))
    if done.returncode != 0:
        raise Failed(f"cannot start box forwarder for port {port}: {(done.stdout + done.stderr).strip()}")
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline:
        if os.path.exists(sock):
            return sock
        time.sleep(0.005)
    raise Failed(f"forwarder socket for port {port} did not appear")


def _wait_tcp(port, unit=None, proc=None, timeout=3.0):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if _tcp_alive(port):
            return True
        if proc is not None and proc.poll() is not None:
            return False
        if unit is not None and systemctl("show", "--value", "--property=ActiveState", unit).stdout.strip() in ("failed", "inactive"):
            return False
        time.sleep(0.005)
    return False


def _write_port(path, value):
    tmp = f"{path}.tmp"
    with open(tmp, "w") as file:
        file.write(f"{value}\n")
    os.replace(tmp, path)


def _forward_stay(box, port, sock, host_port):
    chosen = _choose_host_port(port, host_port)
    proc = subprocess.Popen(_socat_args(chosen, sock), stdin=subprocess.DEVNULL)
    stopping = False

    def _stop(*_):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)
    pfile = port_file(box, port)
    try:
        if not _wait_tcp(chosen, proc=proc):
            raise Failed(f"forwarder for port {port} did not bind 127.0.0.1:{chosen}")
        _write_port(pfile, chosen)
        print(f"127.0.0.1:{chosen}", flush=True)
        while not stopping and proc.poll() is None:
            if not os.path.exists(box.screen) or not os.path.exists(sock):
                break
            time.sleep(0.25)
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        with contextlib.suppress(FileNotFoundError):
            os.remove(pfile)


def start_forward(box, port, host_port=None, stay=False, sock=None):
    """Forwards box TCP PORT to host 127.0.0.1 using socat. Returns '127.0.0.1:HOST_PORT'."""
    _check_port(port)
    if stay:
        sock = sock or ensure_box_socket(box, port)
        _forward_stay(box, port, sock, host_port)
        return None

    active = _read_active_port(box, port)
    if active is not None and host_port in (None, 0, active):
        if sock is not None or _unix_alive(socket_path(box, port)):
            return f"127.0.0.1:{active}"

    pfile = port_file(box, port)
    unit = unit_name(box, port)
    if os.path.exists(pfile):
        systemctl("stop", unit)
        with contextlib.suppress(FileNotFoundError):
            os.remove(pfile)

    sock = sock or ensure_box_socket(box, port)
    attempts = 2 if host_port in (None, 0) else 1
    for attempt in range(attempts):
        chosen = _choose_host_port(port, host_port if attempt == 0 else 0)
        started = quiet(
            "@systemd@/systemd-run", "--user", "--quiet", "--collect",
            f"--unit={unit}", "--slice=agos-box.slice",
            "--expand-environment=no", "--setenv=PATH",
            f"--description=Forward port {port} of box {box.name}",
            "-p", f"BindsTo={box.unit}",
            "-p", f"After={box.unit}",
            "-p", "KillMode=control-group",
            "-p", "TimeoutStopSec=3",
            *_socat_args(chosen, sock),
        )
        if started.returncode != 0:
            raise Failed(f"cannot start forwarder for port {port}: {started.stderr.strip()}")
        if _wait_tcp(chosen, unit=unit):
            _write_port(pfile, chosen)
            return f"127.0.0.1:{chosen}"
        systemctl("stop", unit)
    raise Failed(f"forwarder for port {port} did not become ready")


def stop_forward(box, port):
    """Stops forwarding PORT for this box."""
    _check_port(port)
    systemctl("stop", unit_name(box, port))
    with contextlib.suppress(FileNotFoundError):
        os.remove(port_file(box, port))
    if box.alive():
        pfile = f"/run/box/fwd-{port}.pid"
        sock = f"/run/box/fwd-{port}.sock"
        quiet(*box.exec(), "sh", "-c",
              'if [ -s "$1" ]; then kill "$(cat "$1")" 2>/dev/null || true; rm -f "$1"; fi; rm -f "$2"',
              "sh", pfile, sock)


def list_forwards(box):
    """Lists active port forwards for this box."""
    rows = []
    if os.path.isdir(box.dir):
        for entry in sorted(os.listdir(box.dir)):
            if entry.startswith("fwd-") and entry.endswith(".port"):
                raw = entry[4:-5]
                if not raw.isdigit():
                    continue
                port = int(raw)
                active = _read_active_port(box, port)
                if active is not None:
                    rows.append(f"{port}\t127.0.0.1:{active}")
    return "\n".join(rows) or "no forwards"


def _http_get_unix(unix_sock, path, port):
    """Reads an HTTP/1.1 response from a Unix socket, stopping as soon as Content-Length bytes arrive."""
    req = f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n".encode()
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(2.0)
        conn.connect(unix_sock)
        conn.sendall(req)
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = conn.recv(65536)
            if not chunk:
                break
            buf += chunk
        header, sep, body = buf.partition(b"\r\n\r\n")
        if not sep:
            return None, b""
        lines = header.decode("latin1", errors="replace").split("\r\n")
        parts = lines[0].split()
        code = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else None
        length = None
        for line in lines[1:]:
            if line.lower().startswith("content-length:"):
                raw_len = line.split(":", 1)[1].strip()
                if raw_len.isdigit():
                    length = int(raw_len)
                break
        while length is None or len(body) < length:
            chunk = conn.recv(65536)
            if not chunk:
                break
            body += chunk
        if length is not None:
            body = body[:length]
    return code, body


def cdp(box, host_port: int = 0):
    """Print the Chromium CDP endpoint (URL and WebSocket debugger URL) forwarded to host loopback."""
    cdp_port = DEFAULT_CDP_PORT
    sock = ensure_box_socket(box, cdp_port)
    info = None
    deadline = time.monotonic() + 3.0
    while time.monotonic() < deadline:
        try:
            code, body = _http_get_unix(sock, "/json/version", cdp_port)
            if code == 200:
                info = json.loads(body.decode("utf-8"))
                break
        except (OSError, ValueError):
            pass
        time.sleep(0.05)
    if info is None:
        raise Failed(
            f"no browser is listening for CDP on port {cdp_port}. "
            "Start one with: agos box open URL"
        )
    target = start_forward(box, cdp_port, host_port=host_port if host_port else None, sock=sock)
    ws_url = info.get("webSocketDebuggerUrl", "")
    if ws_url:
        ws_url = ws_url.replace(f"127.0.0.1:{cdp_port}", target).replace(f"localhost:{cdp_port}", target)
    return json.dumps({
        "url": f"http://{target}",
        "webSocketDebuggerUrl": ws_url,
        "browser": info.get("Browser", ""),
        "protocolVersion": info.get("Protocol-Version", ""),
        "socket": sock,
    })
