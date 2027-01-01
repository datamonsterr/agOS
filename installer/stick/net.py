"""The network and the clock. A cable works by itself, and iwd connects to a Wi-Fi."""

import concurrent.futures
import email.utils
import json
import os
import re
import socket
import subprocess
import time
import urllib.error
import urllib.request

import saved

CACHE = "cache.nixos.org"
IWD = "net.connman.iwd"


class NoNetwork(Exception):
    pass


def has_address():
    out = subprocess.run(["ip", "-json", "route", "show", "default"], capture_output=True, text=True)
    return any(json.loads(out.stdout or "[]"))


def addresses():
    out = subprocess.run(["ip", "-json", "address", "show", "scope", "global", "up"], capture_output=True, text=True)
    return addresses_in(json.loads(out.stdout or "[]"))


def addresses_in(links):
    """What "scope" and "up" leave out is still in the list, as an empty {}."""
    return [a["local"] for link in links for a in link.get("addr_info", []) if a.get("family") == "inet"]


def own_addresses():
    out = subprocess.run(["ip", "-json", "address", "show"], capture_output=True, text=True)
    return {a["local"] for link in json.loads(out.stdout or "[]") for a in link.get("addr_info", []) if "local" in a}


def probe():
    """Asks the package cache without encryption, because that needs a right clock. Gives its time.
    Another answer comes from a network that wants a sign-in first."""
    request = urllib.request.Request(f"http://{CACHE}/nix-cache-info")
    try:
        with urllib.request.urlopen(request, timeout=6) as answer:
            text, date = answer.read(4096), answer.headers["Date"] or ""
    except (OSError, ValueError) as error:
        raise NoNetwork(f"No answer from {CACHE}: {getattr(error, 'reason', error)}") from error
    if b"StoreDir" not in text:
        raise NoNetwork("This network wants a sign-in on a page of its own. Use another one")
    try:
        return email.utils.parsedate_to_datetime(date).timestamp()
    except ValueError as error:
        raise NoNetwork(f"{CACHE} did not say what time it is") from error


def correct_clock(right, keep=True):
    """A computer with an empty battery starts in a year in which no certificate is valid. True if it was
    wrong. With `keep`, the computer also has it after a restart."""
    wrong = abs(time.time() - right) > 60
    if wrong:
        time.clock_settime(time.CLOCK_REALTIME, right)
        if keep:
            keep_clock()
    return wrong


def keep_clock():
    subprocess.run(["hwclock", "--systohc", "--utc"], capture_output=True)


def zone_of_network(zones):
    """The first time zone of the country that this network is in, or None. `zones` is the file zone.tab."""
    try:
        with urllib.request.urlopen("https://www.cloudflare.com/cdn-cgi/trace", timeout=5) as answer:
            found = re.search(r"^loc=([A-Z]{2})$", answer.read(4096).decode(), re.M)
    except (OSError, ValueError):
        return None
    return first_zone(zones, found[1]) if found else None


def first_zone(zones, country):
    for line in zones.splitlines():
        fields = line.split("\t")
        if fields[0] == country and len(fields) > 2:
            return fields[2]
    return None


def names_in_use(names):
    """Of these names, the ones that the network knows for another machine. Some networks have an answer for
    every name, and then theirs say nothing."""
    own = own_addresses()

    def known(name):
        try:
            return any(address[0].split("%")[0] not in own for *_, address in socket.getaddrinfo(name, None))
        except OSError:
            return False

    pool = concurrent.futures.ThreadPoolExecutor(16)
    nonsense = f"agos-{os.urandom(6).hex()}"
    asked = {(n, d): pool.submit(known, n + d) for n in [nonsense, *names] for d in ("", ".local", ".lan")}
    concurrent.futures.wait(asked.values(), timeout=3)
    pool.shutdown(wait=False, cancel_futures=True)
    yes = {key for key, job in asked.items() if job.done() and not job.cancelled() and job.result()}
    return {n for n in names for d in ("", ".local", ".lan") if (n, d) in yes and (nonsense, d) not in yes}


