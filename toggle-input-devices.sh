#!/bin/bash
# toggle-input-devices.sh
#
# Disables the built-in keyboard and touchpad when equivalent external USB
# devices are connected. Works at the kernel level via /sys/class/input —
# no X11, no display session, no login required.
#
# See README.md for background, installation, and usage instructions.

# ── Shell Safety Options ──────────────────────────────────────────────────────
#
#   -e          Exit immediately if any command returns a non-zero exit code.
#               Some commands intentionally return non-zero (e.g. grep returns
#               1 when it finds no matches), so || true is appended in those
#               places to prevent a premature exit.
#
#   -u          Treat undefined variables as errors. Prevents silent
#               empty-string substitution (e.g. a typo like $BUILIT_KB
#               expands to nothing without this).
#
#   -o pipefail Propagate failures through pipelines (|). A pipe connects one
#               process's stdout directly to another's stdin as a raw byte
#               stream. Without pipefail, bash only checks the last command's
#               exit code — a failure earlier in the pipeline is silently ignored.
#
# ─────────────────────────────────────────────────────────────────────────────

set -euo pipefail

# Allow sysfs to settle after a removal event BEFORE scanning devices
sleep 0.5

# ── Bus Type Constants ────────────────────────────────────────────────────────
#
#   Linux assigns every input device a bus type, exposed via sysfs at
#   /sys/class/input/inputN/id/bustype. These are stable kernel constants
#   defined in linux/input.h and do not change across distros or hardware.
#
#   BUS_PS2  (0011)  PS/2 devices — always built-in (keyboard, touchpad).
#                    Connected via the i8042 controller soldered to the
#                    motherboard; impossible to be external.
#                    https://en.wikipedia.org/wiki/PS/2_port
#
#   BUS_USB  (0003)  USB devices — always external on laptops. A USB keyboard
#                    or mouse plugged into any port will have this bus type.
#
#   BUS_I2C  (0018)  I2C devices — always built-in (touchscreens, stylus).
#                    Internal bus used for soldered peripherals on modern
#                    laptops.
#
#   This bus-type distinction is the foundation of the entire script — it
#   allows built-in and external devices to be identified dynamically without
#   any hardcoded device names, vendor IDs, or machine-specific configuration.
#
# ─────────────────────────────────────────────────────────────────────────────
readonly BUS_USB="0003"
readonly BUS_PS2="0011"
readonly BUS_I2C="0018"

# ── Logging ───────────────────────────────────────────────────────────────────
readonly LOGFILE="/var/log/toggle-input-devices.log"

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOGFILE"
}

# ── Concurrency Prevention ────────────────────────────────────────────────────
#
#   udev fires this script once per USB interface, not once per device. A
#   keyboard with 3 interfaces (keyboard, system control, consumer control)
#   triggers 3 simultaneous script runs. Without a lock, these could issue
#   conflicting inhibit/uninhibit writes to sysfs simultaneously.
#
#   exec 9>     Opens the lockfile on file descriptor 9. Using exec attaches
#               the file descriptor to the current shell process rather than
#               a subshell, so the lock persists for the script's lifetime
#               and is automatically released when the script exits.
#
#   flock -n 9  Attempts a non-blocking exclusive lock on file descriptor 9.
#               -n returns immediately with non-zero if the lock is already
#               held, rather than waiting. The script exits cleanly instead
#               of queuing up duplicate runs.
#
# ─────────────────────────────────────────────────────────────────────────────
readonly LOCKFILE="/tmp/toggle-input-devices.lock"

exec 9>"$LOCKFILE"

if ! flock -n 9; then
    log "INFO: Another instance is already running — exiting."
    exit 0
fi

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
stop_touchegg() {
    if pgrep -x touchegg > /dev/null 2>&1; then
        systemctl stop touchegg 2>/dev/null || pkill touchegg 2>/dev/null || true
        log "INFO: Stopped touchegg."
    fi
}

