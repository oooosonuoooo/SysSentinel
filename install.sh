#!/usr/bin/env bash
set -Eeuo pipefail

echo "[1/6] Stopping and disabling any old watchdog services..."
systemctl --user stop watchdog_guard.service 2>/dev/null || true
systemctl --user stop watchdog.service 2>/dev/null || true
systemctl --user disable watchdog_guard.service 2>/dev/null || true
systemctl --user disable watchdog.service 2>/dev/null || true
sudo systemctl stop cpu-watchdog.service ram-watchdog.service 2>/dev/null || true
sudo systemctl disable cpu-watchdog.service ram-watchdog.service 2>/dev/null || true

echo "[2/6] Killing stray watchdog processes..."
pkill -f 'watchdog_gui.py' 2>/dev/null || true
pkill -f 'watchdog_guard.py' 2>/dev/null || true
sleep 1

echo "[3/6] Installing/upgrading required system packages..."
sudo apt-get update -q
sudo apt-get install -y python3 python3-venv python3-tk xdotool libnotify-bin \
    gir1.2-ayatanaappindicator3-0.1 libayatana-appindicator3-1 \
    python3-gi python3-gi-cairo gir1.2-gtk-3.0

# Detect the real non-root user (in case script is run via sudo)
REAL_USER="${SUDO_USER:-$USER}"
REAL_HOME=$(getent passwd "$REAL_USER" | cut -d: -f6)
# When called via sudo, HOME may point to /root – correct it
HOME="$REAL_HOME"

if [ -z "$REAL_HOME" ]; then
    echo "Could not resolve the home directory for user '$REAL_USER'." >&2
    exit 1
fi

run_as_real_user() {
    if [ "$(id -u)" -eq 0 ] && [ "$REAL_USER" != "root" ]; then
        sudo -H -u "$REAL_USER" env HOME="$REAL_HOME" "$@"
    else
        env HOME="$REAL_HOME" "$@"
    fi
}

echo "[4/6] Setting up Python venv and installing packages..."
VENV_DIR="$REAL_HOME/.local/share/watchdog_guard_venv"
mkdir -p "$VENV_DIR"
# A sudo-created venv is root-owned, so repair ownership before running pip.
if [ "$(id -u)" -eq 0 ] && [ "$REAL_USER" != "root" ]; then
    chown -R "$REAL_USER:$REAL_USER" "$VENV_DIR"
elif [ -d "$VENV_DIR" ] && [ ! -w "$VENV_DIR" ]; then
    sudo chown -R "$REAL_USER:$REAL_USER" "$VENV_DIR"
fi
run_as_real_user python3 -m venv --system-site-packages "$VENV_DIR"

# Do not hide dependency failures: a missing pystray leaves the service in a
# restart loop and makes the installation look successful when it is not.
run_as_real_user "$VENV_DIR/bin/python" -m pip install --upgrade pip --quiet
run_as_real_user "$VENV_DIR/bin/python" -m pip install --upgrade \
    psutil pystray pillow platformdirs "notify-py" --quiet
run_as_real_user "$VENV_DIR/bin/python" -c \
    'import notifypy, PIL, platformdirs, psutil, pystray'

echo "[5/6] Deploying the Watchdog Guard app..."
mkdir -p "$REAL_HOME/.local/bin"
mkdir -p "$REAL_HOME/.config/WatchdogGuard"
mkdir -p "$REAL_HOME/.local/state/WatchdogGuard"
chown -R "$REAL_USER:$REAL_USER" "$REAL_HOME/.local" "$REAL_HOME/.config" 2>/dev/null || true

# ── Main Python application ──────────────────────────────────────────────────
cat > "$HOME/.local/bin/watchdog_guard.py" << 'PYCODE'
#!/usr/bin/env python3
"""
Watchdog Guard – a cross-platform CPU and memory watchdog

This program monitors overall system CPU and RAM usage and politely closes
misbehaving background processes when resource thresholds are repeatedly
exceeded. A system tray icon allows you to pause protection, adjust
thresholds, add applications to the safe list, view status and exit.
"""

from __future__ import annotations

import ctypes
import json
import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Iterable, Optional

