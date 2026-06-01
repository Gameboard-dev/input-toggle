# input-toggle

Automatically disables the built-in keyboard and touchpad on a Linux laptop
when external USB equivalents are connected, and re-enables them when unplugged.

- Works before login and on the lock screen
- Requires no configuration
- Portable across any Linux distribution and laptop hardware
- Supports both X11 and Wayland

---

## Why this exists

Most solutions to this problem use `xinput`, an X11 debugging utility, to
enable and disable input devices. This approach has several fundamental problems:

- Requires an active X11 display session — does not work at the login screen
- Requires resolving `$DISPLAY` and `$XAUTHORITY` environment variables
- Disabled devices can disappear from `xinput list`, making re-enabling unreliable
- `xinput` is a diagnostic tool, not designed for this use case

This project solves the problem at the **kernel level** instead, using the
Linux sysfs input inhibit interface. It works everywhere the kernel does —
before login, after login, on any desktop environment, on any display server.

---

## How it works

### The kernel inhibit interface

Every input device on Linux is exposed in the virtual filesystem at
`/sys/class/input/inputN/`. Each device has an `inhibited` file:

```
/sys/class/input/input3/inhibited
```

Writing `1` to this file tells the kernel to suppress all events from that
device. Writing `0` restores it. The device remains visible — it simply
produces no input. This requires no display server, no user session, and no
graphical environment.

```bash
echo 1 > /sys/class/input/input3/inhibited  # disable
echo 0 > /sys/class/input/input3/inhibited  # re-enable
```

### Dynamic device detection via bus type

The key challenge of any portable solution is distinguishing built-in devices
from external ones without hardcoding names or IDs. This project uses the
**bus type** of each device, exposed at:

```
/sys/class/input/inputN/id/bustype
```

Bus types are stable kernel constants defined in `linux/input.h`:

| Bus type     | Code   | Meaning                                                                 |
|--------------|--------|-------------------------------------------------------------------------|
| PS/2 (i8042) | `0011` | Always built-in. The internal keyboard and touchpad connect via the i8042 controller soldered to the motherboard. An external device cannot appear on this bus. |
| USB          | `0003` | Always external on laptops. Any keyboard or mouse plugged into a USB port will have this bus type. |
| I2C          | `0018` | Always built-in. Used for soldered peripherals on modern laptops such as touchscreens and precision touchpads. |

This distinction holds true across all laptop manufacturers, Linux
distributions, and kernel versions. No device names, vendor IDs, or
machine-specific configuration is required.

### Control flow

```
USB device plugged in or unplugged
            │
            ▼
    kernel emits input subsystem event
            │
            ▼
    udev matches 99-toggle-input-devices.rules
            │
            ├── add event    → systemd starts toggle-input-devices.service
            │                  (full environment, no udev restrictions)
            │
            └── remove event → udev runs toggle-input-devices.sh directly
                               (sysfs access only, no display needed)
            │
            ▼
    script scans /sys/class/input/ and reads bus types
            │
            ├── USB keyboard found  (bus 0003) → inhibit PS/2 keyboard (bus 0011)
            ├── No USB keyboard     (bus 0003) → uninhibit PS/2 keyboard (bus 0011)
            ├── USB mouse found     (bus 0003) → inhibit touchpad (bus 0011/0018)
            └── No USB mouse        (bus 0003) → uninhibit touchpad (bus 0011/0018)
```

### Why udev delegates to systemd for add events

udev runs scripts in a restricted environment with a short timeout. For add
events, the udev rule hands off to systemd via `TAG+="systemd"` and
`ENV{SYSTEMD_WANTS}+=`, which starts the service in a full unrestricted
environment. This is the recommended pattern for non-trivial udev actions on
modern Linux systems.

For remove events, `SYSTEMD_WANTS` is not supported, so the script is called
directly via `RUN+=`. This is safe because the script only reads and writes
sysfs — it requires no display server or user session.

---

## Requirements

- Linux kernel 5.10 or later (inhibit interface stable from this version)
- systemd
- bash

No other dependencies. No X11, no display server, no desktop environment.

---

## Installation

```bash
git clone https://github.com/Gameboard-dev/input-toggle.git
cd input-toggle
sudo bash add.sh
```

`add.sh` handles everything — symlinks, permissions, log file creation, and
reloading systemd and udev. Symlinking rather than copying means any edits to
the repo take effect immediately without reinstalling.

### Verify your devices are detected correctly

Before testing, confirm the script can see your devices:

```bash
for input in /sys/class/input/input*/; do
    name=$(cat "${input}name" 2>/dev/null)
    bus=$(cat "${input}id/bustype" 2>/dev/null)
    inhibited=$(cat "${input}inhibited" 2>/dev/null)
    echo "bus=$bus inhibited=$inhibited  $name"
done | sort
```

Your built-in keyboard and touchpad should appear on bus `0011` (PS/2) or
`0018` (I2C). Any connected USB devices should appear on bus `0003`.

### Test

Plug in an external keyboard or mouse, then check the log:

```bash
cat /var/log/toggle-input-devices.log
```

The built-in keyboard and touchpad should be unresponsive while external
devices are connected, and restored when they are unplugged.

---

## Uninstallation

```bash
cd input-toggle
sudo bash remove.sh
```

This stops and disables the service, removes all installed symlinks, and
immediately restores the built-in keyboard and touchpad if they were inhibited.

### Restore devices immediately without uninstalling

If your built-in devices are inhibited and you need to restore them without
running the uninstall script:

```bash
for input in /sys/class/input/input*/; do
    echo 0 > "${input}inhibited" 2>/dev/null || true
done
```

---

## Troubleshooting

**Check the script log first** — it records every action and error:

```bash
cat /var/log/toggle-input-devices.log
```

---

**Built-in devices not being disabled on plug-in:**

Check whether the service is being triggered:

```bash
sudo journalctl -u toggle-input-devices.service -f
```

Plug in your device and watch the output. If the service never starts, the
udev rule may not be loaded — verify with:

```bash
cat /etc/udev/rules.d/99-toggle-input-devices.rules
```

---

**Built-in devices not re-enabling on unplug:**

Check whether the remove rule is firing:

```bash
sudo udevadm monitor --subsystem-match=input
```

Unplug your device and confirm `remove` events appear. If they do but the log
shows no entry, the script may lack execute permission:

```bash
ls -la /usr/local/bin/toggle-input-devices.sh
```

The output should include `x` in the permissions and show an arrow pointing
back to the repo. If not, re-run `sudo bash add.sh`.

---

**Script runs but nothing happens:**

Verify the inhibit interface exists on your kernel:

```bash
ls /sys/class/input/input0/inhibited
```

If the file does not exist, your kernel is older than 5.10. Check with:

```bash
uname -r
```

---

**touchegg re-enables the touchpad after the script disables it:**

[touchegg](https://github.com/JoseExposito/touchegg) is a gesture daemon that
holds the touchpad open and can fight the kernel inhibit. The script handles
this automatically by stopping touchegg before inhibiting the touchpad and
restarting it on re-enable. If you have touchegg installed and the touchpad
is still not being disabled, check whether touchegg is running as a user
service rather than a system service:

```bash
systemctl --user status touchegg
```

If so, the `stop_touchegg` function in the script may need to be updated to
target the user service.

---

## Compatibility

Tested on:

- Linux Mint 21+ (Cinnamon, X11)

Should work on any systemd-based Linux distribution with kernel 5.10+,
including Ubuntu, Debian, Fedora, Arch, and their derivatives, on both
X11 and Wayland.

If you have tested on another distribution, contributions to this list are welcome.

---

## Licence

MIT