start_touchegg() {
    if ! pgrep -x touchegg > /dev/null 2>&1; then
        systemctl start touchegg 2>/dev/null || true
        log "INFO: Started touchegg."
    fi
}

# ── Root Check ────────────────────────────────────────────────────────────────
#
#   Writing to /sys/class/input/inputN/inhibited requires root. The script is
#   run by udev (which runs as root) and by the systemd service (also root).
#   If run manually without sudo, fail early with a clear message.
#
# ─────────────────────────────────────────────────────────────────────────────
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: This script must be run as root (use sudo)." >&2
    exit 1
fi

# ── Core: Inhibit/Uninhibit via sysfs ────────────────────────────────────────
#
#   The kernel exposes an 'inhibited' file for each input device at:
#   /sys/class/input/inputN/inhibited
#
#   Writing 1 tells the kernel to suppress all events from that device —
#   it still exists and is visible, but produces no input. 
#
#   Writing 0 restores it. 
#
#   This happens entirely within the kernel, requiring no
#   display server, no user session, and no graphical environment.
#
#   Arguments:
#     $1  sysfs_path   Full path to the input device dir (e.g. /sys/class/input/input3/)
#     $2  state        1 to inhibit (disable), 0 to uninhibit (enable)
#     $3  label        Human-readable device name for logging
#
#   sysfs: https://docs.kernel.org/filesystems/sysfs.html
#
# ─────────────────────────────────────────────────────────────────────────────
set_inhibited() {
    local sysfs_path="$1"
    local state="$2"
    local label="$3"
    local inhibited_file="${sysfs_path}inhibited"
    local action
    action=$([ "$state" = "1" ] && echo "disabled" || echo "enabled")

    if [ ! -f "$inhibited_file" ]; then
        log "WARN: No inhibited file at '$inhibited_file' — skipping '$label'."
        return
    fi

    if echo "$state" > "$inhibited_file" 2>/dev/null; then
        log "INFO: ${action} '$label' (${sysfs_path})"
    else
        log "ERROR: Failed to ${action} '$label' (${sysfs_path})"
    fi
}

# ── Device Discovery ──────────────────────────────────────────────────────────
#
#   Scans /sys/class/input/ to find devices matching a bus type and name
#   pattern. Returns a newline-separated list of sysfs paths.
#
#   The bustype file at /sys/class/input/inputN/id/bustype contains a 4-digit
#   hex code identifying the physical bus the device is connected to (see Bus
#   Type Constants above). 
#
#   bustype is the reliable portable signal used to distinguish built-in 
#   from external devices — more stable than device names, which vary between 
#   manufacturers, drivers, and kernel versions.
#
#   Arguments:
#     $1  bustype      4-digit hex bus type to match (e.g. "0003" for USB)
#     $2  name_pattern Case-insensitive grep pattern to filter by device name
#     $3  exclude_pattern (optional) Case-insensitive grep -v pattern to exclude
#
# ─────────────────────────────────────────────────────────────────────────────
find_devices() {
    local bustype="$1"
    local name_pattern="$2"
    local exclude_pattern="${3:-}"
    local results=""

    for input in /sys/class/input/input*/; do
        [ -d "$input" ] || continue

        local name bus
        name=$(cat "${input}name" 2>/dev/null) || continue
        bus=$(cat "${input}id/bustype" 2>/dev/null) || continue

        [ "$bus" = "$bustype" ] || continue
        echo "$name" | grep -qiE "$name_pattern" || continue  # -E added

        if [ -n "$exclude_pattern" ]; then
            echo "$name" | grep -qiE "$exclude_pattern" && continue  # -E added
        fi

        results="${results}${input}:${name}"$'\n'
    done

    echo "$results"
}