# ── Ensure DISPLAY / XAUTHORITY are set before any Xlib / pystray import ────
def _setup_x11_env() -> None:
    """Detect and export X11 display variables when running inside systemd.

    systemd user services do not inherit the graphical-session environment.
    We try multiple strategies to resolve DISPLAY and XAUTHORITY so that
    pystray (which uses Xlib under the hood) can connect to the running X
    server.
    """
    if os.environ.get("DISPLAY"):
        return  # Already set – nothing to do.

    # Strategy 1: ask loginctl for the Display of the active X11 session
    try:
        out = subprocess.check_output(
            ["loginctl", "show-session", "--value", "-p", "Display"],
            text=True, stderr=subprocess.DEVNULL
        ).strip()
        if out:
            os.environ["DISPLAY"] = out
    except Exception:
        pass

    # Strategy 2: fall back to :0.0 which is the most common default
    if not os.environ.get("DISPLAY"):
        os.environ.setdefault("DISPLAY", ":0.0")

    # Strategy 3: locate .Xauthority
    if not os.environ.get("XAUTHORITY"):
        xauth = Path.home() / ".Xauthority"
        if xauth.exists():
            os.environ["XAUTHORITY"] = str(xauth)

    # Strategy 4: ensure DBUS_SESSION_BUS_ADDRESS is set for notifications
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        uid = os.getuid()
        bus_path = f"/run/user/{uid}/bus"
        if Path(bus_path).exists():
            os.environ["DBUS_SESSION_BUS_ADDRESS"] = f"unix:path={bus_path}"

# Run BEFORE any pystray / Xlib import
_setup_x11_env()

import psutil  # type: ignore
from PIL import Image, ImageDraw  # type: ignore
import pystray  # type: ignore
from platformdirs import user_config_path, user_state_path  # type: ignore

try:
    from notifypy import Notify  # type: ignore
    _HAS_NOTIFYPY = True
except Exception:
    _HAS_NOTIFYPY = False

APP_NAME = "Watchdog Guard"
CONFIG_DIR = user_config_path(APP_NAME)
STATE_DIR = user_state_path(APP_NAME)
CONFIG_DIR.mkdir(parents=True, exist_ok=True)
STATE_DIR.mkdir(parents=True, exist_ok=True)

SETTINGS_FILE = CONFIG_DIR / "settings.json"
LOG_FILE = STATE_DIR / "watchdog.log"
LOCK_FILE = STATE_DIR / "watchdog.lock"

DEFAULT_SETTINGS = {
    "active": True,
    "cpu_limit": 90,
    "ram_limit": 92,
    "cpu_strikes_required": 6,
    "ram_strikes_required": 4,
    "check_interval": 5,
    "min_process_age": 180,
    "safe_list": [
        "systemd", "xorg", "xwayland", "gnome", "wayland", "xfce",
        "plasma", "kde", "dbus", "pulseaudio", "pipewire", "wireplumber",
        "bash", "zsh", "fish", "python", "watchdog_guard", "pystray",
        "xdotool", "sudo", "su", "systemctl", "journalctl", "apt",
        "apt-get", "dpkg", "snap", "flatpak", "firefox", "chrome",
        "chromium", "brave", "code", "cursor", "gnome-terminal",
        "xfce4-terminal", "konsole", "terminator",
    ],
}

settings: dict[str, object] = DEFAULT_SETTINGS.copy()
running = True
cpu_strikes = 0
ram_strikes = 0
icon_ref: Optional[pystray.Icon] = None

def _log(msg: str) -> None:
    line = f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {msg}\n"
    try:
        with LOG_FILE.open("a", encoding="utf-8") as fh:
            fh.write(line)
    except Exception:
        pass

def _notify(title: str, message: str) -> None:
    _log(f"Notify: {title} – {message}")
    if _HAS_NOTIFYPY:
        try:
            notification = Notify()
            notification.title = title
            notification.message = message
            notification.send()
            return
        except Exception as exc:
            _log(f"notifypy failed: {exc}")
    if sys.platform.startswith("linux"):
        try:
            env = os.environ.copy()
            env.setdefault("DBUS_SESSION_BUS_ADDRESS", f"unix:path=/run/user/{os.getuid()}/bus")
            subprocess.Popen(
                ["notify-send", APP_NAME, message, "-i", "utilities-system-monitor"],
                env=env
            )
        except Exception as exc:
            _log(f"notify-send fallback failed: {exc}")

