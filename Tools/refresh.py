#!/usr/bin/env python3
"""Keeps FreeTube installed on a free Apple account, where an install stops working 7 days after
it was signed.

Run every hour by freetube-refresh.timer (see Tools/systemd). When the iPhone is reachable, by
USB or over Wi-Fi (with netmuxd.service running), and the install has REFRESH_DAYS or fewer
days left, it rebuilds and reinstalls; subscriptions, playlists, history and settings survive. When the phone is not reachable and the last known expiry is close, it shows a desktop
notification (at most every 12 hours).

    Tools/refresh.py          refresh if due
    Tools/refresh.py --check  only report the expiry and what it would do
"""
import os
import plistlib
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REFRESH_DAYS = float(os.environ.get("REFRESH_DAYS", 3))
PROJECT = Path(__file__).resolve().parent.parent
XTOOL = PROJECT.parent / "hyprwhspr-diction" / "xtool-patched" / ".build" / "release" / "xtool"  # same toolchain and Apple login
STATE = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local" / "state")) / "freetube-ios"
DAY = 86400

# With netmuxd running, talk through its socket: it passes USB through to usbmuxd and adds the
# phone when it is on the same Wi-Fi. libimobiledevice and xtool both honour this variable.
NETMUXD = Path(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}")) / "netmuxd.sock"
if NETMUXD.exists():
    os.environ["USBMUXD_SOCKET_ADDRESS"] = f"UNIX:{NETMUXD}"


def notify(title, body):
    subprocess.run(["notify-send", "-a", "FreeTube", title, body], check=False)


def phone():
    """(udid, "usb" or "network") of a reachable iPhone, USB first, or None."""
    for flag, via in (("-l", "usb"), ("-n", "network")):
        found = subprocess.run(["idevice_id", flag], capture_output=True, text=True).stdout.split()
        if found:
            return found[0], via
    return None


def expiry_on_phone(udid, via):
    """When the installed FreeTube stops working, or None if not installed."""
    network = ["-n"] if via == "network" else []
    with tempfile.TemporaryDirectory() as tmp:
        if subprocess.run(["ideviceprovision", "-u", udid, *network, "copy", tmp], capture_output=True).returncode:
            raise RuntimeError("could not read profiles; is the phone unlocked and trusted?")
        newest = {}  # app or keyboard identifier -> latest expiry
        for profile in Path(tmp).iterdir():
            signed = subprocess.run(
                ["openssl", "smime", "-inform", "der", "-verify", "-noverify", "-in", str(profile)],
                capture_output=True,
            ).stdout
            if not signed:
                continue
            info = plistlib.loads(signed)
            app_id = info.get("Entitlements", {}).get("application-identifier", "")
            if app_id.endswith(".com.blackout.FreeTube"):
                newest[app_id] = max(newest.get(app_id, 0), info["ExpirationDate"].timestamp())
        # Old profiles linger after a reinstall, so only the newest counts.
        return min(newest.values()) if newest else None


def reinstall(udid, via):
    """Builds and installs, inside a pseudo-terminal: xtool's network code fails without one.
    xtool may ask a question (a new login, revoking a certificate); with no one to answer, it
    fails, and the notification says to run it by hand."""
    log = STATE / "last-refresh.log"
    command = (f"cd {PROJECT} && {XTOOL} dev build -c release"
               f" && {XTOOL} install --udid {udid} --{via} xtool/FreeTube.app")
    result = subprocess.run(
        ["timeout", "900", "script", "-qec", command, str(log)], stdin=subprocess.DEVNULL, check=False
    )
    return result.returncode == 0


def main():
    check_only = "--check" in sys.argv
    STATE.mkdir(parents=True, exist_ok=True)
    known_expiry = STATE / "expiry"
    last_nag = STATE / "last-reminder"
    now = time.time()

    found = phone()
    if found is None:
        if not known_expiry.exists():
            print("phone not reachable, expiry unknown")
            return
        left = (float(known_expiry.read_text()) - now) / DAY
        print(f"phone not reachable by USB or Wi-Fi; install expires in {left:.1f} days")
        recently_nagged = last_nag.exists() and now - float(last_nag.read_text()) < 12 * 3600
        if left <= REFRESH_DAYS and not recently_nagged and not check_only:
            notify("FreeTube needs your iPhone",
                   f"It stops working in {max(left, 0):.0f} days. Plug the phone in, or unlock it on "
                   "the same Wi-Fi as this computer, to reinstall it.")
            last_nag.write_text(str(now))
        return

    udid, via = found
    try:
        expiry = expiry_on_phone(udid, via)
    except RuntimeError as error:  # usually locked: try again next hour
        print(f"phone reachable by {via}, but {error}")
        return
    left = (expiry - now) / DAY if expiry else 0
    print(f"phone reachable by {via}; " + (f"install expires in {left:.1f} days" if expiry else "FreeTube not installed"))
    if expiry:
        known_expiry.write_text(str(expiry))
    if left > REFRESH_DAYS or check_only:
        return

    print(f"refreshing over {via}...")
    if reinstall(udid, via) and (new := expiry_on_phone(udid, via)) and new > now + 6 * DAY:
        known_expiry.write_text(str(new))
        notify("FreeTube refreshed", f"Reinstalled over {'Wi-Fi' if via == 'network' else 'USB'}; good for another 7 days.")
        print("refreshed")
    else:
        notify("FreeTube refresh failed",
               f"Run it by hand to see why: cd {PROJECT} && Tools/refresh.py  (log: {STATE / 'last-refresh.log'})")
        sys.exit(1)


if __name__ == "__main__":
    main()