# ── Detect External USB Keyboards ─────────────────────────────────────────────
#
#   A USB keyboard is identified by:
#     - Bus type 0003 (USB)
#     - Name containing "keyboard"
#     - Name NOT containing terms that identify non-typing USB devices:
#         consumer control  — volume/media keys
#         system control    — power/sleep keys
#
#   Modern USB keyboards enumerate as multiple HID interfaces. Only the primary
#   keyboard interface (the one that sends keystrokes) is relevant — the others
#   are excluded by the pattern above.
#
# ─────────────────────────────────────────────────────────────────────────────
EXT_KEYBOARDS=$(find_devices "$BUS_USB" "keyboard" "consumer|system control" || true)

# ── Detect Built-in PS/2 Keyboard ────────────────────────────────────────────
#
#   The built-in keyboard is identified by bus type 0011 (PS/2). On all
#   laptops, the internal keyboard connects via the i8042 PS/2 controller.
#   There is always exactly one — no filtering by name is needed.
#
# ─────────────────────────────────────────────────────────────────────────────
BUILTIN_KEYBOARDS=$(find_devices "$BUS_PS2" "keyboard" || true)

# ── Toggle Built-in Keyboard ──────────────────────────────────────────────────
if [ -n "$EXT_KEYBOARDS" ]; then
    log "INFO: External keyboard(s) detected — disabling built-in keyboard(s)."
    while IFS=: read -r path name; do
        [ -n "$path" ] && set_inhibited "$path" "1" "$name"
    done <<< "$BUILTIN_KEYBOARDS"
else
    log "INFO: No external keyboard detected — enabling built-in keyboard(s)."
    while IFS=: read -r path name; do
        [ -n "$path" ] && set_inhibited "$path" "0" "$name"
    done <<< "$BUILTIN_KEYBOARDS"
fi

# MOUSE
# ── Detect External USB Mouse ─────────────────────────────────────────────────
#
#   A USB mouse is identified by:
#     - Bus type 0003 (USB)
#     - Name matching common pointer device terms
#     - Name NOT containing touchpad/trackpoint (which are internal pointers)
#
# ─────────────────────────────────────────────────────────────────────────────
EXT_MICE=$(find_devices "$BUS_USB" "mouse|trackball|optical|pointer" "touchpad|trackpoint" || true)

# KEYBOARD
# ── Detect Built-in Touchpad ──────────────────────────────────────────────────
#
#   Built-in touchpads are PS/2 (0011) or I2C (0018) depending on the laptop
#   generation. Both are internal buses — neither can be external.
#   We check both bus types and combine the results.
#
# ─────────────────────────────────────────────────────────────────────────────
BUILTIN_TOUCHPADS_PS2=$(find_devices "$BUS_PS2" "touchpad|trackpad|synaptics|elantech" || true)
BUILTIN_TOUCHPADS_I2C=$(find_devices "$BUS_I2C" "touchpad|trackpad|synaptics|elantech" || true)
BUILTIN_TOUCHPADS="${BUILTIN_TOUCHPADS_PS2}${BUILTIN_TOUCHPADS_I2C}"

#log "DEBUG: EXT_MICE='$EXT_MICE'"
#log "DEBUG: BUILTIN_TOUCHPADS='$BUILTIN_TOUCHPADS'"
#log "DEBUG: BUILTIN_TOUCHPADS_PS2='$BUILTIN_TOUCHPADS_PS2'"
#log "DEBUG: BUILTIN_TOUCHPADS_I2C='$BUILTIN_TOUCHPADS_I2C'"

# ── Toggle Built-in Touchpad ──────────────────────────────────────────────────
if [ -n "$EXT_MICE" ]; then
    log "INFO: External mouse detected — disabling built-in touchpad(s)."
    stop_touchegg
    while IFS=: read -r path name; do
        [ -n "$path" ] && set_inhibited "$path" "1" "$name"
    done <<< "$BUILTIN_TOUCHPADS"
else
    log "INFO: No external mouse detected — enabling built-in touchpad(s)."
    while IFS=: read -r path name; do
        [ -n "$path" ] && set_inhibited "$path" "0" "$name"
    done <<< "$BUILTIN_TOUCHPADS"
    start_touchegg
fi

log "INFO: Done."