def load_settings() -> None:
    global settings
    try:
        if SETTINGS_FILE.exists():
            with SETTINGS_FILE.open("r", encoding="utf-8") as fh:
                saved = json.load(fh)
            merged = DEFAULT_SETTINGS.copy()
            for key, value in saved.items():
                if key == "safe_list" and isinstance(value, list):
                    merged[key] = [str(item).lower() for item in value]
                else:
                    merged[key] = value
            settings = merged
        else:
            save_settings()
    except Exception as exc:
        _log(f"Failed to load settings: {exc}")
        settings = DEFAULT_SETTINGS.copy()

def save_settings() -> None:
    try:
        with SETTINGS_FILE.open("w", encoding="utf-8") as fh:
            json.dump(settings, fh, indent=2)
    except Exception as exc:
        _log(f"Failed to save settings: {exc}")

def get_total_cpu_usage() -> float:
    return psutil.cpu_percent(interval=1.0)

def get_total_ram_usage() -> float:
    vm = psutil.virtual_memory()
    return vm.percent

def get_foreground_pid() -> Optional[int]:
    try:
        if sys.platform.startswith("win"):
            user32 = ctypes.windll.user32  # type: ignore[attr-defined]
            GetForegroundWindow = user32.GetForegroundWindow
            GetForegroundWindow.restype = ctypes.c_void_p
            hwnd = GetForegroundWindow()
            if not hwnd:
                return None
            pid = ctypes.c_ulong()
            user32.GetWindowThreadProcessId(ctypes.c_void_p(hwnd), ctypes.byref(pid))  # type: ignore[arg-type]
            return int(pid.value)
        elif sys.platform.startswith("linux"):
            win = subprocess.check_output(["xdotool", "getactivewindow"], text=True).strip()
            pid_str = subprocess.check_output(["xdotool", "getwindowpid", win], text=True).strip()
            return int(pid_str)
    except Exception as exc:
        _log(f"Foreground PID detection failed: {exc}")
        return None
    return None

def get_child_pids(pid: int) -> set[int]:
    protected: set[int] = {pid}
    try:
        proc = psutil.Process(pid)
        children = proc.children(recursive=True)
        for child in children:
            protected.add(child.pid)
    except Exception:
        pass
    return protected

def iter_processes_sorted(sort_key: str) -> Iterable[psutil.Process]:
    procs = []
    for proc in psutil.process_iter(['pid', 'name', 'memory_percent', 'create_time', 'cmdline']):
        try:
            procs.append(proc)
        except Exception:
            pass
    if sort_key == 'cpu':
        # psutil's first cpu_percent(None) call only primes its counter. Take
        # a short second sample so sorting and candidate selection use real
        # per-process CPU values instead of an all-zero first reading.
        for proc in procs:
            try:
                proc.cpu_percent(interval=None)
            except Exception:
                pass
        time.sleep(0.1)
        for proc in procs:
            try:
                proc.info['cpu_percent'] = proc.cpu_percent(interval=None)
            except Exception:
                proc.info['cpu_percent'] = 0.0
        procs.sort(key=lambda p: p.info.get('cpu_percent', 0.0), reverse=True)
    elif sort_key == 'mem':
        procs.sort(key=lambda p: p.info.get('memory_percent', 0.0), reverse=True)
    return procs

def is_safe_process(proc: psutil.Process, protected_pids: set[int], foreground_name: Optional[str]) -> bool:
    pid = proc.pid
    name = proc.info.get('name', '') or ''
    cmd = ' '.join(proc.info.get('cmdline', []) or [])
    text = (name + ' ' + cmd).lower()
    if pid == os.getpid() or pid == os.getppid():
        return True
    if pid in protected_pids:
        return True
    if foreground_name and name.lower() == foreground_name:
        return True
    try:
        age = time.time() - proc.create_time()
        if age < float(settings.get('min_process_age', 180)):
            return True
    except Exception:
        pass
    for safe in settings.get('safe_list', []):
        if isinstance(safe, str) and safe.lower() in text:
            return True
    return False

