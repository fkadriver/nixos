"""Relay Tether's iPhone notification popups from one daily driver to others.

Two modes:

  relay HOST...  Watch this session's bus for Notify calls made by tetherd
                 and repeat each iPhone popup on every HOST over Tailscale
                 SSH (runs as a user service on the host whose Bluetooth can
                 mirror notifications, i.e. latitude).
  show           Read one relayed notification as JSON on stdin and show it
                 on this host's desktop (what `relay` runs on the far side).

Only popups tetherd itself posts are relayed, so Tether's per-app mutes, its
Messages handling and its backlog/replay suppression all apply unchanged.
Tether's own prompts (trust this network?, file received) are skipped: they
carry the `resident` hint, phone popups don't. Relayed copies are display
only, since the actions behind a popup live in latitude's tetherd.
"""

import base64
import hashlib
import json
import os
import queue
import subprocess
import sys
import threading
import time

MATCH = ("type='method_call',interface='org.freedesktop.Notifications',"
         "member='Notify'")
SSH_TIMEOUT = 15        # seconds per delivery attempt
BACKOFF = 60            # after a failed delivery, drop that host's popups this long
MAX_AGE = 120           # the far side ignores anything older than this
MAX_ICON = 256 * 1024   # bytes; larger icon files are sent by name only
RELAY_MESSAGES = os.environ.get("RELAY_MESSAGES", "0") == "1"


def log(msg):
    print(msg, file=sys.stderr, flush=True)


# --- relay side ----------------------------------------------------------

_sender_is_tetherd = {}


def is_tetherd(sender):
    """True when the bus connection `sender` belongs to a tetherd process."""
    if sender in _sender_is_tetherd:
        return _sender_is_tetherd[sender]
    result = False
    try:
        out = subprocess.run(
            ["busctl", "--user", "call", "org.freedesktop.DBus",
             "/org/freedesktop/DBus", "org.freedesktop.DBus",
             "GetConnectionUnixProcessID", "s", sender],
            capture_output=True, text=True, timeout=5, check=True).stdout
        pid = int(out.split()[1])
        result = "tetherd" in os.readlink(f"/proc/{pid}/exe")
    except (subprocess.SubprocessError, OSError, ValueError, IndexError):
        pass
    _sender_is_tetherd[sender] = result
    return result


def hint(hints, name):
    value = hints.get(name)
    return value.get("data") if isinstance(value, dict) else None


def build_payload(data):
    app_name, _replaces, icon, summary, body, _actions, hints, _timeout = data
    if hint(hints, "resident"):
        return None                     # Tether's own prompt, not the phone
    if hint(hints, "x-kde-origin-name") != "iPhone" and not hint(
            hints, "x-kde-display-appname"):
        return None
    shown_app = hint(hints, "x-kde-display-appname") or app_name or "iPhone"
    if shown_app == "Messages" and not RELAY_MESSAGES:
        return None                     # MAP delivers these on each host
    payload = {
        "time": time.time(),
        "app": shown_app,
        "summary": summary,
        "body": body,
        "icon": icon,
        "urgency": hint(hints, "urgency"),
    }
    path = icon[7:] if icon.startswith("file://") else icon
    if path.startswith("/"):
        try:
            if os.path.getsize(path) <= MAX_ICON:
                with open(path, "rb") as f:
                    payload["icon_data"] = base64.b64encode(f.read()).decode()
                payload["icon_ext"] = os.path.splitext(path)[1] or ".png"
        except OSError:
            pass
    return payload


def deliver(host, payload):
    subprocess.run(
        ["tailscale", "ssh", f"scott@{host}", "tether-notify-relay", "show"],
        input=json.dumps(payload), text=True, timeout=SSH_TIMEOUT,
        check=True, capture_output=True)


def sender_thread(host, q):
    failed_at = 0.0
    while True:
        payload = q.get()
        if time.time() - failed_at < BACKOFF:
            continue                    # host just failed; don't pile up
        try:
            deliver(host, payload)
            if failed_at:
                log(f"{host}: delivering again")
            failed_at = 0.0
        except (subprocess.SubprocessError, OSError) as e:
            err = getattr(e, "stderr", "") or e
            log(f"{host}: delivery failed ({str(err).strip()[:200]}); "
                f"dropping popups for {BACKOFF}s")
            failed_at = time.time()


def relay(hosts):
    queues = {}
    for host in hosts:
        queues[host] = queue.Queue(maxsize=50)
        threading.Thread(target=sender_thread, args=(host, queues[host]),
                         daemon=True).start()
    log(f"relaying tetherd popups to {', '.join(hosts)}")
    mon = subprocess.Popen(
        ["busctl", "--user", "monitor", "--json=short", "--match", MATCH],
        stdout=subprocess.PIPE, text=True)
    for line in mon.stdout:
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        if msg.get("member") != "Notify" or msg.get("type") != "method_call":
            continue
        if not is_tetherd(msg.get("sender", "")):
            continue
        payload = build_payload(msg["payload"]["data"])
        if payload is None:
            continue
        log(f"relaying: {payload['app']}: {payload['summary']}")
        for q in queues.values():
            try:
                q.put_nowait(payload)
            except queue.Full:
                pass
    sys.exit(f"busctl monitor exited ({mon.wait()})")


# --- show side -----------------------------------------------------------

def show():
    payload = json.load(sys.stdin)
    if time.time() - payload.get("time", 0) > MAX_AGE:
        return
    icon = payload.get("icon") or "smartphone"
    if payload.get("icon_data"):
        raw = base64.b64decode(payload["icon_data"])
        cache = os.path.join(os.environ.get("XDG_CACHE_HOME")
                             or os.path.expanduser("~/.cache"),
                             "tether-notify-relay")
        os.makedirs(cache, exist_ok=True)
        icon = os.path.join(cache, hashlib.sha256(raw).hexdigest()[:16]
                            + payload.get("icon_ext", ".png"))
        if not os.path.exists(icon):
            with open(icon, "wb") as f:
                f.write(raw)
    elif icon.startswith("/") and not os.path.exists(icon):
        icon = "smartphone"
    app = payload.get("app") or "iPhone"
    hints = ["x-kde-display-appname", "s", app,
             "x-kde-origin-name", "s", "iPhone (via latitude)",
             "desktop-entry", "s", "tether-gtk"]
    if payload.get("urgency") is not None:
        hints += ["urgency", "y", str(payload["urgency"])]
    # Tailscale SSH sessions don't get the desktop session's environment.
    env = dict(os.environ)
    env.setdefault("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")
    env.setdefault("DBUS_SESSION_BUS_ADDRESS",
                   f"unix:path={env['XDG_RUNTIME_DIR']}/bus")
    subprocess.run(
        ["busctl", "--user", "call", "--", "org.freedesktop.Notifications",
         "/org/freedesktop/Notifications", "org.freedesktop.Notifications",
         "Notify", "susssasa{sv}i", app, "0", icon,
         payload.get("summary", ""), payload.get("body", ""), "0",
         str(len(hints) // 3), *hints, "-1"],
        env=env, check=True, capture_output=True)


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "relay":
        relay(sys.argv[2:])
    elif len(sys.argv) == 2 and sys.argv[1] == "show":
        show()
    else:
        sys.exit(__doc__)
