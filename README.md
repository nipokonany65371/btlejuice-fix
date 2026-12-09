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
- **Connect to the target spins forever, works only ~1% of the time —
  the actual root cause.** `noble`'s `NobleBindings.connect()` tracks one
  single in-flight connection attempt via `this._pendingConnectionUuid`,
  and `LE Create Connection` has **no built-in timeout**. If the
  controller never completes it (target out of range / not in its
  connectable window at that exact instant), nothing ever clears that
  flag, because `noble` never sends `LE Create Connection Cancel`. Every
  later connect attempt then just silently queues forever — zero HCI
  traffic, zero error, `proxy.js`'s own log trail stops dead right after
  `Acquiring target ...`. Confirmed live: a full fresh `btlejuice-proxy`
  session showed three separate "Acquiring target" attempts and a raw
  HCI capture (`btmon`) for that same session showing **zero**
  `LE Create Connection` commands ever sent. This is the real explanation
  for the earlier-observed "USB zombie state" symptom too — the installer
  patches `noble` to cancel a stuck attempt after a timeout (default 15s,
  override with `NOBLE_CONNECT_TIMEOUT=<ms>`) so the pending connection
  actually resolves and the queue drains.
- **Connect spins forever — the actual, confirmed root cause.** The
  connect-timeout patch above is a correct safety net, but across many fresh
  sessions it never even got a chance to run: `LE Create Connection` was
  never sent at the HCI level, not once — confirmed with a raw `btmon`
  capture showing the target's advertising packets arriving correctly and
  constantly the whole time. Found by reproducing `proxy.js`'s exact call
  sequence in isolation, outside the app: `proxy.js` calls
  `noble.startScanning()` **twice** while already scanning — once to
  populate the "select target device" list, again right after the target
  is picked. `noble`'s `Gap.startScanning()` has no guard for this: it
  unconditionally re-sends the raw `LE Set Scan Enable` (disable) /
  `LE Set Scan Parameters` / `LE Set Scan Enable` (enable) HCI commands
  every time it's called, with no per-call correlation for the resulting
  `Command Complete` events (opcode matching only). The disable command's
  own `Command Complete` gets misread as completing the *new* start, and on
  the CSR8510 dongle used here the controller then never emits another
  `LE Advertising Report` again for the rest of the process's life — zero
  discover events, zero `LE Create Connection`, exactly the observed
  symptom. The installer patches `noble`'s `startScanning()` to no-op
  (besides reconciling the duplicate-filter flag) when a scan is already
  starting/started, instead of blindly resending HCI commands.
- **Gap found in the connect-timeout patch itself.** The watchdog only got
  armed on the *first* `connect()` call; once it cancelled one stuck
  attempt and the next queued peripheral was dequeued, `LE Create
  Connection` was sent again with no timeout protection at all. The
  installer re-arms the same watchdog in the queue-drain branch too.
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