def polite_kill(proc: psutil.Process, reason: str) -> None:
    if not settings.get('active', True):
        return
    try:
        proc.terminate()
        _notify(APP_NAME, f"Politely asked '{proc.name()}' to close due to high {reason}.")
        proc.wait(timeout=8)
    except (psutil.NoSuchProcess, psutil.AccessDenied):
        return
    except psutil.TimeoutExpired:
        try:
            proc.kill()
            _notify(APP_NAME, f"Force closed '{proc.name()}' for high {reason}.")
        except Exception:
            pass
    except Exception as exc:
        _log(f"Kill failed for {proc.pid}: {exc}")

def handle_high_usage(sort_key: str, reason: str) -> None:
    if not settings.get('active', True):
        return
    fg_pid = get_foreground_pid()
    protected_pids: set[int] = set()
    fg_name: Optional[str] = None
    if fg_pid:
        protected_pids = get_child_pids(fg_pid)
        try:
            fg_name = psutil.Process(fg_pid).name().lower()
        except Exception:
            fg_name = None
    for proc in iter_processes_sorted('cpu' if sort_key == 'cpu' else 'mem'):
        try:
            if is_safe_process(proc, protected_pids, fg_name):
                continue
            if sort_key == 'cpu' and proc.info.get('cpu_percent', 0.0) < 30.0:
                continue
            if sort_key == 'mem' and proc.memory_percent() < 10.0:
                continue
            polite_kill(proc, reason)
            return
        except Exception:
            continue
    _log(f"High {reason} detected but no unsafe background process was selected.")

def monitor_loop() -> None:
    global cpu_strikes, ram_strikes
    interval = int(settings.get('check_interval', 5))
    while running:
        try:
            if settings.get('active', True):
                cpu_usage = get_total_cpu_usage()
                ram_usage = get_total_ram_usage()
                if cpu_usage >= float(settings.get('cpu_limit', 90)):
                    cpu_strikes += 1
                else:
                    cpu_strikes = 0
                if ram_usage >= float(settings.get('ram_limit', 92)):
                    ram_strikes += 1
                else:
                    ram_strikes = 0
                if ram_strikes >= int(settings.get('ram_strikes_required', 4)):
                    handle_high_usage('mem', 'RAM')
                    ram_strikes = 0
                if cpu_strikes >= int(settings.get('cpu_strikes_required', 6)):
                    handle_high_usage('cpu', 'CPU')
                    cpu_strikes = 0
            time.sleep(interval)
        except Exception as exc:
            _log(f"Monitor loop error: {exc}")
            time.sleep(interval)

def create_icon_image(active: bool) -> Image.Image:
    colour = (40, 160, 70) if active else (190, 50, 50)
    img = Image.new('RGB', (64, 64), colour)
    draw = ImageDraw.Draw(img)
    draw.ellipse((14, 14, 50, 50), fill='white')
    draw.rectangle((29, 8, 35, 56), fill=colour)
    return img

def toggle_protection(icon: pystray.Icon, item: pystray.MenuItem) -> None:
    settings['active'] = not settings.get('active', True)
    save_settings()
    icon.icon = create_icon_image(bool(settings['active']))
    if settings['active']:
        _notify(APP_NAME, "Protection is now ON.")
    else:
        _notify(APP_NAME, "Protection is now PAUSED. Nothing will be closed.")

def set_limits(icon: pystray.Icon, item: pystray.MenuItem) -> None:
    import tkinter as tk
    from tkinter import simpledialog
    root = tk.Tk()
    root.withdraw()
    try:
        cpu = simpledialog.askinteger(APP_NAME, "CPU trigger (%)", initialvalue=int(settings.get('cpu_limit', 90)), minvalue=50, maxvalue=100)
        ram = simpledialog.askinteger(APP_NAME, "RAM trigger (%)", initialvalue=int(settings.get('ram_limit', 92)), minvalue=50, maxvalue=100)
        age = simpledialog.askinteger(APP_NAME, "Do not close apps younger than (seconds)", initialvalue=int(settings.get('min_process_age', 180)), minvalue=30, maxvalue=3600)
        if cpu:
            settings['cpu_limit'] = int(cpu)
        if ram:
            settings['ram_limit'] = int(ram)
        if age:
            settings['min_process_age'] = int(age)
        save_settings()
        _notify(APP_NAME, f"Limits saved: CPU {settings['cpu_limit']}%, RAM {settings['ram_limit']}%.")
    finally:
        root.destroy()

