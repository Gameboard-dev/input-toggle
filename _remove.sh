#!/bin/bash
# uninstallation.sh
#
# Removes any symlink installed by installation.sh and restores any
# integrated input devices that the script may have left inhibited.
#
# Usage:
#   sudo bash uninstallation.sh

# ── Shell Safety Options ──────────────────────────────────────────────────────
#
#   -e             Exit immediately on any unexpected non-zero exit code.
#   -u             Treat unset variables as errors.
#   -o pipefail    Fail the pipeline if any command in it fails.
#
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

# ── Root Check ────────────────────────────────────────────────────────────────
#
#   Removing files from /etc and /usr/local/bin and writing to sysfs all
#   require root. Failing early here produces a clear error rather than a
#   cryptic permission denied on the first rm or systemctl call.
#
# ─────────────────────────────────────────────────────────────────────────────
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: This script must be run as root. Use: sudo bash uninstallation.sh" >&2
    exit 1
fi

# ── Stop and Disable the Service ─────────────────────────────────────────────
#
#   Stopping the service cancels any in-progress run. Disabling it removes the
#   symlink from the systemd wants directory, preventing it from starting again
#   on the next boot or udev event. || true prevents set -e from exiting if the
#   service is already stopped or was never enabled.
#
# ─────────────────────────────────────────────────────────────────────────────
echo "INFO: Stopping and disabling toggle-input-devices.service..."
systemctl stop toggle-input-devices.service 2>/dev/null || true
systemctl disable toggle-input-devices.service 2>/dev/null || true

# ── Remove Installed Symlinks ─────────────────────────────────────────────────
#
#   Removes only the symlinks created by create-symlinks.sh — the source files
#   in the repo directory are left untouched. rm -f (force) is used so that set -e does
#   not exit if a symlink was already removed or was never created.
#
# ─────────────────────────────────────────────────────────────────────────────
echo "INFO: Removing installed symlinks and logs..."
rm -f /usr/local/bin/toggle-input-devices.sh
rm -f /etc/systemd/system/toggle-input-devices.service
rm -f /etc/udev/rules.d/99-toggle-input-devices.rules
rm -f /var/log/toggle-input-devices.log
rm -f /tmp/toggle-input-devices.lock

# ── Restore Built-in Input Devices ────────────────────────────────────────────
#
#   If the toggle script last ran while external devices were connected, the
#   built-in keyboard and/or touchpad will still have inhibited=1 in sysfs.
#   Writing 0 to every inhibited file restores all input devices immediately,
#   without needing to know which specific devices were inhibited.
#
#   || true is necessary here because not all input devices have an inhibited
#   file (e.g. audio devices), and set -e would otherwise exit on those writes.
#
# ─────────────────────────────────────────────────────────────────────────────
echo "INFO: Restoring all built-in input devices..."
for input in /sys/class/input/input*/; do
    echo 0 > "${input}inhibited" 2>/dev/null || true
done

# ── Reload systemd and udev ───────────────────────────────────────────────────
#
#   daemon-reload discards systemd's cached copy of the now-removed service
#   unit. Without this, systemd may attempt to reference a unit file that no
#   longer exists.
#
#   udevadm control --reload-rules clears the removed udev rule from memory.
#   udevadm trigger re-evaluates connected devices so no stale rules remain
#   active for the current session.
#
# ─────────────────────────────────────────────────────────────────────────────
echo "INFO: Reloading systemd and udev..."
systemctl daemon-reload
udevadm control --reload-rules && udevadm trigger

# ── Touchegg Management ───────────────────────────────────────────────────────
#
#   touchegg is a gesture recognition daemon that holds an open file descriptor
#   on the touchpad's event node. When active, it fights the kernel inhibit —
#   overriding the state of the touchpad as per config options in 'Mouse And Touchpad'
#
#   The fix is to stop touchegg before inhibiting the touchpad, and restart it
#   when the touchpad is re-enabled. This means gesture support is unavailable
#   while an external mouse is connected, which is an acceptable tradeoff since
#   gestures are redundant when a mouse is present anyway.
#
#   systemctl stop is tried first (for systems where touchegg runs as a service).
#   pkill is used as a fallback for systems where it runs as a standalone process.
#   then || true prevents set -e from exiting if touchegg is not running.
#
# ─────────────────────────────────────────────────────────────────────────────
start_touchegg() {
    if ! pgrep -x touchegg > /dev/null 2>&1; then
        systemctl start touchegg 2>/dev/null || true
        log "INFO: Started touchegg."
    fi
}

start_touchegg

echo ""
echo "INFO: Uninstallation complete. Integrated keyboard and touchpad restored."