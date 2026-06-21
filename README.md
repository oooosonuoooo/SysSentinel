# Watchdog Guard: Intelligent Resource Monitor

**Watchdog Guard** is a lightweight, cross-platform background utility designed to protect your system from misbehaving applications. By continuously monitoring overall CPU and RAM usage, it automatically identifies and closes resource-hogging background processes before they can freeze your computer or drain your battery.

---

## 🛡️ Core Description & Features

Watchdog Guard sits quietly in your system tray and monitors system metrics. It employs a **"Strike" System** to ensure it only acts when a process persistently misbehaves, avoiding accidental closures during temporary loading spikes.

### Key Features:
* **Safe by Default:** It will *never* close the application you are currently using (the active foreground window).
* **Graceful Termination:** When a rogue process is identified, Watchdog Guard sends a polite termination request first. It only forces a kill if the process refuses to close after a grace period.
* **Smart Filtering:** It ignores brand new processes (giving them time to start up) and critical system components.
* **Persistent Safe List:** Users can specify a list of substrings or process names that should never be closed under any circumstances.
* **Native Desktop Notifications:** Keeps you informed via your operating system's native notification system whenever a process is closed or settings are changed.

---

## 🚀 Common Use Cases

1. **Preventing Out-of-Memory (OOM) Freezes:** If you regularly use memory-heavy applications (like Docker, virtual machines, or local LLMs) alongside web browsers, Watchdog Guard will close non-essential background memory hogs before your system completely freezes.
2. **Gaming Performance:** Ensures background updaters or heavy indexers don't steal CPU cycles while you are playing a foreground game.
3. **Laptop Battery Preservation:** Catches and kills runaway background scripts or frozen browser tabs that pin your CPU to 100% and drain your battery while you aren't looking.
4. **Development Environments:** Automatically cleans up stray, orphaned server processes (like runaway Node.js or Python scripts) that developers frequently leave running by accident.

---

## ⚙️ Commands & Controls

Watchdog Guard is managed entirely through its **System Tray Icon** (a shield icon). Right-clicking the icon provides the following commands:

| Command | Description |
| :--- | :--- |
| **Protection: ON / PAUSED** | Toggles the active state of the watchdog. When paused, it continues to monitor but will not close any applications. The tray icon changes from Green (Active) to Red (Paused). |
| **Set CPU/RAM Limits** | Opens a dialog to adjust the trigger thresholds. Default is `90% CPU` and `92% RAM`. You can also set the minimum process age (default `180 seconds`) before an app is considered for termination. |
| **Add App to Safe List** | Opens a prompt to add a process name (e.g., `obsidian` or `discord`) to the whitelist. Applications matching this string will *never* be closed. |
| **Show Status** | Displays a popup summarizing current limits, protection status, and the file paths for your configuration and logs. |
| **Exit** | Safely shuts down the Watchdog Guard daemon and removes the tray icon. |

---

## 📁 Configuration & Logs Under the Hood

The application relies on standard user directories to store its state, making it clean and portable.

* **Settings File:** `~/.config/WatchdogGuard/settings.json` (Linux) or `%LOCALAPPDATA%\WatchdogGuard\` (Windows). You can edit this JSON file manually if you wish to add multiple items to the `safe_list` at once.
* **Logs:** `~/.local/state/WatchdogGuard/watchdog.log`. Check this log file if you want an audit trail of which applications were closed and when.
* **Systemd Service:** On Linux, if installed via the script, the service can be managed using standard systemctl commands:
  * `systemctl --user status watchdog_guard`
  * `systemctl --user restart watchdog_guard`
  * `journalctl --user -xeu watchdog_guard`