def add_safe_app(icon: pystray.Icon, item: pystray.MenuItem) -> None:
    import tkinter as tk
    from tkinter import simpledialog
    root = tk.Tk()
    root.withdraw()
    try:
        app = simpledialog.askstring(APP_NAME, "Process name/substring to NEVER close:")
        if app:
            app = app.strip().lower()
            slist = settings.get('safe_list', [])
            if isinstance(slist, list) and app not in slist:
                slist.append(app)
                settings['safe_list'] = slist
                save_settings()
                _notify(APP_NAME, f"Added '{app}' to safe list.")
    finally:
        root.destroy()

def show_status(icon: pystray.Icon, item: pystray.MenuItem) -> None:
    import tkinter as tk
    from tkinter import messagebox
    root = tk.Tk()
    root.withdraw()
    msg = (
        f"Protection: {'ON' if settings.get('active', True) else 'PAUSED'}\n"
        f"CPU limit: {settings.get('cpu_limit', 90)}%\n"
        f"RAM limit: {settings.get('ram_limit', 92)}%\n"
        f"Min process age: {settings.get('min_process_age', 180)} seconds\n\n"
        f"Log file: {LOG_FILE}\n"
        f"Settings file: {SETTINGS_FILE}"
    )
    messagebox.showinfo(APP_NAME + " Status", msg)
    root.destroy()

def exit_app(icon: pystray.Icon, item: pystray.MenuItem) -> None:
    global running
    running = False
    settings['active'] = False
    save_settings()
    _notify(APP_NAME, "Watchdog Guard stopped. Nothing will be closed now.")
    icon.stop()
    threading.Timer(0.5, lambda: sys.exit(0)).start()

def main() -> None:
    import fcntl
    try:
        lock_fd = LOCK_FILE.open('w')
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        lock_fd.write(str(os.getpid()))
        lock_fd.flush()
    except (OSError, AttributeError):
        if LOCK_FILE.exists():
            try:
                pid = int(LOCK_FILE.read_text().strip())
                if psutil.pid_exists(pid):
                    _log("Another instance is already running. Exiting.")
                    return
            except Exception:
                pass
        LOCK_FILE.write_text(str(os.getpid()))
    except BlockingIOError:
        _log("Another instance is already running. Exiting.")
        return

    def handle_signal(signum: int, frame: Optional[object]) -> None:
        global running
        running = False
        settings['active'] = False
        save_settings()
        _log(f"Received signal {signum}; exiting.")
        if icon_ref:
            icon_ref.stop()

    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            signal.signal(sig, handle_signal)
        except Exception:
            pass

    load_settings()
    _log(f"Starting Watchdog Guard. DISPLAY={os.environ.get('DISPLAY', 'NOT SET')}")
    monitor_thread = threading.Thread(target=monitor_loop, daemon=True)
    monitor_thread.start()
    menu = pystray.Menu(
        pystray.MenuItem(lambda item: "Protection: ON" if settings.get('active', True) else "Protection: PAUSED", toggle_protection),
        pystray.MenuItem("Set CPU/RAM Limits", set_limits),
        pystray.MenuItem("Add App to Safe List", add_safe_app),
        pystray.MenuItem("Show Status", show_status),
        pystray.MenuItem("Exit", exit_app),
    )
    icon = pystray.Icon(APP_NAME, create_icon_image(bool(settings.get('active', True))), APP_NAME, menu)
    global icon_ref
    icon_ref = icon
    _notify(APP_NAME, "Watchdog Guard started.")
    icon.run()

if __name__ == '__main__':
    main()
PYCODE