def github_keys(user):
    if not re.fullmatch(r"[A-Za-z0-9](-?[A-Za-z0-9])*", user) or len(user) > 39:
        raise saved.Bad("this is not a GitHub user name")
    try:
        with urllib.request.urlopen(f"https://github.com/{user}.keys", timeout=10) as answer:
            lines = answer.read(1 << 20).decode().splitlines()
    except urllib.error.HTTPError as error:
        raise saved.Bad(f"GitHub has no user {user}" if error.code == 404 else f"GitHub says {error.code}") from error
    except OSError as error:
        raise saved.Bad(f"No answer from github.com: {getattr(error, 'reason', error)}") from error
    if not lines:
        raise saved.Bad(f"{user} has no SSH key on GitHub")
    # GitHub leaves the comment out. This one says where the key is from.
    return [show_key(f"{line} {user}@github") for line in lines]


def show_key(key):
    key = saved.check_key(key)
    kind, _, *comment = key.split(" ", 2)
    return {"key": key, "type": kind, "comment": comment[0] if comment else "", "fingerprint": saved.fingerprint(key)}


# Wi-Fi. iwd reads the password from its own file, so it is never an argument of a program.


def busctl(*args):
    done = subprocess.run(["busctl", "--json=short", *args], capture_output=True, text=True)
    if done.returncode:
        raise NoNetwork(done.stderr.strip())
    return json.loads(done.stdout) if done.stdout.strip() else {}


def objects():
    try:
        answer = busctl("call", IWD, "/", "org.freedesktop.DBus.ObjectManager", "GetManagedObjects")
    except NoNetwork:
        return {}
    return {
        path: {name: {k: v["data"] for k, v in values.items()} for name, values in parts.items()}
        for path, parts in answer["data"][0].items()
    }


def stations(found):
    return [path for path, parts in found.items() if f"{IWD}.Station" in parts]


def scan_wifi():
    """Starts a search. It fails when one runs already, and that is fine."""
    for path in stations(objects()):
        subprocess.run(["busctl", "call", IWD, path, f"{IWD}.Station", "Scan"], capture_output=True)


def wifi():
    """The networks that a password or nothing opens, the best one first."""
    found, networks, seen = objects(), [], set()
    for station in stations(found):
        try:
            ordered = busctl("call", IWD, station, f"{IWD}.Station", "GetOrderedNetworks")["data"][0]
        except NoNetwork:
            continue
        for path, signal in ordered:
            network = found.get(path, {}).get(f"{IWD}.Network")
            if network and network["Name"] not in seen:
                seen.add(network["Name"])
                networks.append({
                    "ssid": network["Name"],
                    "security": network["Type"],
                    "connected": network["Connected"],
                    # iwd gives hundredths of dBm. -55 is a good signal and -80 a bad one.
                    "bars": 1 + sum(signal / 100 > limit for limit in (-80, -67, -55)),
                })
    return {"card": bool(stations(found)), "networks": networks}


def psk_file(ssid, password):
    """The name and the text of the file, as iwd.network(5) describes them."""
    plain = re.fullmatch(r"[A-Za-z0-9 _-]+", ssid)
    name = ssid if plain else "=" + ssid.encode().hex()
    if not password:
        return f"{name}.open", ""
    if not 8 <= len(password.encode()) <= 63:
        raise saved.Bad("a Wi-Fi password has 8 to 63 characters")
    text = password.replace("\\", "\\\\")
    if text.startswith(" "):
        text = "\\s" + text[1:]
    return f"{name}.psk", f"[Security]\nPassphrase={text}\n"


def write_wifi(folder, ssid, password):
    name, text = psk_file(ssid, password)
    os.makedirs(folder, mode=0o700, exist_ok=True)
    fd = os.open(f"{folder}/{name}", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as file:
        file.write(text)
    return f"{folder}/{name}"


def connect(ssid, password):
    path = next((p for p, parts in objects().items() if parts.get(f"{IWD}.Network", {}).get("Name") == ssid), None)
    if not path:
        raise NoNetwork(f"{ssid} is not there now")
    file = write_wifi("/var/lib/iwd", ssid, password)
    # iwd sees the new file by itself, a moment later.
    time.sleep(0.5)
    done = subprocess.run(["busctl", "call", "--timeout=40", IWD, path, f"{IWD}.Network", "Connect"], capture_output=True, text=True)
    if done.returncode:
        os.unlink(file)
        raise NoNetwork(f"{ssid} refused the connection. Is the password right?")
    for _ in range(40):
        if has_address():
            return
        time.sleep(0.5)
    raise NoNetwork(f"{ssid} gives this machine no address")
