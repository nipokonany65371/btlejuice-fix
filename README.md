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