chmod +x "$HOME/.local/bin/watchdog_guard.py"

# ── Wrapper launcher script ───────────────────────────────────────────────────
# This wrapper is invoked by systemd and ensures DISPLAY / XAUTHORITY / DBUS
# environment variables are always present before starting the Python app.
cat > "$HOME/.local/bin/watchdog_guard_launcher.sh" << 'LAUNCHER'
#!/usr/bin/env bash
# Watchdog Guard launcher – propagates X11/DBUS environment for systemd.

# Attempt to discover DISPLAY from loginctl if not already set
if [ -z "$DISPLAY" ]; then
    _display=$(loginctl show-session "$(loginctl --no-legend | awk '/active/ || /x11/ {print $1; exit}')" \
        --value -p Display 2>/dev/null || true)
    [ -n "$_display" ] && export DISPLAY="$_display"
fi

# Final fallback
export DISPLAY="${DISPLAY:-:0.0}"

# XAUTHORITY
if [ -z "$XAUTHORITY" ] && [ -f "$HOME/.Xauthority" ]; then
    export XAUTHORITY="$HOME/.Xauthority"
fi

# DBUS_SESSION_BUS_ADDRESS
_uid=$(id -u)
if [ -z "$DBUS_SESSION_BUS_ADDRESS" ] && [ -S "/run/user/${_uid}/bus" ]; then
    export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${_uid}/bus"
fi

export PYTHONUNBUFFERED=1

exec "$HOME/.local/share/watchdog_guard_venv/bin/python" \
     "$HOME/.local/bin/watchdog_guard.py" "$@"
LAUNCHER

chmod +x "$HOME/.local/bin/watchdog_guard_launcher.sh"

echo "[6/6] Creating and starting systemd service..."
mkdir -p "$HOME/.config/systemd/user"

cat > "$HOME/.config/systemd/user/watchdog_guard.service" << 'SERVICE'
[Unit]
Description=Watchdog Guard – Intelligent System Tray Resource Monitor
Documentation=https://github.com/oooosonuoooo/SysSentinel
After=graphical-session.target
Wants=graphical-session.target

[Service]
Type=simple
ExecStart=%h/.local/bin/watchdog_guard_launcher.sh
Restart=on-failure
RestartSec=10
# Give the graphical session time to be fully up on boot
ExecStartPre=/bin/sleep 5
# Pass the current X11 / DBUS environment explicitly via systemd import
# (populated by the XDG autostart / PAM session)
PassEnvironment=DISPLAY XAUTHORITY DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR XAUTHORITY
Environment=PYTHONUNBUFFERED=1

[Install]
WantedBy=graphical-session.target
SERVICE

# Run systemd user commands as the real non-root user
_REAL_UID=$(id -u "$REAL_USER" 2>/dev/null || echo "1000")
_DBUS="unix:path=/run/user/${_REAL_UID}/bus"
_XDG="/run/user/${_REAL_UID}"

run_as_user() {
    sudo -u "$REAL_USER" \
        DBUS_SESSION_BUS_ADDRESS="$_DBUS" \
        XDG_RUNTIME_DIR="$_XDG" \
        HOME="$REAL_HOME" \
        "$@"
}

# Import current X11 env into the systemd user manager
_DISPLAY=$(run_as_user loginctl show-session --value -p Display 2>/dev/null || echo ":0.0")
run_as_user systemctl --user import-environment DISPLAY XAUTHORITY DBUS_SESSION_BUS_ADDRESS XDG_RUNTIME_DIR 2>/dev/null || true
run_as_user env DISPLAY="${_DISPLAY}" systemctl --user import-environment DISPLAY 2>/dev/null || true

run_as_user systemctl --user daemon-reload
run_as_user systemctl --user enable watchdog_guard.service
run_as_user systemctl --user restart watchdog_guard.service

echo
echo "Done! Watchdog Guard deployed with X11 display fix."
echo "Checking service status in 8 seconds..."
sleep 8
run_as_user systemctl --user status watchdog_guard.service --no-pager -l 2>&1 || true
echo "---"
echo "Log: $REAL_HOME/.local/state/WatchdogGuard/watchdog.log"
