#!/bin/bash
# installation.sh
#
# Installs input-toggle by symlinking the repo files to the locations expected
# by udev and systemd. Symlinking rather than copying means edits to the source files
# take effect immediately without needing to recopy the files.
#
# Usage:
#   sudo bash installation.sh

# ── Shell Safety Options ──────────────────────────────────────────────────────
#
#   -e             Exit immediately on any unexpected non-zero exit code.
#   -u             Treat unset variables as errors.
#   -o pipefail    Fail the pipeline if any command in it fails, not just the last.
#
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail

# ── Root Check ────────────────────────────────────────────────────────────────
#
#   Symlinking into /etc and /usr/local/bin requires root. Failing early here
#   produces a clear error rather than a cryptic permission denied error on subsequent
#   operations on files in this directory.
#
# ─────────────────────────────────────────────────────────────────────────────
if [ "$(id -u)" -ne 0 ]; then
    echo "ERROR: This script must be run as root. Use: sudo bash create-symlinks.sh" >&2
    exit 1
fi

# ── Resolve Repo Path ─────────────────────────────────────────────────────────
#
#   REPO_DIR is the absolute path to the directory containing this script,
#   resolved at runtime. This makes the script portable — it works regardless
#   of where the repo was cloned, with no hardcoded paths.
#
#   dirname "$0"          Extracts the directory portion of the script's path.
#
#   cd "$(dirname "$0")"  Changes to that directory. Quoting handles paths that contain spaces.
#
#   pwd                   Prints the resulting absolute path.
#
# ─────────────────────────────────────────────────────────────────────────────
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
echo "INFO: Repo directory resolved to: $REPO_DIR"

# ── File Paths ────────────────────────────────────────────────────────────────
#
#   Source paths point to files in the repo. Destination paths are the
#   locations that udev and systemd expect:
#
#   /usr/local/bin          Standard location for locally installed executables.
#
#   /etc/systemd/system     Location for system-wide systemd unit files.
#
#   /etc/udev/rules.d       Location for udev rules. Files are processed in
#                           lexical order — the 99- prefix ensures that this rule
#                           runs after all default system rules.
#
# ─────────────────────────────────────────────────────────────────────────────
SCRIPT_SRC="$REPO_DIR/toggle-input-devices.sh"
SERVICE_SRC="$REPO_DIR/toggle-input-devices.service"
RULES_SRC="$REPO_DIR/99-toggle-input-devices.rules"

SCRIPT_DEST="/usr/local/bin/toggle-input-devices.sh"
SERVICE_DEST="/etc/systemd/system/toggle-input-devices.service"
RULES_DEST="/etc/udev/rules.d/99-toggle-input-devices.rules"

# ── Verify Source Files Exist ─────────────────────────────────────────────────
#
#   Guards against running this script from the wrong directory or with missing
#   files, which would create broken symlinks pointing to nonexistent paths.
#
# ─────────────────────────────────────────────────────────────────────────────
for src in "$SCRIPT_SRC" "$SERVICE_SRC" "$RULES_SRC"; do
    if [ ! -f "$src" ]; then
        echo "ERROR: Source file not found: $src" >&2
        echo "       Ensure you are running this script from within the input-toggle repo." >&2
        exit 1
    fi
done

# ── Make Script Executable ────────────────────────────────────────────────────
#
#   udev's RUN+= directive executes files directly rather than via a shell,
#   so the script MUST have execute permission set on the file itself.
#   Without this, the remove rule silently fails to run the script.
#
# ─────────────────────────────────────────────────────────────────────────────
chmod +x "$SCRIPT_SRC"

# ── Create Log File ───────────────────────────────────────────────────────────
#
#   The log file must exist before the script runs — the log() function appends
#   to it on every call, and will fail silently if the file is missing.
#   Created once here at install time with read-only permissions for other users.
#
# ─────────────────────────────────────────────────────────────────────────────
if [ ! -f /var/log/toggle-input-devices.log ]; then
    touch /var/log/toggle-input-devices.log
    chmod 644 /var/log/toggle-input-devices.log
    echo "INFO: Created log file at /var/log/toggle-input-devices.log"
fi

# ── Remove Previously Installed Files ────────────────────────────────────────
#
#   ln -s fails if the destination already exists, whether it is a regular
#   file, a stale symlink, or a symlink pointing elsewhere. Removing first
#   ensures a clean install regardless of prior state. rm -f suppresses errors
#   if the files do not exist yet (i.e. on a first install).
#
# ─────────────────────────────────────────────────────────────────────────────
echo "INFO: Removing any previously installed files..."
rm -f "$SCRIPT_DEST" "$SERVICE_DEST" "$RULES_DEST"

# ── Create Symlinks ───────────────────────────────────────────────────────────
echo "INFO: Creating symlinks..."
ln -s "$SCRIPT_SRC"   "$SCRIPT_DEST"
ln -s "$SERVICE_SRC"  "$SERVICE_DEST"
ln -s "$RULES_SRC"    "$RULES_DEST"

# ── Reload systemd and udev ───────────────────────────────────────────────────
#
#   systemd caches unit files in memory — daemon-reload is required after
#   adding or changing a service file, otherwise systemd uses the stale cached
#   version and ignores the new symlink.
#
#   udevadm control --reload-rules reloads rule files from disk.
#
#   udevadm trigger re-evaluates all connected devices against the updated rules, 
#   so the script runs immediately for any already-connected USB devices
#   without requiring a replug.
#
# ─────────────────────────────────────────────────────────────────────────────
echo "INFO: Reloading systemd and udev..."
systemctl daemon-reload
systemctl enable toggle-input-devices.service
udevadm control --reload-rules && udevadm trigger

# ── Verify ────────────────────────────────────────────────────────────────────
#
#   Each line should show an arrow (→) from the destination path back to the
#   repo source file, confirming the symlink was created correctly.
#   Example: /usr/local/bin/toggle-input-devices.sh -> /path/to/repo/toggle-input-devices.sh
#
# ─────────────────────────────────────────────────────────────────────────────
echo ""
echo "INFO: Installed symlinks:"
ls -la "$SCRIPT_DEST"
ls -la "$SERVICE_DEST"
ls -la "$RULES_DEST"

echo ""
echo "INFO: Installation complete."
echo "      Plug in an external keyboard or mouse to test."
echo "      Check the log with: cat /var/log/toggle-input-devices.log"