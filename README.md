# btlejuice-fix

One-shot installer that gets **BtleJuice** (an archived BLE MITM proxy) working
again on a modern Kali / Debian system, where the old `noble` / `bleno` native
modules otherwise fail to scan for devices.

## What it fixes

- **No devices when scanning.** `noble`/`bleno` set a 14-byte HCI socket filter,
  but the kernel struct is 16 bytes; Linux ≥ ~6.9 rejects the short one, so no
  Bluetooth events ever reach `noble` and it hangs at state `unknown`. The
  installer pads the filter to 16 bytes.
- **Scan rejected on Bluetooth 5.x adapters.** On a 5.x controller the kernel
  uses the *extended* LE commands, so `noble`'s *legacy* scan commands get
  rejected (`0x0C` Command Disallowed). The `btlejuice` / `btlejuice-proxy`
  commands therefore run in `HCI_CHANNEL_USER` mode (exclusive adapter access)
  via the launcher `/opt/btlejuice-fix/btlejuice-run`. Set
  `BTLEJUICE_HCI_MODE=raw` to revert to the old shared behaviour.
- **Clone never advertises / phone sees nothing.** On a 5.x controller `bleno`'s
  *legacy* LE advertising commands (`0x2006`/`0x2008`/`0x200a`) are silently
  broken — they either emit zero packets or are rejected with `0x0C` — so the
  fake device never goes on air. The installer patches `bleno` to use *extended*
  advertising (`0x2036`/`0x2037`/`0x2039`, with the legacy-PDU bit, still
  compatible with legacy centrals) on BT 5.0+. Override with
  `BLENO_HCI_EXT_ADV=0` (force legacy) or `=1` (force extended).
- **Clone invisible / connect fails even with everything above fixed.** On
  real CSR8510 (`0a12:0001`, "Parani-UD100" rebrand) dongles, USB **runtime
  autosuspend** (on by default) suspends the adapter mid-session. Confirmed
  live on a two-dongle setup: the clone-side dongle spent almost the entire
  session suspended (advertising commands silently dropped, phone sees
  nothing), and the proxy-side dongle suspended and failed to wake cleanly
  — `dmesg` showed `hciN: command tx timeout`, after which the adapter
  stopped answering *any* HCI command (even a plain features read) until it
  was unbound/rebound at the USB level. The installer adds a udev rule
  (`/etc/udev/rules.d/99-btlejuice-no-autosuspend.rules`) forcing
  `power/control=on` for this chipset's USB ID — applied immediately to
  any dongle already plugged in, and it does reliably re-apply on a
  replug. On a **cold boot**, though, confirmed live that this udev rule
  does not win the race against the kernel's very early real hotplug
  events (it works fine if re-triggered manually after boot, just not
  during the boot sequence itself) — so the installer also enables a
  oneshot systemd service, `btlejuice-no-autosuspend.service`, that
  re-asserts `power/control=on` once the system is fully up on every
  boot, as a timing-independent guarantee.
- **Connect to the target spins forever / fails ~99% of the time.** On the
  same CSR8510 dongles, a failed or abandoned `LE Create Connection` attempt
  can leave the controller's firmware stuck in a "zombie" connection-attempt
  state — `noble`/`bleno` never send `LE Create Connection Cancel` on
  timeout or error. Confirmed live with a raw HCI capture (`btmon`): across
  a full session only one `LE Create Connection` command was ever sent, and
  the controller rejected it with `0x0C` Command Disallowed, while the web
  UI still reported "connected" from stale state. Plain `hciconfig down`/`up`
  does **not** clear this. `btlejuice-run` now does a full USB-level
  unbind/rebind of the underlying CSR8510 device every time it starts,
  before taking over the interface, so each run begins from a clean
  controller state.
- The two earlier `proxy.js` bugs (second-scan disconnect / unguarded
  `startScanning()` crash) are also patched.

## Requirements

- Kali / Debian-based Linux, **root**, and **internet access** on first run
  (the installer clones BtleJuice and downloads a private Node.js 8 runtime).
- A full BtleJuice **MITM needs two BLE adapters** — one for the proxy (connects
  to the real device) and one for the clone (`bleno`). A single-adapter setup
  can scan but cannot complete a connect/clone.

## Install

```sh
git clone https://github.com/cebulowyniedzwiedz-rgb/btlejuice-fix.git
cd btlejuice-fix
sudo bash fix-btlejuice.sh      # safe to re-run
```

## Run (two adapters)

```sh
sudo btlejuice-proxy -i hci0
sudo btlejuice -u 127.0.0.1 -w -i hci1
```

To restore normal OS Bluetooth later: `sudo systemctl unmask bluetooth`.

### If an adapter stops responding mid-session

Re-running the installer prevents this going forward (udev rule, applied
live too), but if a dongle got wedged by autosuspend *before* you updated,
`hciconfig hciN down`/`up` alone usually won't recover it — these chipsets
need a real USB-level reset:

```sh
echo '<busid>' | sudo tee /sys/bus/usb/drivers/usb/unbind
echo '<busid>' | sudo tee /sys/bus/usb/drivers/usb/bind
```

Find `<busid>` (e.g. `3-3.3`) with `readlink -f /sys/class/bluetooth/hciN/device`
(strip the trailing `:1.0`). Then restart the `btlejuice`/`btlejuice-proxy`
process that was using that interface.

Note: `btlejuice-run` now does this USB reset automatically every time it
starts (for CSR8510 dongles). So if a connect attempt gets stuck mid-session
(the "zombie connection" issue above), the fastest fix is simply to stop
(`Ctrl+C`) and restart `btlejuice-proxy`/`btlejuice` — no manual unbind/bind
needed anymore.

## Diagnostic script (`noble-diag.sh`)

`noble-diag.sh` is **not** part of setup — the installer already applies every
fix. It is a break-glass troubleshooting tool: run it only if, after installing,
scanning still shows no devices (e.g. with a different Bluetooth adapter). It
drives `noble` directly with `DEBUG=hci` tracing and tries raw vs.
`HCI_CHANNEL_USER` mode, writing a full HCI-level trace to `/tmp/noble-diag.log`
so the failure can be pinpointed.

```sh
sudo bash noble-diag.sh
```
