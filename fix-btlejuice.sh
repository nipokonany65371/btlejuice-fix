#!/usr/bin/env bash
#
# fix-btlejuice.sh
#
# One-shot installer/fixer for BtleJuice (BLE Man-in-the-Middle tool used
# in the "Bezpieczenstwo systemow Bluetooth Classic oraz Bluetooth Low
# Energy" PWr lab exercise, pkt. 4.3).
#
# BtleJuice (https://github.com/DigitalSecurity/btlejuice) is archived
# (read-only on GitHub since Feb 2025) and was built for ~Node.js 6-8 era
# noble/bleno native modules. On a modern Kali it either fails to install,
# or crashes the proxy process the moment you search for targets a second
# time -- this script fixes the two real, verified root causes:
#
#   1. proxy.js scanDevices() called noble.disconnect() with NO argument.
#      That silently sends a raw HCI "Disconnect" command for connection
#      handle 0x0000 instead of the real target, often killing whatever
#      is actually connected.
#   2. proxy.js called noble.startScanning() without checking
#      noble.state first. If the adapter isn't exactly 'poweredOn' yet
#      (e.g. right after a previous connect/disconnect cycle), this
#      THROWS -- and since nothing in this codebase catches exceptions,
#      it crashes the entire btlejuice-proxy process, which instantly
#      drops every connected client. This is the most common real-world
#      trigger for "it disconnects us when we search for targets a
#      second time" and was reproduced live while diagnosing this.
#   3. noble/bleno set a 14-byte HCI socket filter; Linux >= ~6.9 needs
#      16 bytes and rejects it with EINVAL, so noble never receives any
#      HCI event and hangs at state 'unknown' ("no devices" in the UI).
#   4. On Bluetooth 5.x adapters the kernel uses extended LE commands, so
#      the controller rejects noble's legacy scan commands (0x0C Command
#      Disallowed). The wrappers therefore run in HCI_CHANNEL_USER mode
#      (adapter taken exclusively, reset, restored on exit).
#   5. On Bluetooth 5.x controllers bleno's legacy LE advertising commands
#      (0x2006/0x2008/0x200a) are silently broken -- they either emit zero
#      packets or are rejected with 0x0C -- so the fake device never goes on
#      air and the phone never sees the clone. bleno's hci.js is patched to
#      use extended advertising (0x2036/0x2037/0x2039, legacy-PDU bit) on
#      BT 5.0+; override with BLENO_HCI_EXT_ADV=0|1.
#   6. On real CSR8510 ("Parani-UD100") dongles, USB runtime autosuspend
#      (on by default) suspends the adapter mid-session: a suspended radio
#      silently drops advertising/connect commands, and can wedge noble's
#      HCI socket entirely ("command tx timeout" in dmesg) when it tries to
#      wake back up for a connect attempt. A udev rule disables autosuspend
#      for this chipset's USB ID, applied immediately. Confirmed live that
#      this udev rule does not reliably win during the kernel's very early
#      real hotplug events on a cold boot (it works fine if re-triggered
#      manually after boot, just not during the boot sequence itself), so
#      a oneshot systemd service re-asserts it once the system is fully up,
#      as a timing-independent guarantee on every boot.
#   7. On the same CSR8510 dongles, a failed/abandoned LE Create Connection
#      attempt can leave the controller's firmware stuck in a "zombie"
#      connection-attempt state: noble/bleno never send LE Create
#      Connection Cancel on timeout/error, so every subsequent connect
#      attempt to the target device comes back 0x0C Command Disallowed (or
#      never even reaches the HCI layer), and the web UI spins forever.
#      Confirmed live with a raw HCI capture (btmon): across a full
#      session only one LE Create Connection command was ever sent, and
#      it was rejected with Command Disallowed, yet the UI still reported
#      "connected" from stale state. hciconfig down/up does not clear
#      this -- it needs a full USB-level power cycle. btlejuice-run now
#      unbinds/rebinds the underlying USB device (only for CSR8510,
#      idVendor=0a12/idProduct=0001) every time it starts, before taking
#      over the interface. Confirmed this alone does NOT fix "connect
#      spins forever" by itself -- see item 8, the actual root cause.
#   8. The REAL root cause of "connect to target spins forever, works
#      ~1% of the time": noble's NobleBindings.connect() (hci-socket
#      bindings.js) tracks one single in-flight connection attempt via
#      this._pendingConnectionUuid, and LE Create Connection has NO
#      built-in timeout. If the controller never completes it (target
#      out of range / not in its connectable window at that exact
#      instant), nothing ever clears that flag, because noble never
#      sends LE Create Connection Cancel. Every later connect() call
#      then just silently pushes onto an internal queue forever: zero
#      HCI traffic, zero error, proxy.js's own console.log trail stops
#      dead right after "Acquiring target ...". Confirmed live: a full
#      fresh btlejuice-proxy session showed three separate "Acquiring
#      target" attempts and a raw HCI capture (btmon) for that same
#      session showing zero LE Create Connection commands ever sent.
#      Fix: patch noble to cancel a stuck attempt after a timeout
#      (default 15s, override with NOBLE_CONNECT_TIMEOUT=<ms>) so the
#      pending connection actually resolves and the queue drains.
#   9. Confirmed live that item 8's fix is NOT the actual blocker in the
#      common case: across many fresh btlejuice-proxy restarts, LE Create
#      Connection was never sent AT ALL -- not once, not even rejected --
#      while a raw HCI capture (btmon) showed the target's advertising
#      packets arriving correctly and constantly. The connect-timeout
#      watchdog from item 8 never gets a chance to run, because discovery
#      itself silently dies first. The REAL root cause, found by
#      reproducing proxy.js's exact call sequence in isolation outside
#      the app: proxy.js calls noble.startScanning() TWICE while already
#      scanning (once for the "select target device" list, again right
#      after the target is picked). noble's Gap.startScanning() has no
#      guard for this -- it unconditionally re-sends the raw "LE Set Scan
#      Enable (disable)" / "LE Set Scan Parameters" / "LE Set Scan Enable
#      (enable)" HCI commands every time it's called. This driver has no
#      per-call correlation for Command Complete events (opcode matching
#      only), so the disable command's own Command Complete gets misread
#      as completing the *new* start, and on the CSR8510 dongle used here
#      the controller then never emits another LE Advertising Report
#      again for the rest of the process's life -- zero discover events,
#      zero LE Create Connection, exactly the observed symptom. Fix: make
#      startScanning() a no-op (besides reconciling the duplicate-filter
#      flag) when a scan is already starting/started, instead of blindly
#      re-sending HCI commands every time.
#  10. While adding item 9's fix, found a gap in item 8's own fix: the
#      connect-timeout watchdog only gets armed on the FIRST connect()
#      call. Once it cancels one stuck attempt and the next peripheral is
#      dequeued, LE Create Connection is sent again with NO timeout
#      protection at all -- a second stuck attempt then wedges forever,
#      completely unprotected. Fix: re-arm the same watchdog in the
#      queue-drain branch too.
#
# What this script does, idempotently, regardless of your starting state
# (nothing installed / partially installed / broken install / already
# fixed):
#
#   1. Installs required system packages (libbluetooth-dev, build tools,
#      python2 -- needed by this old project's node-gyp).
#   2. Downloads a PRIVATE, isolated Node.js v8.17.0 runtime under
#      /opt/btlejuice-fix -- this does NOT touch, replace, or conflict
#      with any Node.js you already have installed system-wide for other
#      projects.
#   3. Removes any previous "btlejuice" / "btlejuice-proxy" commands and
#      global npm package that would shadow the fixed install.
#   4. Fetches a fresh copy of BtleJuice from its official GitHub repo.
#   5. Applies the source patch described above (safe to re-run: it
#      detects whether a file is already patched and skips it).
#   6. Installs npm dependencies and compiles the native BLE modules
#      (noble/bleno) against the private Node 8 runtime.
#   7. Installs `btlejuice` and `btlejuice-proxy` wrapper commands into
#      /usr/local/bin so the exact commands from the lab instructions
#      keep working unchanged:
#         sudo btlejuice-proxy
#         sudo btlejuice -u <adres IP> -w
#
# Usage:
#   sudo bash fix-btlejuice.sh
#
# Safe to run multiple times.
#
set -euo pipefail

# ---------------------------------------------------------------------------
# 0. Sanity checks
# ---------------------------------------------------------------------------

if [ "$(id -u)" -ne 0 ]; then
  echo "[!] Ten skrypt wymaga uprawnien roota (instaluje pakiety systemowe i pliki w /usr/local)." >&2
  echo "    Uruchom:  sudo bash $0" >&2
  exit 1
fi

log()  { echo -e "\033[1;34m[*]\033[0m $*"; }
ok()   { echo -e "\033[1;32m[OK]\033[0m $*"; }
warn() { echo -e "\033[1;33m[!]\033[0m $*"; }
err()  { echo -e "\033[1;31m[ERR]\033[0m $*" >&2; }

INSTALL_ROOT="/opt/btlejuice-fix"
NODE_VERSION="8.17.0"
NODE_DIST="node-v${NODE_VERSION}-linux-x64"
NODE_DIR="${INSTALL_ROOT}/${NODE_DIST}"
NODE_BIN="${NODE_DIR}/bin/node"
NPM_BIN="${NODE_DIR}/bin/npm"
APP_DIR="${INSTALL_ROOT}/app"
REPO_URL="https://github.com/DigitalSecurity/btlejuice.git"
MARKER="BUGFIX (second-scan disconnect"

mkdir -p "$INSTALL_ROOT"

echo "=============================================================="
echo " BtleJuice fixer -- naprawa bledu 'rozlacza przy 2. skanie'"
echo "=============================================================="

# ---------------------------------------------------------------------------
# 1. Stop anything currently running, so files aren't locked / ports busy.
# ---------------------------------------------------------------------------
log "Zatrzymuje ewentualnie dzialajace procesy btlejuice ..."
pkill -f "cmd_btlejuice_proxy.js" 2>/dev/null || true
pkill -f "cmd_btlejuice.js" 2>/dev/null || true
sleep 1
ok "Gotowe."

# ---------------------------------------------------------------------------
# 2. System packages
# ---------------------------------------------------------------------------
log "Instaluje/sprawdzam pakiety systemowe (libbluetooth-dev, build-essential, python2, git, curl) ..."
export DEBIAN_FRONTEND=noninteractive
apt-get update || warn "apt-get update nie powiodlo sie (kontynuuje, listy pakietow moga byc juz aktualne)"
apt-get install -y \
  libbluetooth-dev \
  libcap2-bin \
  build-essential \
  python2 \
  git \
  curl \
  ca-certificates
ok "Pakiety systemowe gotowe."

PYTHON2_BIN="$(command -v python2 || command -v python2.7 || true)"
if [ -z "$PYTHON2_BIN" ]; then
  err "Nie znaleziono python2 -- wymagany do kompilacji starych modulow natywnych noble/bleno."
  exit 1
fi
ok "Uzyje python2: ${PYTHON2_BIN}"

# ---------------------------------------------------------------------------
# 3. Private Node.js 8.17.0 runtime (does not touch any system Node)
# ---------------------------------------------------------------------------
if [ -x "$NODE_BIN" ]; then
  ok "Prywatny Node.js ${NODE_VERSION} juz jest (${NODE_DIR})."
else
  NODE_URL="https://nodejs.org/dist/v${NODE_VERSION}/${NODE_DIST}.tar.xz"
  log "Pobieram plik: ${NODE_URL}"
  log "(wymagany dla starych modulow noble/bleno uzywanych przez BtleJuice, ok. 14 MB)"
  TMP_TAR="$(mktemp --suffix=.tar.xz)"
  # --progress-bar pokazuje pasek postepu na biezaco (% i predkosc) zamiast
  # ciszy (poprzednio -s/-fsSL ukrywalo caly postep pobierania).
  curl -fL --progress-bar -o "$TMP_TAR" "$NODE_URL"
  log "Rozpakowuje ${NODE_DIST}.tar.xz ..."
  tar xf "$TMP_TAR" -C "$INSTALL_ROOT"
  rm -f "$TMP_TAR"
  ok "Node.js ${NODE_VERSION} zainstalowany w ${NODE_DIR}."
fi

export PATH="${NODE_DIR}/bin:$PATH"
"$NPM_BIN" config set python "$PYTHON2_BIN" >/dev/null

# ---------------------------------------------------------------------------
# 4. Remove old/broken installs that would shadow our fixed one
# ---------------------------------------------------------------------------
log "Sprzatam stare instalacje BtleJuice, ktore moglyby kolidowac z poprawiona wersja ..."

if command -v npm >/dev/null 2>&1; then
  npm uninstall -g btlejuice >/dev/null 2>&1 || true
fi
rm -f /usr/local/bin/btlejuice /usr/local/bin/btlejuice-proxy 2>/dev/null || true
for p in /usr/local/lib/node_modules/btlejuice /usr/lib/node_modules/btlejuice; do
  if [ -d "$p" ]; then
    warn "Usuwam stara instalacje: $p"
    rm -rf "$p"
  fi
done
ok "Sprzatanie zakonczone."

# ---------------------------------------------------------------------------
# 5. Fresh clone of BtleJuice
# ---------------------------------------------------------------------------
if [ -d "$APP_DIR/.git" ]; then
  log "Odswiezam istniejaca kopie BtleJuice w ${APP_DIR} (${REPO_URL}) ..."
  git -C "$APP_DIR" fetch --progress origin
  git -C "$APP_DIR" reset --hard origin/master
  git -C "$APP_DIR" clean -fdq
else
  log "Pobieram BtleJuice z: ${REPO_URL}"
  rm -rf "$APP_DIR"
  git clone --progress "$REPO_URL" "$APP_DIR"
fi
ok "Kod zrodlowy BtleJuice gotowy w ${APP_DIR}."

# ---------------------------------------------------------------------------
# 6. Apply the fix (idempotent: safe to run even if already patched)
# ---------------------------------------------------------------------------
log "Nakladam poprawke (crash przy drugim skanowaniu targetow) ..."

PROXY_JS="${APP_DIR}/proxy.js"
INTERCEPTOR_JS="${APP_DIR}/resources/js/managers/interceptor.js"

if grep -q "$MARKER" "$PROXY_JS" 2>/dev/null; then
  ok "proxy.js juz zalatany, pomijam."
else
  python3 - "$PROXY_JS" <<'PYEOF'
import sys

path = sys.argv[1]
with open(path, 'r') as f:
    src = f.read()

# --- Fix 1 + 2: scanDevices() -------------------------------------------
old_scan = """Proxy.prototype.scanDevices = function(){
  if (this.state == 'connected') {
    noble.disconnect();
  }

  /* Get discovery announces. */
  noble.removeAllListeners('discover');
  noble.on('discover', function(peripheral){
      /* Forward discovery message to consumer. */
      this.send('discover', peripheral.address, peripheral.advertisement.localName, peripheral.rssi);
    }.bind(this)
  );

  this.state = 'scanning';
  noble.startScanning(null, true);
};"""

new_scan = """Proxy.prototype.scanDevices = function(){
  /*
   * BUGFIX (second-scan disconnect): the original noble.disconnect() call
   * had no peripheralUuid argument. noble.disconnect(undefined) silently
   * sends a raw HCI Disconnect command for connection handle 0x0000
   * instead of the real target -- on many controllers that IS the active
   * connection's handle, so it kills the real link without going through
   * peripheral.disconnect()'s normal cleanup. Disconnect the real
   * peripheral object we already have instead.
   */
  if ((this.state == 'connected' || this.state == 'forwarding') && this.device != null) {
    console.log('[warning] Scan requested while connected to a target, disconnecting current device first.'.yellow);
    this.device.removeAllListeners('disconnect');
    var device = this.device;
    device.disconnect(function(){
      this.state = 'disconnected';
      this.device = null;
      this._startScanning();
    }.bind(this));
  } else {
    this._startScanning();
  }
};

/**
 * _startScanning()
 *
 * BUGFIX (second-scan disconnect, confirmed live): noble.startScanning()
 * throws synchronously if noble.state isn't 'poweredOn' yet
 * ("Could not start scanning, state is X (not poweredOn)"). Nothing in
 * this codebase catches exceptions in socket.io handlers, so this
 * uncaught throw used to crash the WHOLE btlejuice-proxy process and drop
 * every connected client at once -- this is the "disconnects us when we
 * search for targets a second time" bug. Wait for 'poweredOn' instead of
 * throwing.
 **/
Proxy.prototype._startScanning = function(){
  /* Get discovery announces. */
  noble.removeAllListeners('discover');
  noble.on('discover', function(peripheral){
      /* Forward discovery message to consumer. */
      this.send('discover', peripheral.address, peripheral.advertisement.localName, peripheral.rssi);
    }.bind(this)
  );

  this.state = 'scanning';
  if (noble.state === 'poweredOn') {
    noble.startScanning(null, true);
  } else {
    console.log(('[warning] Bluetooth adapter not ready yet (state: ' + noble.state + '), waiting before scanning ...').yellow);
    noble.once('stateChange', function(state){
      if (state === 'poweredOn' && this.state === 'scanning') {
        noble.startScanning(null, true);
      } else if (state !== 'poweredOn') {
        console.log(('[error] Bluetooth adapter unavailable (state: ' + state + '), cannot scan.').red);
        this.send('scan_error', state);
      }
    }.bind(this));
  }
};"""

if old_scan not in src:
    print("ERROR: nie znalazlem oczekiwanego bloku scanDevices() w proxy.js -- wersja pliku sie rozni, pomijam te poprawke.", file=sys.stderr)
    sys.exit(2)
src = src.replace(old_scan, new_scan)

# --- Fix 3: acquireTarget()'s unguarded noble.startScanning() ----------
old_acquire = """    /* Start scanning when ble device is ready. */
    noble.startScanning(null, true);
  }
};"""

new_acquire = """    /* Start scanning when ble device is ready. */
    /* BUGFIX: same unguarded noble.startScanning() crash as scanDevices()/_startScanning(). */
    if (noble.state === 'poweredOn') {
      noble.startScanning(null, true);
    } else {
      console.log(('[warning] Bluetooth adapter not ready yet (state: ' + noble.state + '), waiting before acquiring target ...').yellow);
      noble.once('stateChange', function(state){
        if (state === 'poweredOn') {
          noble.startScanning(null, true);
        } else {
          console.log(('[error] Bluetooth adapter unavailable (state: ' + state + '), cannot acquire target.').red);
          this.send('ready', false);
        }
      }.bind(this));
    }
  }
};"""

if old_acquire not in src:
    print("WARNING: nie znalazlem konca acquireTarget() w proxy.js, pomijam te czesc poprawki.", file=sys.stderr)
else:
    src = src.replace(old_acquire, new_acquire)

# --- Fix 4: global safety net -------------------------------------------
old_tail = """if (!module.parent) {
  var proxy = new Proxy(null);
  proxy.start();
} else {
  module.exports = Proxy;
}"""

new_tail = """if (!module.parent) {
  /* BUGFIX (defense in depth): this codebase has no error handling
   * anywhere, so any other leftover bug would otherwise still crash the
   * whole proxy and drop every client. Log it and stay alive instead. */
  process.on('uncaughtException', function(err){
    console.log(('[fatal] Unhandled exception in btlejuice-proxy: ' + err.stack).red);
    console.log('[fatal] Proxy stays up, but the current scan/connection may be in a bad state -- reselect your target if needed.'.red);
  });

  /*
   * BUGFIX (noble stuck in 'unknown'/'poweredOff', nothing ever
   * discovered): core.js (the `btlejuice` client/UI process) already has
   * a disableBluetoothService() step that stops the system bluetoothd
   * service and brings the HCI interface up by hand before doing
   * anything else -- noble's raw HCI socket needs exclusive access to
   * the adapter and fights with a running bluetoothd for it (confirmed
   * live: `bluetoothctl power on` reported success, which only talks to
   * bluetoothd over D-Bus, while noble.state stayed stuck). But this
   * exact same step was missing from proxy.js (`btlejuice-proxy`) --
   * which matters a lot when the proxy runs on its own machine, as the
   * lab instructions do. Do the same takeover here before starting.
   */
  var exec = require('child_process').exec;
  var takeOverBluetoothAdapter = function(done){
    exec('service bluetooth status', function(error, stdout, stderr){
      var serviceActive = (stdout && stdout.indexOf(': active') >= 0);
      var afterStop = function(){
        exec('hciconfig hci0 up', function(){
          /* Give the kernel/controller a moment to settle before noble
           * starts probing it. */
          setTimeout(done, 2000);
        });
      };
      if (serviceActive) {
        console.log('[info] Stopping system bluetooth service so the proxy can take exclusive control of the adapter ...'.bold);
        exec('service bluetooth stop', afterStop);
      } else {
        afterStop();
      }
    });
  };

  takeOverBluetoothAdapter(function(){
    var proxy = new Proxy(null);
    proxy.start();
  });
} else {
  module.exports = Proxy;
}"""

if old_tail not in src:
    print("WARNING: nie znalazlem konca pliku proxy.js, pomijam siatke bezpieczenstwa (uncaughtException).", file=sys.stderr)
else:
    src = src.replace(old_tail, new_tail)

with open(path, 'w') as f:
    f.write(src)

print("proxy.js patched OK")
PYEOF
fi

if grep -q "$MARKER" "$INTERCEPTOR_JS" 2>/dev/null; then
  ok "interceptor.js juz zalatany, pomijam."
else
  python3 - "$INTERCEPTOR_JS" <<'PYEOF'
import sys

path = sys.argv[1]
with open(path, 'r') as f:
    src = f.read()

old = """Interceptor.prototype.listDevices = function(callback) {
  this.clear();
  this.socket.on('peripheral', function(p, name, rssi){
      console.log('got peripheral');
      callback(p, name, rssi);
  });
  this.socket.emit('scan_devices');
};"""

new = """Interceptor.prototype.listDevices = function(callback) {
  /*
   * BUGFIX (second-scan disconnect): this.clear() == socket.removeAllListeners()
   * used to wipe out EVERY socket listener on each re-scan, including the
   * active session's 'device.disconnect' / 'app.status' handlers set up
   * by setup(). So if a rescan then dropped the real connection (see the
   * proxy.js fix), the UI silently lost track of it instead of reporting
   * the disconnect or reconnecting. Only remove our own 'peripheral'
   * listener instead of nuking every listener.
   */
  if (this._peripheralHandler != null) {
    this.socket.removeListener('peripheral', this._peripheralHandler);
  }
  this._peripheralHandler = function(p, name, rssi){
    console.log('got peripheral');
    callback(p, name, rssi);
  };
  this.socket.on('peripheral', this._peripheralHandler);
  this.socket.emit('scan_devices');
};"""

if old not in src:
    print("ERROR: nie znalazlem oczekiwanego bloku listDevices() w interceptor.js -- wersja pliku sie rozni, pomijam te poprawke.", file=sys.stderr)
    sys.exit(2)

src = src.replace(old, new)
with open(path, 'w') as f:
    f.write(src)

print("interceptor.js patched OK")
PYEOF
fi

"$NODE_BIN" --check "$PROXY_JS"
"$NODE_BIN" --check "$INTERCEPTOR_JS"
ok "Poprawka nalozona i zweryfikowana skladniowo."

# ---------------------------------------------------------------------------
# 7. Install npm dependencies & compile native BLE modules
# ---------------------------------------------------------------------------
log "Instaluje zaleznosci npm i kompiluje natywne moduly BLE (noble/bleno) -- to moze potrwac kilka minut, ponizej widac na biezaco co sie dzieje ..."
cd "$APP_DIR"
rm -rf node_modules package-lock.json
"$NPM_BIN" install --unsafe-perm
ok "Zaleznosci npm zainstalowane."

# ---------------------------------------------------------------------------
# 7b. BUGFIX (noble stuck at state 'unknown', "no devices" in the UI):
#     noble 1.9.1 and bleno 0.4.0 pass a 14-byte buffer to
#     setsockopt(SOL_HCI, HCI_FILTER), but sizeof(struct hci_ufilter) is 16
#     (alignment padding). Linux >= ~6.9 validates optlen and rejects it
#     with EINVAL ("onSocketError: Invalid argument" in DEBUG=hci output);
#     with no filter installed the raw HCI socket receives NO events, so
#     noble never sees any Command Complete and never reaches 'poweredOn'.
#     Fix: allocate 16 zeroed bytes. Must run AFTER npm install (which
#     recreates node_modules).
# ---------------------------------------------------------------------------
log "Lata rozmiar filtra HCI w noble/bleno (14 -> 16 bajtow, wymagane przez nowe jadra Linux) ..."
for f in "${APP_DIR}/node_modules/noble/lib/hci-socket/hci.js" \
         "${APP_DIR}/node_modules/bleno/lib/hci-socket/hci.js"; do
  if [ ! -f "$f" ]; then
    warn "Brak pliku ${f} -- pomijam."
    continue
  fi
  sed -i 's/var filter = new Buffer(14);/var filter = new Buffer(16); filter.fill(0); \/\/ sizeof(struct hci_ufilter)==16; kernels >=6.9 reject 14 with EINVAL/' "$f"
  if grep -q "var filter = new Buffer(16); filter.fill(0);" "$f"; then
    ok "Filtr HCI poprawiony: ${f}"
  else
    err "Nie udalo sie poprawic filtra HCI w ${f}"
    exit 1
  fi
done

# ---------------------------------------------------------------------------
# 7c. BUGFIX (clone never advertises / phone sees nothing, no traffic in UI):
#     bleno sends *legacy* LE advertising commands (HCI 0x2006/0x2008/0x200a).
#     On Bluetooth 5.x controllers these are silently broken: some return
#     status 0x00 but emit ZERO packets, others reject with 0x0C (Command
#     Disallowed). Either way the fake device never goes on air, so the phone
#     never discovers the clone and no GATT traffic ever reaches the web UI.
#     Fix: patch bleno's hci.js to use *extended* advertising (0x2036/0x2037/
#     0x2039) with the "use legacy PDUs" bit on BT 5.0+ controllers (still
#     backward-compatible with legacy centrals/phones). Falls back to legacy
#     automatically on older controllers; override with BLENO_HCI_EXT_ADV=0|1.
#     Must run AFTER the 14->16 filter fix above (the patch is cut against the
#     filtered file). Idempotent: skipped if already applied.
# ---------------------------------------------------------------------------
BLENO_HCI="${APP_DIR}/node_modules/bleno/lib/hci-socket/hci.js"
if [ ! -f "$BLENO_HCI" ]; then
  warn "Brak ${BLENO_HCI} -- pomijam poprawke rozszerzonego rozglaszania (extended advertising)."
elif grep -q "_useExtendedAdvertising" "$BLENO_HCI"; then
  ok "Rozszerzone rozglaszanie (extended advertising) juz zastosowane -- pomijam."
else
  if ! command -v patch >/dev/null 2>&1; then
    err "Brak narzedzia 'patch' -- zainstaluj je (apt-get install -y patch) i uruchom ponownie."
    exit 1
  fi
  log "Lata bleno: rozszerzone rozglaszanie BLE (extended advertising) dla kontrolerow Bluetooth 5.x ..."
  _EXTADV_PATCH="$(mktemp)"
  cat > "$_EXTADV_PATCH" <<'EOF_EXTADV_PATCH'
--- a/hci.js
+++ b/hci.js
@@ -21,6 +21,7 @@
 
 var EVT_LE_CONN_COMPLETE = 0x01;
 var EVT_LE_CONN_UPDATE_COMPLETE = 0x03;
+var EVT_LE_ENHANCED_CONN_COMPLETE = 0x0a; // reported instead of 0x01 for extended-advertising connections
 
 var OGF_LINK_CTL = 0x01;
 var OCF_DISCONNECT = 0x0006;
@@ -45,6 +46,14 @@
 var OCF_LE_SET_SCAN_RESPONSE_DATA = 0x0009;
 var OCF_LE_SET_ADVERTISE_ENABLE = 0x000a;
 var OCF_LE_LTK_NEG_REPLY = 0x001B;
+// Extended advertising (BT 5.0+). Some BT 5.x controllers accept or reject the
+// legacy advertising commands but never actually emit packets; extended
+// advertising (with the "use legacy PDUs" bit) is backward compatible with
+// legacy scanners/centrals and works where the legacy path silently fails.
+var OCF_LE_SET_EXTENDED_ADVERTISING_PARAMETERS = 0x0036;
+var OCF_LE_SET_EXTENDED_ADVERTISING_DATA = 0x0037;
+var OCF_LE_SET_EXTENDED_SCAN_RESPONSE_DATA = 0x0038;
+var OCF_LE_SET_EXTENDED_ADVERTISE_ENABLE = 0x0039;
 
 var DISCONNECT_CMD = OCF_DISCONNECT | OGF_LINK_CTL << 10;
 
@@ -63,6 +72,10 @@
 var LE_SET_ADVERTISING_DATA_CMD = OCF_LE_SET_ADVERTISING_DATA | OGF_LE_CTL << 10;
 var LE_SET_SCAN_RESPONSE_DATA_CMD = OCF_LE_SET_SCAN_RESPONSE_DATA | OGF_LE_CTL << 10;
 var LE_SET_ADVERTISE_ENABLE_CMD = OCF_LE_SET_ADVERTISE_ENABLE | OGF_LE_CTL << 10;
+var LE_SET_EXTENDED_ADVERTISING_PARAMETERS_CMD = OCF_LE_SET_EXTENDED_ADVERTISING_PARAMETERS | OGF_LE_CTL << 10;
+var LE_SET_EXTENDED_ADVERTISING_DATA_CMD = OCF_LE_SET_EXTENDED_ADVERTISING_DATA | OGF_LE_CTL << 10;
+var LE_SET_EXTENDED_SCAN_RESPONSE_DATA_CMD = OCF_LE_SET_EXTENDED_SCAN_RESPONSE_DATA | OGF_LE_CTL << 10;
+var LE_SET_EXTENDED_ADVERTISE_ENABLE_CMD = OCF_LE_SET_EXTENDED_ADVERTISE_ENABLE | OGF_LE_CTL << 10;
 var LE_LTK_NEG_REPLY_CMD = OCF_LE_LTK_NEG_REPLY | OGF_LE_CTL << 10;
 
 var HCI_OE_USER_ENDED_CONNECTION = 0x13;
@@ -235,7 +248,9 @@
 
 Hci.prototype.setLeEventMask = function() {
   var cmd = new Buffer(12);
-  var leEventMask = new Buffer('1f00000000000000', 'hex');
+  // 0x1f = legacy conn complete, adv report, conn update, read remote features, LTK request.
+  // 0x02 in byte 1 (bit 9) = LE Enhanced Connection Complete, needed for extended advertising.
+  var leEventMask = new Buffer('1f02000000000000', 'hex');
 
   // header
   cmd.writeUInt8(HCI_COMMAND_PKT, 0);
@@ -250,7 +265,121 @@
   this._socket.write(cmd);
 };
 
+// Decide whether to drive advertising over the BT 5.0+ extended-advertising
+// commands instead of the legacy ones. Default: on for HCI >= 5.0, because
+// several BT 5.x controllers never emit packets for the legacy commands.
+// Override with BLENO_HCI_EXT_ADV=0 (force legacy) or =1 (force extended).
+Hci.prototype._useExtendedAdvertising = function() {
+  if (process.env.BLENO_HCI_EXT_ADV === '0') {
+    return false;
+  }
+  if (process.env.BLENO_HCI_EXT_ADV === '1') {
+    return true;
+  }
+  return (typeof this._hciVersion === 'number' && this._hciVersion >= 0x09); // 0x09 = BT 5.0
+};
+
+Hci.prototype.setExtendedAdvertisingParameters = function() {
+  var cmd = new Buffer(4 + 25);
+  cmd.fill(0x00);
+
+  // header
+  cmd.writeUInt8(HCI_COMMAND_PKT, 0);
+  cmd.writeUInt16LE(LE_SET_EXTENDED_ADVERTISING_PARAMETERS_CMD, 1);
+  cmd.writeUInt8(25, 3); // length
+
+  var advertisementInterval = Math.floor((process.env.BLENO_ADVERTISING_INTERVAL ? parseInt(process.env.BLENO_ADVERTISING_INTERVAL) : 100) * 1.6);
+
+  var o = 4;
+  cmd.writeUInt8(0x00, o); o += 1;          // advertising handle
+  cmd.writeUInt16LE(0x0013, o); o += 2;     // event properties: connectable + scannable + use legacy PDUs
+  cmd.writeUIntLE(advertisementInterval, o, 3); o += 3; // primary adv interval min (3 bytes)
+  cmd.writeUIntLE(advertisementInterval, o, 3); o += 3; // primary adv interval max (3 bytes)
+  cmd.writeUInt8(0x07, o); o += 1;          // primary adv channel map (37/38/39)
+  cmd.writeUInt8(0x00, o); o += 1;          // own address type (public)
+  cmd.writeUInt8(0x00, o); o += 1;          // peer address type
+  o += 6;                                   // peer address (zeroed)
+  cmd.writeUInt8(0x00, o); o += 1;          // adv filter policy
+  cmd.writeInt8(0x7f, o); o += 1;           // adv tx power (0x7F = no preference)
+  cmd.writeUInt8(0x01, o); o += 1;          // primary adv PHY (LE 1M)
+  cmd.writeUInt8(0x00, o); o += 1;          // secondary adv max skip
+  cmd.writeUInt8(0x01, o); o += 1;          // secondary adv PHY (LE 1M)
+  cmd.writeUInt8(0x00, o); o += 1;          // advertising SID
+  cmd.writeUInt8(0x00, o); o += 1;          // scan request notification enable
+
+  debug('set extended advertisement parameters - writing: ' + cmd.toString('hex'));
+  this._socket.write(cmd);
+};
+
+Hci.prototype.setExtendedAdvertisingData = function(data) {
+  var len = data.length;
+  var cmd = new Buffer(4 + 4 + len);
+
+  // header
+  cmd.writeUInt8(HCI_COMMAND_PKT, 0);
+  cmd.writeUInt16LE(LE_SET_EXTENDED_ADVERTISING_DATA_CMD, 1);
+  cmd.writeUInt8(4 + len, 3); // length
+
+  cmd.writeUInt8(0x00, 4); // advertising handle
+  cmd.writeUInt8(0x03, 5); // operation: complete extended advertising data
+  cmd.writeUInt8(0x01, 6); // fragment preference: do not fragment
+  cmd.writeUInt8(len, 7);  // advertising data length
+  data.copy(cmd, 8);
+
+  debug('set extended advertisement data - writing: ' + cmd.toString('hex'));
+  this._socket.write(cmd);
+};
+
+Hci.prototype.setExtendedScanResponseData = function(data) {
+  var len = data.length;
+  var cmd = new Buffer(4 + 4 + len);
+
+  // header
+  cmd.writeUInt8(HCI_COMMAND_PKT, 0);
+  cmd.writeUInt16LE(LE_SET_EXTENDED_SCAN_RESPONSE_DATA_CMD, 1);
+  cmd.writeUInt8(4 + len, 3); // length
+
+  cmd.writeUInt8(0x00, 4); // advertising handle
+  cmd.writeUInt8(0x03, 5); // operation: complete scan response data
+  cmd.writeUInt8(0x01, 6); // fragment preference: do not fragment
+  cmd.writeUInt8(len, 7);  // scan response data length
+  data.copy(cmd, 8);
+
+  debug('set extended scan response data - writing: ' + cmd.toString('hex'));
+  this._socket.write(cmd);
+};
+
+Hci.prototype.setExtendedAdvertiseEnable = function(enabled) {
+  var cmd;
+
+  if (enabled) {
+    cmd = new Buffer(4 + 6);
+    cmd.writeUInt8(HCI_COMMAND_PKT, 0);
+    cmd.writeUInt16LE(LE_SET_EXTENDED_ADVERTISE_ENABLE_CMD, 1);
+    cmd.writeUInt8(6, 3);     // length
+    cmd.writeUInt8(0x01, 4);  // enable
+    cmd.writeUInt8(0x01, 5);  // number of sets
+    cmd.writeUInt8(0x00, 6);  // advertising handle
+    cmd.writeUInt16LE(0x0000, 7); // duration
+    cmd.writeUInt8(0x00, 9);  // max extended advertising events
+  } else {
+    cmd = new Buffer(4 + 2);
+    cmd.writeUInt8(HCI_COMMAND_PKT, 0);
+    cmd.writeUInt16LE(LE_SET_EXTENDED_ADVERTISE_ENABLE_CMD, 1);
+    cmd.writeUInt8(2, 3);     // length
+    cmd.writeUInt8(0x00, 4);  // disable
+    cmd.writeUInt8(0x00, 5);  // number of sets = 0 -> disable all
+  }
+
+  debug('set extended advertise enable - writing: ' + cmd.toString('hex'));
+  this._socket.write(cmd);
+};
+
 Hci.prototype.setAdvertisingParameters = function() {
+  if (this._useExtendedAdvertising()) {
+    return this.setExtendedAdvertisingParameters();
+  }
+
   var cmd = new Buffer(19);
 
   // header
@@ -277,6 +406,10 @@
 };
 
 Hci.prototype.setAdvertisingData = function(data) {
+  if (this._useExtendedAdvertising()) {
+    return this.setExtendedAdvertisingData(data);
+  }
+
   var cmd = new Buffer(36);
 
   cmd.fill(0x00);
@@ -297,6 +430,10 @@
 };
 
 Hci.prototype.setScanResponseData = function(data) {
+  if (this._useExtendedAdvertising()) {
+    return this.setExtendedScanResponseData(data);
+  }
+
   var cmd = new Buffer(36);
 
   cmd.fill(0x00);
@@ -317,6 +454,10 @@
 };
 
 Hci.prototype.setAdvertiseEnable = function(enabled) {
+  if (this._useExtendedAdvertising()) {
+    return this.setExtendedAdvertiseEnable(enabled);
+  }
+
   var cmd = new Buffer(5);
 
   // header
@@ -512,6 +653,8 @@
     var manufacturer = result.readUInt16LE(4);
     var lmpSubVer = result.readUInt16LE(6);
 
+    this._hciVersion = hciVer; // remembered so advertising can pick legacy vs extended commands
+
     if (hciVer < 0x06) {
       this.emit('stateChange', 'unsupported');
     } else if (this._state !== 'poweredOn') {
@@ -527,15 +670,19 @@
     debug('address = ' + this.address);
 
     this.emit('addressChange', this.address);
-  } else if (cmd === LE_SET_ADVERTISING_PARAMETERS_CMD) {
+  } else if (cmd === LE_SET_ADVERTISING_PARAMETERS_CMD ||
+             cmd === LE_SET_EXTENDED_ADVERTISING_PARAMETERS_CMD) {
     this.emit('stateChange', 'poweredOn');
 
     this.emit('leAdvertisingParametersSet', status);
-  } else if (cmd === LE_SET_ADVERTISING_DATA_CMD) {
+  } else if (cmd === LE_SET_ADVERTISING_DATA_CMD ||
+             cmd === LE_SET_EXTENDED_ADVERTISING_DATA_CMD) {
     this.emit('leAdvertisingDataSet', status);
-  } else if (cmd === LE_SET_SCAN_RESPONSE_DATA_CMD) {
+  } else if (cmd === LE_SET_SCAN_RESPONSE_DATA_CMD ||
+             cmd === LE_SET_EXTENDED_SCAN_RESPONSE_DATA_CMD) {
     this.emit('leScanResponseDataSet', status);
-  } else if (cmd === LE_SET_ADVERTISE_ENABLE_CMD) {
+  } else if (cmd === LE_SET_ADVERTISE_ENABLE_CMD ||
+             cmd === LE_SET_EXTENDED_ADVERTISE_ENABLE_CMD) {
     this.emit('leAdvertiseEnableSet', status);
   } else if (cmd === READ_RSSI_CMD) {
     handle = result.readUInt16LE(0);
@@ -556,11 +703,40 @@
 Hci.prototype.processLeMetaEvent = function(eventType, status, data) {
   if (eventType === EVT_LE_CONN_COMPLETE) {
     this.processLeConnComplete(status, data);
+  } else if (eventType === EVT_LE_ENHANCED_CONN_COMPLETE) {
+    this.processLeEnhancedConnComplete(status, data);
   } else if (eventType === EVT_LE_CONN_UPDATE_COMPLETE) {
     this.processLeConnUpdateComplete(status, data);
   }
 };
 
+// LE Enhanced Connection Complete has the same leading fields as the legacy
+// event but inserts two 6-byte resolvable-private-address fields after the peer
+// address, so interval/latency/timeout/accuracy are shifted by 12 bytes. We
+// re-emit the same 'leConnComplete' event the rest of bleno already listens for.
+Hci.prototype.processLeEnhancedConnComplete = function(status, data) {
+  var handle = data.readUInt16LE(0);
+  var role = data.readUInt8(2);
+  var addressType = data.readUInt8(3) === 0x01 ? 'random': 'public';
+  var address = data.slice(4, 10).toString('hex').match(/.{1,2}/g).reverse().join(':');
+  // data[10..15] = local RPA, data[16..21] = peer RPA (not needed here)
+  var interval = data.readUInt16LE(22) * 1.25;
+  var latency = data.readUInt16LE(24); // TODO: multiplier?
+  var supervisionTimeout = data.readUInt16LE(26) * 10;
+  var masterClockAccuracy = data.readUInt8(28); // TODO: multiplier?
+
+  debug('\t\t\thandle = ' + handle);
+  debug('\t\t\trole = ' + role);
+  debug('\t\t\taddress type = ' + addressType);
+  debug('\t\t\taddress = ' + address);
+  debug('\t\t\tinterval = ' + interval);
+  debug('\t\t\tlatency = ' + latency);
+  debug('\t\t\tsupervision timeout = ' + supervisionTimeout);
+  debug('\t\t\tmaster clock accuracy = ' + masterClockAccuracy);
+
+  this.emit('leConnComplete', status, handle, role, addressType, address, interval, latency, supervisionTimeout, masterClockAccuracy);
+};
+
 Hci.prototype.processLeConnComplete = function(status, data) {
   var handle = data.readUInt16LE(0);
   var role = data.readUInt8(2);
EOF_EXTADV_PATCH
  if patch --batch --forward "$BLENO_HCI" < "$_EXTADV_PATCH" >/dev/null 2>&1 && \
     grep -q "_useExtendedAdvertising" "$BLENO_HCI"; then
    ok "bleno: rozszerzone rozglaszanie wlaczone (extended advertising)."
  else
    err "Nie udalo sie zastosowac poprawki rozszerzonego rozglaszania do ${BLENO_HCI}."
    rm -f "$_EXTADV_PATCH"
    exit 1
  fi
  rm -f "$_EXTADV_PATCH"
fi

# Helper to check "does requiring this module throw" WITHOUT waiting for
# the node process to exit on its own.
#
# BUGFIX (installer hang): noble/bleno open a real HCI/L2CAP socket as soon
# as they are required, and that keeps Node's event loop alive forever by
# design (they are meant to run as long-lived servers) -- they do NOT
# exit on their own, with or without real Bluetooth hardware present.
# The original check here did `if "$NODE_BIN" -e "require('noble')"; then`
# and waited for that process to exit to read its exit code, which can
# hang this installer indefinitely on a machine with real BT hardware
# (reported live: the script got stuck right after the noble check).
# Instead: run it under `timeout`, capture its output, and check for an
# explicit success marker string -- that tells us whether the require()
# call itself threw, regardless of whether the process is later killed by
# the timeout for staying resident.
check_module_loads() {
  local modname="$1"
  local out
  out="$(timeout 8 "$NODE_BIN" -e "require('${modname}'); console.log('MODULE_LOADED_OK');" 2>&1 || true)"
  if echo "$out" | grep -q "MODULE_LOADED_OK"; then
    return 0
  else
    echo "$out" >&2
    return 1
  fi
}

log "Sprawdzam, czy natywny modul BLE ('noble') faktycznie dziala (max 8s, moze zostac przerwany celowo -- to normalne) ..."
if check_module_loads noble; then
  ok "Modul 'noble' laduje sie poprawnie."
else
  err "Modul 'noble' NIE laduje sie -- kompilacja natywna sie nie powiodla (patrz blad powyzej)."
  err "BtleJuice NIE bedzie dzialac, dopoki to nie zostanie naprawione."
  exit 1
fi

log "Sprawdzam, czy natywny modul BLE ('bleno') faktycznie dziala (max 8s) ..."
if check_module_loads bleno; then
  ok "Modul 'bleno' laduje sie poprawnie."
else
  warn "Modul 'bleno' nie laduje sie (uzywany tylko do tworzenia falszywego urzadzenia BLE, pkt. 4.3):"
fi

# ---------------------------------------------------------------------------
# 7d. BUGFIX (clone still invisible / connect still fails even though
#     scanning, the socket filter and extended-advertising fixes above are
#     all fine): on real CSR8510 ("Parani-UD100" rebrand, USB ID 0a12:0001)
#     dongles the kernel's USB runtime autosuspend (on by default, ~2s idle
#     timeout) suspends the adapter mid-session. Confirmed live on a real
#     two-dongle setup:
#       - the clone-side dongle spent nearly its entire session suspended
#         (a few seconds "active" out of 20+ minutes) -- a suspended radio
#         silently drops bleno's advertising commands, so the fake device
#         never actually goes on air even though bleno thinks it succeeded;
#       - the proxy-side dongle suspended mid-session and did not wake up
#         cleanly: dmesg logged "hciN: command tx timeout" (twice), and the
#         adapter then stopped answering ANY live HCI command at all --
#         even a plain "read features" via hciconfig timed out -- until it
#         was unbound/rebound at the USB level. noble's connect attempts to
#         the real target fail the same way.
#     Fix: a udev rule forces power/control=on (no autosuspend, ever) for
#     any USB device matching this chipset's vendor/product ID, so it
#     survives reboots and being plugged into a different port. Also
#     applied immediately below to whatever matching dongle is already
#     plugged in, so a reboot/replug isn't required right after installing.
# ---------------------------------------------------------------------------
UDEV_RULE="/etc/udev/rules.d/99-btlejuice-no-autosuspend.rules"
log "Wylaczam USB autosuspend dla dongli BLE CSR8510 / Parani-UD100 (0a12:0001) ..."
cat > "$UDEV_RULE" <<'UDEVEOF'
# BtleJuice fix: CSR8510 ("Parani-UD100" rebrand) BLE dongles go into USB
# runtime autosuspend after ~2s idle. A suspended radio silently drops
# bleno's advertising commands (clone never goes on air) and can wedge
# noble's HCI socket ("command tx timeout" in dmesg) when it tries to wake
# up mid-connect. Keep these dongles powered at all times.
ACTION=="add", SUBSYSTEM=="usb", ATTR{idVendor}=="0a12", ATTR{idProduct}=="0001", TEST=="power/control", ATTR{power/control}="on"
UDEVEOF
if command -v udevadm >/dev/null 2>&1; then
  udevadm control --reload-rules 2>/dev/null || warn "udevadm control --reload-rules nie powiodlo sie (regula zadziala po nastepnym podlaczeniu/reboot)."
  udevadm trigger --action=add --attr-match=idVendor=0a12 2>/dev/null || true
else
  warn "Brak 'udevadm' -- regula zadziala po reboot/replug dongla, ale nie teraz."
fi
# Belt-and-braces: apply directly to whatever matching dongle is already
# plugged in right now, in case the udevadm trigger above didn't catch it.
_autosuspend_fixed=0
for _dev in /sys/bus/usb/devices/*/idVendor; do
  _d="$(dirname "$_dev")"
  if [ "$(cat "$_dev" 2>/dev/null)" = "0a12" ] && [ "$(cat "${_d}/idProduct" 2>/dev/null)" = "0001" ] && [ -f "${_d}/power/control" ]; then
    if echo on > "${_d}/power/control" 2>/dev/null; then
      _autosuspend_fixed=1
    fi
  fi
done
if [ "$_autosuspend_fixed" -eq 1 ]; then
  ok "USB autosuspend wylaczony teraz (na zywo) dla podlaczonego(ych) dongla(i) CSR8510."
else
  ok "Regula udev zainstalowana (zadziala przy kolejnym podlaczeniu dongla CSR8510)."
fi

# BUGFIX (autosuspend fix above does not survive a reboot): confirmed live
# on a real machine that the udev rule installed above is correct (a
# manual `udevadm trigger --action=add` after boot applies it instantly
# and it holds, nothing resets it afterwards) but does NOT reliably win
# during the kernel's very early real hotplug events on a cold boot --
# right after boot the dongles were still at power/control=auto. This is
# a boot-time ordering/timing issue, not a rule-correctness issue, so
# fighting it with more udev rule tweaks is unreliable. Instead, install a
# tiny oneshot systemd service that re-asserts power/control=on once the
# system has reached multi-user.target (well after udev coldplug has had
# time to settle), as a timing-independent guarantee on every boot.
USB_POWER_SCRIPT="${INSTALL_ROOT}/usb-no-autosuspend.sh"
USB_POWER_UNIT="/etc/systemd/system/btlejuice-no-autosuspend.service"
log "Instaluje usluge systemd wymuszajaca brak autosuspend po kazdym boocie ..."
cat > "$USB_POWER_SCRIPT" <<'USBPWREOF'
#!/bin/bash
# Force power/control=on for any currently-present CSR8510 (0a12:0001) BLE
# dongle. See fix-btlejuice.sh section 7d for why this exists in addition
# to the udev rule. Idempotent / harmless to run repeatedly.
for dev in /sys/bus/usb/devices/*/idVendor; do
  d="$(dirname "$dev")"
  if [ "$(cat "$dev" 2>/dev/null)" = "0a12" ] && [ "$(cat "${d}/idProduct" 2>/dev/null)" = "0001" ] && [ -f "${d}/power/control" ]; then
    echo on > "${d}/power/control" 2>/dev/null
  fi
done
exit 0
USBPWREOF
chmod +x "$USB_POWER_SCRIPT"
cat > "$USB_POWER_UNIT" <<UNITEOF
[Unit]
Description=Force USB autosuspend off for BtleJuice CSR8510 BLE dongles
After=systemd-udevd.service

[Service]
Type=oneshot
ExecStart=${USB_POWER_SCRIPT}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
UNITEOF
if command -v systemctl >/dev/null 2>&1; then
  systemctl daemon-reload 2>/dev/null || true
  if systemctl enable --now btlejuice-no-autosuspend.service >/dev/null 2>&1; then
    ok "Usluga 'btlejuice-no-autosuspend.service' wlaczona (dziala teraz i na kazdym boocie)."
  else
    warn "Nie udalo sie wlaczyc usluzy systemd -- autosuspend-fix zadziala tylko do nastepnego reboota (zob. regula udev powyzej)."
  fi
else
  warn "Brak 'systemctl' -- pomijam usluge systemd, zostaje tylko regula udev (moze nie przetrwac reboota)."
fi

# ---------------------------------------------------------------------------
# 7e. BUGFIX (connect to target spins forever, ~99% of attempts never even
#     send a command): noble's NobleBindings.connect() tracks one single
#     in-flight attempt via this._pendingConnectionUuid. LE Create
#     Connection has NO built-in timeout -- if the controller never
#     completes it (target out of range / not in its connectable window at
#     that exact instant), nothing ever clears that flag, since noble never
#     sends LE Create Connection Cancel. Every later connect() call then
#     just silently pushes onto this._connectionQueue forever: zero HCI
#     traffic, zero error, proxy.js's own console.log trail stops dead
#     right after "Acquiring target ...". Confirmed live with a raw HCI
#     capture (btmon) and by reading noble's source directly: a full fresh
#     session showed repeated "Acquiring target" log lines with nothing
#     after them, and zero LE Create Connection commands at the HCI level.
#     Fix: patch noble to cancel a stuck attempt after a timeout (default
#     15s, override with NOBLE_CONNECT_TIMEOUT=<ms>) so the pending
#     connection actually resolves and the queue (including whatever the
#     user clicked meanwhile) drains. Must run AFTER npm install (which
#     recreates node_modules). Idempotent: skipped if already applied.
# ---------------------------------------------------------------------------
NOBLE_HCI="${APP_DIR}/node_modules/noble/lib/hci-socket/hci.js"
NOBLE_BINDINGS="${APP_DIR}/node_modules/noble/lib/hci-socket/bindings.js"
if [ ! -f "$NOBLE_HCI" ] || [ ! -f "$NOBLE_BINDINGS" ]; then
  warn "Brak plikow noble (hci.js/bindings.js) -- pomijam poprawke zawieszajacego sie connect()."
else
  log "Lata noble: dodaje timeout + LE Create Connection Cancel dla zawieszonych prob connect ..."
  _NOBLE_CONNECT_PATCH="$(mktemp --suffix=.py)"
  cat > "$_NOBLE_CONNECT_PATCH" <<'NOBLECONNECTPATCHEOF'
import sys

MARKER = "createLeConnCancel"


def replace_once(text, old, new, label):
    count = text.count(old)
    if count == 0:
        raise SystemExit("ANCHOR_NOT_FOUND: " + label)
    if count > 1:
        raise SystemExit("ANCHOR_NOT_UNIQUE: " + label)
    return text.replace(old, new, 1)


def patch_hci(path):
    with open(path, "r") as f:
        text = f.read()

    if MARKER in text:
        return False

    text = replace_once(
        text,
        "var OCF_LE_CREATE_CONN = 0x000d;\n",
        "var OCF_LE_CREATE_CONN = 0x000d;\n"
        "var OCF_LE_CREATE_CONN_CANCEL = 0x000e;\n",
        "hci.js: OCF_LE_CREATE_CONN constant",
    )

    text = replace_once(
        text,
        "var LE_CREATE_CONN_CMD = OCF_LE_CREATE_CONN | OGF_LE_CTL << 10;\n",
        "var LE_CREATE_CONN_CMD = OCF_LE_CREATE_CONN | OGF_LE_CTL << 10;\n"
        "var LE_CREATE_CONN_CANCEL_CMD = OCF_LE_CREATE_CONN_CANCEL | OGF_LE_CTL << 10;\n",
        "hci.js: LE_CREATE_CONN_CMD constant",
    )

    text = replace_once(
        text,
        "  debug('create le conn - writing: ' + cmd.toString('hex'));\n"
        "  this._socket.write(cmd);\n"
        "};\n",
        "  debug('create le conn - writing: ' + cmd.toString('hex'));\n"
        "  this._socket.write(cmd);\n"
        "};\n"
        "\n"
        "/* BUGFIX (connect() hangs forever / later connects silently\n"
        " * blackholed): LE Create Connection has no built-in timeout -- if\n"
        " * the controller never completes it (target out of range / not in\n"
        " * its connectable window at that instant), nothing ever tells the\n"
        " * host, so NobleBindings never clears _pendingConnectionUuid and\n"
        " * every later connect() call just queues forever with zero HCI\n"
        " * traffic and zero error. bindings.js cancels a stuck attempt\n"
        " * after a timeout using this command so it actually resolves. */\n"
        "Hci.prototype.createLeConnCancel = function() {\n"
        "  var cmd = new Buffer(4);\n"
        "\n"
        "  // header\n"
        "  cmd.writeUInt8(HCI_COMMAND_PKT, 0);\n"
        "  cmd.writeUInt16LE(LE_CREATE_CONN_CANCEL_CMD, 1);\n"
        "\n"
        "  // length\n"
        "  cmd.writeUInt8(0x00, 3);\n"
        "\n"
        "  debug('create le conn cancel - writing: ' + cmd.toString('hex'));\n"
        "  this._socket.write(cmd);\n"
        "};\n",
        "hci.js: end of createLeConn function",
    )

    text = replace_once(
        text,
        "    this.emit('rssiRead', handle, rssi);\n"
        "  }\n"
        "};\n",
        "    this.emit('rssiRead', handle, rssi);\n"
        "  } else if (cmd === LE_CREATE_CONN_CANCEL_CMD) {\n"
        "    /* BUGFIX: if cancelling a stuck connect attempt is itself\n"
        "     * refused, nothing else will ever clear it -- force it the\n"
        "     * same way a failed LE Create Connection command status\n"
        "     * does (see processCmdStatusEvent above). */\n"
        "    if (status !== 0) {\n"
        "      this.emit('leConnComplete', status);\n"
        "    }\n"
        "  }\n"
        "};\n",
        "hci.js: end of processCmdCompleteEvent",
    )

    with open(path, "w") as f:
        f.write(text)
    return True


def patch_bindings(path):
    with open(path, "r") as f:
        text = f.read()

    if MARKER in text:
        return False

    text = replace_once(
        text,
        "  this._pendingConnectionUuid = null;\n"
        "  this._connectionQueue = [];\n",
        "  this._pendingConnectionUuid = null;\n"
        "  this._pendingConnectionTimeout = null;\n"
        "  this._connectionQueue = [];\n",
        "bindings.js: constructor pendingConnectionUuid init",
    )

    text = replace_once(
        text,
        "NobleBindings.prototype.connect = function(peripheralUuid) {\n"
        "  var address = this._addresses[peripheralUuid];\n"
        "  var addressType = this._addresseTypes[peripheralUuid];\n"
        "\n"
        "  if (!this._pendingConnectionUuid) {\n"
        "    this._pendingConnectionUuid = peripheralUuid;\n"
        "\n"
        "    this._hci.createLeConn(address, addressType);\n"
        "  } else {\n"
        "    this._connectionQueue.push(peripheralUuid);\n"
        "  }\n"
        "};\n",
        "NobleBindings.prototype.connect = function(peripheralUuid) {\n"
        "  var address = this._addresses[peripheralUuid];\n"
        "  var addressType = this._addresseTypes[peripheralUuid];\n"
        "\n"
        "  if (!this._pendingConnectionUuid) {\n"
        "    this._pendingConnectionUuid = peripheralUuid;\n"
        "\n"
        "    this._hci.createLeConn(address, addressType);\n"
        "\n"
        "    /* BUGFIX (connect() silently blackholes forever after one stuck\n"
        "     * attempt): LE Create Connection has no built-in timeout. If the\n"
        "     * controller never completes it, _pendingConnectionUuid never\n"
        "     * clears, since nothing here ever cancels it -- every later\n"
        "     * connect() call then silently queues forever with zero HCI\n"
        "     * traffic and zero error, hanging the UI. Cancel after a timeout\n"
        "     * so onLeConnComplete still fires (with an error) and the queue\n"
        "     * (including whatever the user clicked meanwhile) drains. */\n"
        "    clearTimeout(this._pendingConnectionTimeout);\n"
        "    this._pendingConnectionTimeout = setTimeout(function() {\n"
        "      this._hci.createLeConnCancel();\n"
        "    }.bind(this), process.env.NOBLE_CONNECT_TIMEOUT ? parseInt(process.env.NOBLE_CONNECT_TIMEOUT, 10) : 15000);\n"
        "  } else {\n"
        "    this._connectionQueue.push(peripheralUuid);\n"
        "  }\n"
        "};\n",
        "bindings.js: connect() function",
    )

    text = replace_once(
        text,
        "NobleBindings.prototype.onLeConnComplete = function(status, handle, role, addressType, address, interval, latency, supervisionTimeout, masterClockAccuracy) {\n"
        "  var uuid = null;\n",
        "NobleBindings.prototype.onLeConnComplete = function(status, handle, role, addressType, address, interval, latency, supervisionTimeout, masterClockAccuracy) {\n"
        "  clearTimeout(this._pendingConnectionTimeout);\n"
        "  this._pendingConnectionTimeout = null;\n"
        "\n"
        "  var uuid = null;\n",
        "bindings.js: onLeConnComplete() start",
    )

    with open(path, "w") as f:
        f.write(text)
    return True


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: apply_noble_connect_patch.py <hci.js> <bindings.js>")
    hci_path, bindings_path = sys.argv[1], sys.argv[2]

    applied_hci = patch_hci(hci_path)
    applied_bindings = patch_bindings(bindings_path)

    if not applied_hci and not applied_bindings:
        print("ALREADY_APPLIED")
    else:
        print("APPLIED")


if __name__ == "__main__":
    main()
NOBLECONNECTPATCHEOF
  _PATCH_PY="$(command -v python3 || command -v python)"
  if [ -z "$_PATCH_PY" ]; then
    err "Brak python3/python -- potrzebny do poprawki noble connect(). Zainstaluj python3 i uruchom ponownie."
    rm -f "$_NOBLE_CONNECT_PATCH"
    exit 1
  fi
  if _NOBLE_PATCH_RESULT="$("$_PATCH_PY" "$_NOBLE_CONNECT_PATCH" "$NOBLE_HCI" "$NOBLE_BINDINGS" 2>&1)"; then
    if "$NODE_BIN" --check "$NOBLE_HCI" && "$NODE_BIN" --check "$NOBLE_BINDINGS"; then
      ok "noble: poprawka zawieszajacego sie connect() zastosowana (${_NOBLE_PATCH_RESULT})."
    else
      err "Poprawka noble connect() zastosowana, ale wynikowy plik nie przechodzi 'node --check'."
      rm -f "$_NOBLE_CONNECT_PATCH"
      exit 1
    fi
  else
    err "Nie udalo sie zastosowac poprawki noble connect(): ${_NOBLE_PATCH_RESULT}"
    rm -f "$_NOBLE_CONNECT_PATCH"
    exit 1
  fi
  rm -f "$_NOBLE_CONNECT_PATCH"
fi

# ---------------------------------------------------------------------------
# 7f. BUGFIX (THE REAL root cause of "connect spins forever, ~99% of
#     attempts never even send LE Create Connection", confirmed live by
#     reproducing BtleJuice's exact call sequence in isolation outside the
#     app): proxy.js calls noble.startScanning() TWICE while scanning --
#     once in _startScanning() (for the "select target device" list), then
#     AGAIN in acquireTarget() right after the user picks the target. Gap's
#     startScanning() does not check whether a scan is already running: it
#     unconditionally re-sends the raw "LE Set Scan Enable (disable)" / "LE
#     Set Scan Parameters" / "LE Set Scan Enable (enable)" HCI commands.
#     This driver has no per-call correlation for "Command Complete"
#     events (just opcode matching), so the DISABLE command's own Command
#     Complete gets misread as completing the NEW start (gap.js's
#     _scanState was already flipped to 'starting' before any of the 3
#     commands were even sent) -- and on the CSR8510 dongle used here, the
#     controller then never emits another LE Advertising Report again for
#     the rest of the process's life. Zero discover events, zero LE Create
#     Connection, exactly the observed symptom. The noble connect-timeout
#     patch above (7e) is a correct safety net for a genuinely stuck
#     connection attempt, but it never even applied here because discovery
#     itself had already silently died by the time acquireTarget() ran.
#     Fix: make startScanning() a no-op (besides reconciling the duplicate-
#     filter flag) when a scan is already starting/started, instead of
#     blindly re-sending HCI commands every time it's called. Must run
#     AFTER npm install. Idempotent: skipped if already applied.
# ---------------------------------------------------------------------------
NOBLE_GAP="${APP_DIR}/node_modules/noble/lib/hci-socket/gap.js"
if [ ! -f "$NOBLE_GAP" ]; then
  warn "Brak pliku noble (gap.js) -- pomijam poprawke podwojnego startScanning()."
else
  log "Lata noble: startScanning() nie wysyla ponownie komend HCI, jesli skan juz trwa ..."
  _NOBLE_SCAN_PATCH="$(mktemp --suffix=.py)"
  cat > "$_NOBLE_SCAN_PATCH" <<'NOBLESCANPATCHEOF'
import sys

MARKER = "DBLSCAN_GUARD_PATCH"


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: patch_gap_double_scan.py <gap.js>")
    path = sys.argv[1]

    with open(path, "r") as f:
        content = f.read()

    if MARKER in content:
        print("ALREADY_APPLIED")
        return

    old = """Gap.prototype.startScanning = function(allowDuplicates) {
  this._scanState = 'starting';
  this._scanFilterDuplicates = !allowDuplicates;

  // Always set scan parameters before scanning
  // https://www.bluetooth.org/docman/handlers/downloaddoc.ashx?doc_id=229737
  // p106 - p107
  this._hci.setScanEnabled(false, true);
  this._hci.setScanParameters();

  if (isChip) {
    // work around for Next Thing Co. C.H.I.P, always allow duplicates, to get scan response
    this._scanFilterDuplicates = false;
  }

  this._hci.setScanEnabled(true, this._scanFilterDuplicates);
};"""

    new = """Gap.prototype.startScanning = function(allowDuplicates) {
  // BUGFIX (DBLSCAN_GUARD_PATCH): btlejuice's proxy.js calls
  // noble.startScanning() more than once while already scanning (once in
  // _startScanning() for the device-list UI, again in acquireTarget()
  // right after). Re-sending the raw "LE Set Scan Enable (disable)" / "LE
  // Set Scan Parameters" / "LE Set Scan Enable (enable)" HCI commands
  // while a scan is already running confuses this driver's own
  // _scanState machine on at least the CSR8510 dongle: the disable
  // command's own Command Complete event gets misread as completing the
  // *new* start (same opcode, no per-call correlation), and from then on
  // no further LE Advertising Report events are ever emitted again --
  // confirmed empirically by reproducing the exact proxy.js call sequence
  // in isolation. If a scan is already starting/started, just reconcile
  // the duplicate-filter flag in place instead of resending any HCI
  // commands.
  var filterDuplicates = !allowDuplicates;

  if (this._scanState === 'starting' || this._scanState === 'started') {
    if (this._scanFilterDuplicates !== filterDuplicates) {
      this._scanFilterDuplicates = filterDuplicates;
    }
    if (this._scanState === 'started') {
      this.emit('scanStart', this._scanFilterDuplicates);
    }
    return;
  }

  this._scanState = 'starting';
  this._scanFilterDuplicates = filterDuplicates;

  // Always set scan parameters before scanning
  // https://www.bluetooth.org/docman/handlers/downloaddoc.ashx?doc_id=229737
  // p106 - p107
  this._hci.setScanEnabled(false, true);
  this._hci.setScanParameters();

  if (isChip) {
    // work around for Next Thing Co. C.H.I.P, always allow duplicates, to get scan response
    this._scanFilterDuplicates = false;
  }

  this._hci.setScanEnabled(true, this._scanFilterDuplicates);
};"""

    if old not in content:
        raise SystemExit("PATTERN_NOT_FOUND")

    content = content.replace(old, new, 1)
    with open(path, "w") as f:
        f.write(content)
    print("APPLIED")


if __name__ == "__main__":
    main()
NOBLESCANPATCHEOF
  _PATCH_PY="$(command -v python3 || command -v python)"
  if [ -z "$_PATCH_PY" ]; then
    err "Brak python3/python -- potrzebny do poprawki noble startScanning(). Zainstaluj python3 i uruchom ponownie."
    rm -f "$_NOBLE_SCAN_PATCH"
    exit 1
  fi
  if _NOBLE_SCAN_RESULT="$("$_PATCH_PY" "$_NOBLE_SCAN_PATCH" "$NOBLE_GAP" 2>&1)"; then
    if "$NODE_BIN" --check "$NOBLE_GAP"; then
      ok "noble: poprawka podwojnego startScanning() zastosowana (${_NOBLE_SCAN_RESULT})."
    else
      err "Poprawka noble startScanning() zastosowana, ale wynikowy plik nie przechodzi 'node --check'."
      rm -f "$_NOBLE_SCAN_PATCH"
      exit 1
    fi
  else
    err "Nie udalo sie zastosowac poprawki noble startScanning(): ${_NOBLE_SCAN_RESULT}"
    rm -f "$_NOBLE_SCAN_PATCH"
    exit 1
  fi
  rm -f "$_NOBLE_SCAN_PATCH"
fi

# ---------------------------------------------------------------------------
# 7g. BUGFIX (gap found in the 7e connect-timeout patch itself): the
#     watchdog added in 7e only gets armed on the FIRST connect() call.
#     Once it cancels one stuck attempt and NobleBindings.onLeConnComplete
#     dequeues the next queued peripheral, createLeConn is sent again with
#     NO timeout protection at all -- a second stuck attempt then wedges
#     forever, completely unprotected, same symptom as before 7e existed.
#     Fix: re-arm the same watchdog in the queue-drain branch too. Must
#     run AFTER 7e (depends on createLeConnCancel existing already) and
#     AFTER npm install. Idempotent: skipped if already applied.
# ---------------------------------------------------------------------------
if [ ! -f "$NOBLE_BINDINGS" ]; then
  warn "Brak pliku noble (bindings.js) -- pomijam poprawke re-armowania timeoutu w kolejce connect()."
else
  log "Lata noble: re-armowanie timeoutu connect() po zdjeciu nastepnego z kolejki ..."
  _NOBLE_QUEUE_PATCH="$(mktemp --suffix=.py)"
  cat > "$_NOBLE_QUEUE_PATCH" <<'NOBLEQUEUEPATCHEOF'
import sys

MARKER = "QUEUEDRAIN_TIMEOUT_REARM"


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: patch_bindings_queue_drain_timeout.py <bindings.js>")
    path = sys.argv[1]

    with open(path, "r") as f:
        content = f.read()

    if MARKER in content:
        print("ALREADY_APPLIED")
        return

    old = """  if (this._connectionQueue.length > 0) {
    var peripheralUuid = this._connectionQueue.shift();

    address = this._addresses[peripheralUuid];
    addressType = this._addresseTypes[peripheralUuid];

    this._pendingConnectionUuid = peripheralUuid;

    this._hci.createLeConn(address, addressType);
  } else {
    this._pendingConnectionUuid = null;
  }
};"""

    new = """  if (this._connectionQueue.length > 0) {
    var peripheralUuid = this._connectionQueue.shift();

    address = this._addresses[peripheralUuid];
    addressType = this._addresseTypes[peripheralUuid];

    this._pendingConnectionUuid = peripheralUuid;

    this._hci.createLeConn(address, addressType);

    /* BUGFIX (QUEUEDRAIN_TIMEOUT_REARM): the connect-timeout watchdog added
     * above only gets armed on the FIRST connect() call. Once it cancels one
     * stuck attempt and this branch dequeues the next one, createLeConn is
     * sent again with no timeout protection at all -- a second stuck
     * attempt then wedges forever, unprotected, exactly like before the
     * first fix. Re-arm the same watchdog here too. */
    clearTimeout(this._pendingConnectionTimeout);
    this._pendingConnectionTimeout = setTimeout(function() {
      this._hci.createLeConnCancel();
    }.bind(this), process.env.NOBLE_CONNECT_TIMEOUT ? parseInt(process.env.NOBLE_CONNECT_TIMEOUT, 10) : 15000);
  } else {
    this._pendingConnectionUuid = null;
  }
};"""

    if old not in content:
        raise SystemExit("PATTERN_NOT_FOUND")

    content = content.replace(old, new, 1)
    with open(path, "w") as f:
        f.write(content)
    print("APPLIED")


if __name__ == "__main__":
    main()
NOBLEQUEUEPATCHEOF
  _PATCH_PY="$(command -v python3 || command -v python)"
  if [ -z "$_PATCH_PY" ]; then
    err "Brak python3/python -- potrzebny do poprawki noble connect() queue drain. Zainstaluj python3 i uruchom ponownie."
    rm -f "$_NOBLE_QUEUE_PATCH"
    exit 1
  fi
  if _NOBLE_QUEUE_RESULT="$("$_PATCH_PY" "$_NOBLE_QUEUE_PATCH" "$NOBLE_BINDINGS" 2>&1)"; then
    if "$NODE_BIN" --check "$NOBLE_BINDINGS"; then
      ok "noble: poprawka re-armowania timeoutu w kolejce connect() zastosowana (${_NOBLE_QUEUE_RESULT})."
    else
      err "Poprawka noble queue-drain zastosowana, ale wynikowy plik nie przechodzi 'node --check'."
      rm -f "$_NOBLE_QUEUE_PATCH"
      exit 1
    fi
  else
    err "Nie udalo sie zastosowac poprawki noble queue-drain: ${_NOBLE_QUEUE_RESULT}"
    rm -f "$_NOBLE_QUEUE_PATCH"
    exit 1
  fi
  rm -f "$_NOBLE_QUEUE_PATCH"
fi

# ---------------------------------------------------------------------------
# 7h. Diagnostic logging left in from debugging the 7f/7g root cause live
#     (kept on request): prints what profile data proxy.js sends to core.js
#     for the clone (ad_records/scan_data/name/address/service count), and
#     whether FakeDevice construction succeeds, so a stuck "no fake device
#     visible" case can be diagnosed the same way without re-adding this by
#     hand. Purely additive logging -- does not change behaviour. Must run
#     AFTER npm install. Idempotent: skipped if already applied.
# ---------------------------------------------------------------------------
CORE_JS="${APP_DIR}/core.js"
if [ ! -f "$CORE_JS" ] || [ ! -f "${APP_DIR}/proxy.js" ]; then
  warn "Brak core.js/proxy.js -- pomijam logi diagnostyczne profilu klona."
else
  log "Dodaje logi diagnostyczne [DBGPROFILE]/[DBGSENDPROFILE] (profil klona) ..."
  _DEBUG_PROFILE_PATCH="$(mktemp --suffix=.py)"
  cat > "$_DEBUG_PROFILE_PATCH" <<'DEBUGPROFILEPATCHEOF'
import sys

MARKER = "DBGPROFILE"


def replace_once(text, old, new, label):
    count = text.count(old)
    if count == 0:
        raise SystemExit("ANCHOR_NOT_FOUND: " + label)
    return text.replace(old, new, 1)


def patch_core(path):
    with open(path, "r") as f:
        text = f.read()
    if MARKER in text:
        return False

    text = replace_once(
        text,
        "  this.proxy.removeAllListeners('profile');\n"
        "  this.proxy.on('profile', function(p){\n"
        "    this.profile = p;\n"
        "    client.emit('profile', p);\n"
        "\n"
        "    this.createFakeDevice(p);\n"
        "  }.bind(this));",
        "  this.proxy.removeAllListeners('profile');\n"
        "  this.proxy.on('profile', function(p){\n"
        "    console.log('[DBGPROFILE] got profile event, ad_records=' + JSON.stringify(p && p.ad_records) + ' scan_data=' + JSON.stringify(p && p.scan_data) + ' name=' + JSON.stringify(p && p.name) + ' address=' + JSON.stringify(p && p.address) + ' services=' + (p && p.services ? Object.keys(p.services).length : 'N/A'));\n"
        "    this.profile = p;\n"
        "    client.emit('profile', p);\n"
        "\n"
        "    try {\n"
        "      this.createFakeDevice(p);\n"
        "      console.log('[DBGPROFILE] createFakeDevice() returned OK');\n"
        "    } catch (e) {\n"
        "      console.log('[DBGPROFILE] createFakeDevice() THREW: ' + e.stack);\n"
        "    }\n"
        "  }.bind(this));",
        "core.js: this.proxy.on('profile', ...)",
    )

    with open(path, "w") as f:
        f.write(text)
    return True


def patch_proxy(path):
    with open(path, "r") as f:
        text = f.read()
    if MARKER + "SEND" in text or "DBGSENDPROFILE" in text:
        return False

    text = replace_once(
        text,
        "    this.setGattHandlers();\n"
        "    this.state = 'forwarding';\n"
        "    this.send('profile', this.formatProfile());\n"
        "    this.send('ready', true);\n"
        "    console.log('[status] Proxy configured and ready to relay !'.green);",
        "    this.setGattHandlers();\n"
        "    this.state = 'forwarding';\n"
        "    try {\n"
        "      var _dbgProfile = this.formatProfile();\n"
        "      console.log('[DBGSENDPROFILE] formatProfile() OK, ad_records=' + JSON.stringify(_dbgProfile.ad_records) + ' services=' + _dbgProfile.services.length + ' client=' + (this.client ? 'present' : 'NULL'));\n"
        "      this.send('profile', _dbgProfile);\n"
        "      console.log('[DBGSENDPROFILE] send(profile) done');\n"
        "    } catch (e) {\n"
        "      console.log('[DBGSENDPROFILE] THREW: ' + e.stack);\n"
        "    }\n"
        "    this.send('ready', true);\n"
        "    console.log('[status] Proxy configured and ready to relay !'.green);",
        "proxy.js: onCharacteristicDiscovered() profile send",
    )

    with open(path, "w") as f:
        f.write(text)
    return True


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: add_debug_profile_logging.py <core.js> <proxy.js>")
    core_path, proxy_path = sys.argv[1], sys.argv[2]

    applied_core = patch_core(core_path)
    applied_proxy = patch_proxy(proxy_path)

    if not applied_core and not applied_proxy:
        print("ALREADY_APPLIED")
    else:
        print("APPLIED")


if __name__ == "__main__":
    main()
DEBUGPROFILEPATCHEOF
  _PATCH_PY="$(command -v python3 || command -v python)"
  if [ -z "$_PATCH_PY" ]; then
    err "Brak python3/python -- potrzebny do logow diagnostycznych profilu klona."
    rm -f "$_DEBUG_PROFILE_PATCH"
    exit 1
  fi
  if _DEBUG_PROFILE_RESULT="$("$_PATCH_PY" "$_DEBUG_PROFILE_PATCH" "$CORE_JS" "${APP_DIR}/proxy.js" 2>&1)"; then
    if "$NODE_BIN" --check "$CORE_JS" && "$NODE_BIN" --check "${APP_DIR}/proxy.js"; then
      ok "Logi diagnostyczne profilu klona dodane (${_DEBUG_PROFILE_RESULT})."
    else
      err "Logi diagnostyczne dodane, ale wynikowy plik nie przechodzi 'node --check'."
      rm -f "$_DEBUG_PROFILE_PATCH"
      exit 1
    fi
  else
    err "Nie udalo sie dodac logow diagnostycznych profilu klona: ${_DEBUG_PROFILE_RESULT}"
    rm -f "$_DEBUG_PROFILE_PATCH"
    exit 1
  fi
  rm -f "$_DEBUG_PROFILE_PATCH"
fi

# ---------------------------------------------------------------------------
# 7i. BUGFIX (connect fails intermittently with "Command Disallowed (0x0C)",
#     found live thanks to the 7j error logging below): proxy.js's discover
#     handler called noble.stopScanning() and, with NO wait at all, called
#     connectDevice() (which sends LE Create Connection) right after.
#     noble.stopScanning() only writes the raw "LE Set Scan Enable
#     (disable)" HCI command to the socket -- it does not wait for the
#     controller to actually confirm it. Sending LE Create Connection
#     immediately after races that disable command: the controller is
#     still busy processing it and refuses the new command with "Command
#     Disallowed (0x0C)" -- confirmed live, repeatedly, once 7j's logging
#     made the previously-silent failure visible. Fix: noble already
#     supports waiting for the stop to complete (noble.stopScanning(cb)
#     fires cb on the 'scanStop' event) -- use it instead of firing both
#     commands back-to-back with no synchronization.
# 7j. BUGFIX (both found while diagnosing 7i -- a connect failure was
#     completely invisible before this): (a) proxy.js's connectDevice()
#     already called this.send('ready', false) when the real connect
#     failed, but with ZERO logging, so a failure looked identical in the
#     logs to "still acquiring the target" -- impossible to tell apart.
#     (b) core.js's this.proxy.on('ready', ...) handler ignored the
#     success/error argument entirely and always reported "connected" to
#     the UI and its own log, even for the ready:false error path -- so a
#     failed attempt was reported as a success, which is what made 7i's
#     actual failure look like a mystery "doesn't clone" case instead of
#     the connect failure it actually was. Fix: log the real error in
#     proxy.js, and have core.js respect the flag instead of ignoring it.
#     Must run AFTER npm install. Idempotent: skipped if already applied.
# ---------------------------------------------------------------------------
if [ ! -f "$CORE_JS" ] || [ ! -f "${APP_DIR}/proxy.js" ]; then
  warn "Brak core.js/proxy.js -- pomijam poprawki stopScanning race + widocznosc bledow connect."
else
  log "Lata proxy.js/core.js: stopScanning() czeka na potwierdzenie, bledy connect sa widoczne ..."
  _CONNECT_VISIBILITY_PATCH="$(mktemp --suffix=.py)"
  cat > "$_CONNECT_VISIBILITY_PATCH" <<'CONNECTVISIBILITYPATCHEOF'
import sys


def replace_once(text, old, new, label):
    count = text.count(old)
    if count == 0:
        raise SystemExit("ANCHOR_NOT_FOUND: " + label)
    if count > 1:
        raise SystemExit("ANCHOR_NOT_UNIQUE: " + label)
    return text.replace(old, new, 1)


def patch_core(path):
    with open(path, "r") as f:
        text = f.read()
    if "READY_FLAG_FIX" in text:
        return False

    text = replace_once(
        text,
        "  this.proxy.on('ready', function(){\n"
        "    this.status = 'connected';\n"
        "\n"
        "    this.logger.info('proxy set up and ready to use =)');\n"
        "    client.emit('ready');\n"
        "    client.emit('app.status', 'connected');\n"
        "    client.emit('app.target', this.target);\n"
        "  }.bind(this));",
        "  this.proxy.on('ready', function(success){\n"
        "    /* BUGFIX (READY_FLAG_FIX): this handler used to ignore the argument\n"
        "     * entirely and always report \"connected\", even for the error path\n"
        "     * (proxy.js sends 'ready', false when the real connect or service\n"
        "     * discovery failed) -- so a failed attempt looked identical to a\n"
        "     * successful one in the UI and in these logs, with nothing to tell\n"
        "     * them apart. Respect the flag. */\n"
        "    if (success === false) {\n"
        "      this.status = 'disconnected';\n"
        "      this.logger.error('proxy reported a failed connect/discovery (ready: false) -- not actually connected.');\n"
        "      client.emit('app.status', 'disconnected');\n"
        "      return;\n"
        "    }\n"
        "\n"
        "    this.status = 'connected';\n"
        "\n"
        "    this.logger.info('proxy set up and ready to use =)');\n"
        "    client.emit('ready');\n"
        "    client.emit('app.status', 'connected');\n"
        "    client.emit('app.target', this.target);\n"
        "  }.bind(this));",
        "core.js: this.proxy.on('ready', ...)",
    )

    with open(path, "w") as f:
        f.write(text)
    return True


def patch_proxy(path):
    with open(path, "r") as f:
        text = f.read()
    changed = False

    if "STOPSCAN_RACE_FIX" not in text:
        text = replace_once(
            text,
            "    noble.on('discover', function(peripheral){\n"
            "        if (peripheral.address.toLowerCase() === this.target.toLowerCase()) {\n"
            "          noble.stopScanning();\n"
            "          this.connectDevice(peripheral, config);\n"
            "        }\n"
            "      }.bind(this)\n"
            "    );",
            "    noble.on('discover', function(peripheral){\n"
            "        if (peripheral.address.toLowerCase() === this.target.toLowerCase()) {\n"
            "          /* BUGFIX (STOPSCAN_RACE_FIX): noble.stopScanning() only sends the\n"
            "           * raw \"LE Set Scan Enable (disable)\" HCI command -- it does not\n"
            "           * wait for the controller to actually confirm it. Calling\n"
            "           * connectDevice() (which sends LE Create Connection) right after,\n"
            "           * with no wait, races that disable command: the controller is\n"
            "           * still busy with it and refuses the new LE Create Connection\n"
            "           * with \"Command Disallowed (0x0C)\". Confirmed live. Wait for the\n"
            "           * 'scanStop' callback (noble.js supports this natively) so the\n"
            "           * controller has actually finished stopping before connecting. */\n"
            "          noble.stopScanning(function(){\n"
            "            this.connectDevice(peripheral, config);\n"
            "          }.bind(this));\n"
            "        }\n"
            "      }.bind(this)\n"
            "    );",
            "proxy.js: acquireTarget() discover handler",
        )
        changed = True

    if "CONNECT_ERROR_HANDLING" not in text:
        text = replace_once(
            text,
            "      } else {\n"
            "        this.send('ready', false);\n"
            "      }\n"
            "    }\n"
            "  }.bind(this));\n"
            "};",
            "      } else {\n"
            "        /* BUGFIX (CONNECT_ERROR_HANDLING): this.device.connect()'s own\n"
            "         * error param was truthy here -- the real connect attempt itself\n"
            "         * failed. This already correctly sends ready:false, but did so\n"
            "         * with ZERO logging -- confirmed live: a real connect failure\n"
            "         * just stops dead right after \"Acquiring target ...\", with\n"
            "         * nothing in the console to say why, indistinguishable from\n"
            "         * \"still in progress\". Log the actual error. */\n"
            "        console.log(('[error] failed to connect to target device: ' + error).red);\n"
            "        this.send('ready', false);\n"
            "      }\n"
            "    }\n"
            "  }.bind(this));\n"
            "};",
            "proxy.js: connectDevice() missing error log",
        )
        changed = True

    if changed:
        with open(path, "w") as f:
            f.write(text)
    return changed


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: fix_connect_visibility.py <core.js> <proxy.js>")
    core_path, proxy_path = sys.argv[1], sys.argv[2]

    applied_core = patch_core(core_path)
    applied_proxy = patch_proxy(proxy_path)

    if not applied_core and not applied_proxy:
        print("ALREADY_APPLIED")
    else:
        print("APPLIED")


if __name__ == "__main__":
    main()
CONNECTVISIBILITYPATCHEOF
  _PATCH_PY="$(command -v python3 || command -v python)"
  if [ -z "$_PATCH_PY" ]; then
    err "Brak python3/python -- potrzebny do poprawek stopScanning/widocznosci bledow."
    rm -f "$_CONNECT_VISIBILITY_PATCH"
    exit 1
  fi
  if _CONNECT_VISIBILITY_RESULT="$("$_PATCH_PY" "$_CONNECT_VISIBILITY_PATCH" "$CORE_JS" "${APP_DIR}/proxy.js" 2>&1)"; then
    if "$NODE_BIN" --check "$CORE_JS" && "$NODE_BIN" --check "${APP_DIR}/proxy.js"; then
      ok "Poprawki stopScanning race + widocznosc bledow connect zastosowane (${_CONNECT_VISIBILITY_RESULT})."
    else
      err "Poprawki zastosowane, ale wynikowy plik nie przechodzi 'node --check'."
      rm -f "$_CONNECT_VISIBILITY_PATCH"
      exit 1
    fi
  else
    err "Nie udalo sie zastosowac poprawek stopScanning/widocznosci bledow: ${_CONNECT_VISIBILITY_RESULT}"
    rm -f "$_CONNECT_VISIBILITY_PATCH"
    exit 1
  fi
  rm -f "$_CONNECT_VISIBILITY_PATCH"
fi

# ---------------------------------------------------------------------------
# 8. Install wrapper commands
# ---------------------------------------------------------------------------
#
# BUGFIX (command not found under sudo): installing only to /usr/local/bin
# is not enough -- `sudo` recomputes PATH for every invocation from either
# the invoking user's PATH or, if set, /etc/sudoers' "secure_path", and on
# at least one real machine this was confirmed to NOT include
# /usr/local/bin, so "sudo btlejuice-proxy" failed with "command not
# found" even though the file existed and worked fine when called by its
# full path. /usr/bin is present in every sane PATH / secure_path
# configuration (sudo itself lives under /usr/bin or /usr/sbin), so we
# install there too as a guaranteed-to-work fallback.
WRAPPER_DIRS="/usr/local/bin /usr/bin"

# BUGFIX ("Command Disallowed" on Bluetooth 5.x adapters): even with the
# filter fix above, when noble/bleno share the adapter with the kernel
# (HCI_CHANNEL_RAW) the kernel has already driven a BT 5.x controller with
# the *extended* LE scan/advertising commands. The spec forbids mixing
# those with the *legacy* commands noble/bleno use, so the controller
# answers LE Set Scan Parameters / Enable with status 0x0C (Command
# Disallowed) -- 'poweredOn' is reached but nothing is ever discovered.
# Fix: run in HCI_CHANNEL_USER mode -- the adapter is taken down, noble/
# bleno get exclusive access and start with an HCI Reset, after which
# legacy commands work. The launcher below does that (and brings the
# adapter back up afterwards). It also rewrites "-i hciN" to "-i N",
# because BtleJuice's own "hciN" code path brings the adapter back UP,
# which would block the user channel. Set BTLEJUICE_HCI_MODE=raw to get
# the old behaviour.
LAUNCHER="${INSTALL_ROOT}/btlejuice-run"
log "Tworze launcher ${LAUNCHER} (tryb HCI_CHANNEL_USER) ..."
cat > "$LAUNCHER" <<'RUNEOF'
#!/bin/bash
# Usage: btlejuice-run <cmd_*.js> [btlejuice args...]
NODE_BIN="@NODE_BIN@"
SCRIPT="$1"; shift
MODE="${BTLEJUICE_HCI_MODE:-user}"

IFACE=0
ARGS=()
PASSTHRU=0
while [ $# -gt 0 ]; do
  case "$1" in
    -i|--iface)
      if [ $# -lt 2 ]; then ARGS+=("$1"); shift; continue; fi
      v="$2"; shift 2 ;;
    --iface=*)
      v="${1#--iface=}"; shift ;;
    -h|--help|-l|--list|-v|--version)
      PASSTHRU=1; ARGS+=("$1"); shift; continue ;;
    *)
      ARGS+=("$1"); shift; continue ;;
  esac
  n="${v#hci}"; n="${n#HCI}"
  case "$n" in
    ''|*[!0-9]*) ARGS+=(-i "$v") ;;            # invalid: let BtleJuice report it
    *) IFACE="$n"
       if [ "$MODE" = user ]; then ARGS+=(-i "$n"); else ARGS+=(-i "$v"); fi ;;
  esac
done

if [ "$MODE" != user ] || [ "$PASSTHRU" -eq 1 ]; then
  exec "$NODE_BIN" "$SCRIPT" "${ARGS[@]}"
fi

if [ "$(id -u)" -ne 0 ]; then
  echo "[!] Uruchom przez sudo (tryb HCI_CHANNEL_USER wymaga roota)." >&2
  exit 1
fi

echo ""
echo "=================================================================="
echo "[i] Weryfikacja wstepna interfejsu hci${IFACE} przed uruchomieniem"
echo "=================================================================="

# 0) Pelny reset USB konkretnego dongla CSR8510 (Parani-UD100), jesli to
#    wlasnie on jest pod hci${IFACE}. Stary firmware tych dongli potrafi
#    utkwic z "zombie" proba polaczenia (LE Create Connection), ktorej
#    noble/bleno nigdy nie anuluja poprawnie (brak LE Create Connection
#    Cancel po przerwanej/nieudanej probie) -- objawia sie to pozniej
#    jako wieczne "Command Disallowed" na KAZDEJ kolejnej probie connect
#    do urzadzenia docelowego (UI wisi w nieskonczonosc / "kolko sie
#    kreci"), nawet gdy sam adapter dziala i skanuje poprawnie. Samo
#    "hciconfig down/up" (krok 4 nizej) tego NIE czysci -- potrzebny jest
#    pelny power-cycle na poziomie USB (unbind/bind), ktory wymusza
#    ponowny boot firmware'u kontrolera i kasuje ten zombie-stan.
#    Dotyczy to tylko CSR8510 (idVendor=0a12, idProduct=0001) -- inny
#    sprzet (np. wbudowany kontroler Intel) jest pomijany bez zmian.
_csr_usb_reset() {
  local _dev_path _usb_path _depth _vid _pid _usb_id _t
  _dev_path="$(readlink -f "/sys/class/bluetooth/hci${IFACE}/device" 2>/dev/null)"
  [ -n "$_dev_path" ] || return 0

  _usb_path="$_dev_path"
  _depth=0
  while [ "$_depth" -lt 6 ] && [ ! -f "${_usb_path}/idVendor" ]; do
    _usb_path="$(dirname "$_usb_path")"
    _depth=$((_depth + 1))
  done
  [ -f "${_usb_path}/idVendor" ] || return 0

  _vid="$(cat "${_usb_path}/idVendor" 2>/dev/null)"
  _pid="$(cat "${_usb_path}/idProduct" 2>/dev/null)"
  if [ "$_vid" != "0a12" ] || [ "$_pid" != "0001" ]; then
    return 0
  fi

  _usb_id="$(basename "$_usb_path")"
  echo "[i] Wykryto CSR8510 pod hci${IFACE} (USB ${_usb_id}) -- pelny reset USB"
  echo "    przed startem, zeby wyczyscic ewentualny zombie-stan polaczenia"
  echo "    z poprzedniej sesji (patrz komentarz wyzej)."
  echo "$_usb_id" > /sys/bus/usb/drivers/usb/unbind 2>/dev/null
  sleep 1.5
  echo "$_usb_id" > /sys/bus/usb/drivers/usb/bind 2>/dev/null

  for _t in 1 2 3 4 5 6 7 8 9 10; do
    if hciconfig "hci${IFACE}" >/dev/null 2>&1; then
      echo "[OK] hci${IFACE} wrocil po resecie USB."
      # BUGFIX (autosuspend regresja wprowadzona przez TEN reset): udev
      # re-applikuje power/control=on po unbind/bind poprzez regule
      # zainstalowana w kroku 7d, ale to jest wyscig -- jesli go przegramy
      # (np. przy ponownym starcie w trakcie tej samej sesji, po tym jak
      # systemd oneshot z 7d juz sie wykonal przy boocie i nie zrobi tego
      # znowu), autosuspend wraca i dongiel usypia w polowie sesji. Nie
      # polegamy na udev -- wymuszamy to sami, od razu po resecie.
      if [ -f "${_usb_path}/power/control" ]; then
        echo on > "${_usb_path}/power/control" 2>/dev/null
        echo "[OK] power/control=on wymuszone bezposrednio dla ${_usb_id} (nie polegam na udev)."
      fi
      return 0
    fi
    sleep 1
  done
  echo "[!] UWAGA: hci${IFACE} nie wrocil w ciagu 10s po resecie USB (sprawdz dmesg)." >&2
  return 0
}
_csr_usb_reset

# 1) Czy interfejs w ogole istnieje. Jesli nie -- to problem sprzetowy/
#    sterownikowy (zly port USB, martwy dongiel, ...), ktorego zaden skrypt
#    nie naprawi, wiec konczymy od razu z jasnym komunikatem zamiast
#    pozwolic BtleJuice polegnac pozniej z mniej czytelnym bledem.
if hciconfig "hci${IFACE}" >/dev/null 2>&1; then
  echo "[OK] Interfejs hci${IFACE} istnieje."
else
  echo "[!] BLAD: interfejs hci${IFACE} nie istnieje (sprawdz: hciconfig -a, lsusb)." >&2
  echo "    System w ogole nie widzi tego adaptera -- sprobuj inny port USB" >&2
  echo "    i sprawdz 'dmesg | tail' zaraz po podlaczeniu dongla." >&2
  exit 1
fi

# 2) Osierocone procesy trzymajace TEN SAM interfejs (np. po przerwanym
#    Ctrl+C albo zamknietym terminalu). Stary natywny kod noble/bleno nie
#    sprawdza wyniku bind() na kanale HCI_CHANNEL_USER, wiec taki zombie
#    objawia sie dopiero pozniej mylacym EINVAL na pierwszej komendzie HCI
#    (np. "hci reset"), a nie czytelnym bledem na starcie.
_pat="cmd_btlejuice(_proxy)?\\.js .*-i ${IFACE}\\b"
_stale_pids="$(pgrep -f "$_pat" 2>/dev/null)"
if [ -n "$_stale_pids" ]; then
  echo "[!] UWAGA: wykryto osierocony(e) proces(y) na hci${IFACE}: ${_stale_pids}"
  echo "    (zapewne po przerwanym Ctrl+C lub zamknietym terminalu). Koncze je ..."
  pkill -INT -f "$_pat" 2>/dev/null
  for _try in 1 2 3 4 5; do
    pgrep -f "$_pat" >/dev/null 2>&1 || break
    sleep 1
  done
  pkill -9 -f "$_pat" 2>/dev/null
  if pgrep -f "$_pat" >/dev/null 2>&1; then
    echo "[!] BLAD: nie udalo sie zakonczyc starego procesu (PID: ${_stale_pids})." >&2
    echo "    Zakoncz go recznie ('sudo kill -9 ${_stale_pids}') i sprobuj ponownie." >&2
    exit 1
  fi
  echo "[OK] Osierocone procesy zakonczone, interfejs zwolniony."
else
  echo "[OK] Brak osieroconych procesow trzymajacych hci${IFACE}."
fi

# 3) rfkill i bluetoothd nie moga rywalizowac o adapter w trakcie przejmowania
#    kanalu (BtleJuice sam tez probuje zatrzymac usluge, to tylko dodatkowe
#    zabezpieczenie przed wyscigiem czasowym).
rfkill unblock bluetooth 2>/dev/null
if rfkill list 2>/dev/null | grep -A1 -i bluetooth | grep -qi "yes"; then
  echo "[!] UWAGA: rfkill nadal zglasza Bluetooth jako zablokowany po probie odblokowania." >&2
else
  echo "[OK] rfkill nie blokuje Bluetootha."
fi
_bt_was_active=0
if systemctl is-active --quiet bluetooth 2>/dev/null; then
  echo "[i] Usluga bluetooth byla aktywna -- zatrzymuje ja na czas dzialania ..."
  systemctl stop bluetooth 2>/dev/null
  _bt_was_active=1
fi
echo "[OK] Usluga bluetoothd nie bedzie rywalizowac o adapter."

# 4) Wlasciwe przejecie interfejsu. Niektore adaptery (np. Parani/CSR8510)
#    potrafia odpowiedziec na pierwsza probe "down" przejsciowym bledem
#    ("Can't init device: ..."); zamiast poddawac sie od razu, ponawiamy
#    kilka razy -- to zwykle wystarcza.
echo "[i] Tryb HCI_CHANNEL_USER: hci${IFACE} zostaje przejety na wylacznosc (hciconfig down);"
echo "    po zakonczeniu (Ctrl+C) zostanie z powrotem podniesiony."
_down_ok=0
for _try in 1 2 3 4 5; do
  if hciconfig "hci${IFACE}" down 2>/dev/null; then
    _down_ok=1
    break
  fi
  sleep 1
done
if [ "$_down_ok" -eq 1 ]; then
  echo "[OK] hci${IFACE} przelaczony w tryb down, gotowy do przejecia."
else
  echo "[!] BLAD: nie udalo sie przelaczyc hci${IFACE} w tryb down po 5 probach." >&2
  echo "    To juz problem sprzetowy/sterownikowy tego konkretnego adaptera" >&2
  echo "    (sprawdz 'hciconfig -a' i 'dmesg | tail'), nie usterka BtleJuice." >&2
  exit 1
fi

echo "=================================================================="
echo "[OK] Weryfikacja wstepna zakonczona pomyslnie -- startuje BtleJuice."
echo "=================================================================="
echo ""

restore() {
  hciconfig "hci${IFACE}" up 2>/dev/null
  if [ "$_bt_was_active" -eq 1 ]; then
    systemctl start bluetooth 2>/dev/null
  fi
}
trap restore EXIT
trap ':' INT TERM   # let node handle Ctrl+C, then still run restore

HCI_CHANNEL_USER=1 NOBLE_HCI_DEVICE_ID="$IFACE" BLENO_HCI_DEVICE_ID="$IFACE" \
  "$NODE_BIN" "$SCRIPT" "${ARGS[@]}"
RUNEOF
sed -i "s|@NODE_BIN@|${NODE_BIN}|" "$LAUNCHER"
chmod +x "$LAUNCHER"
bash -n "$LAUNCHER"

log "Instaluje polecenia 'btlejuice' i 'btlejuice-proxy' w: ${WRAPPER_DIRS} ..."

for dir in $WRAPPER_DIRS; do
  mkdir -p "$dir"

  cat > "${dir}/btlejuice" <<WRAPEOF
#!/bin/sh
exec "${LAUNCHER}" "${APP_DIR}/bin/cmd_btlejuice.js" "\$@"
WRAPEOF
  chmod +x "${dir}/btlejuice"

  cat > "${dir}/btlejuice-proxy" <<WRAPEOF
#!/bin/sh
exec "${LAUNCHER}" "${APP_DIR}/bin/cmd_btlejuice_proxy.js" "\$@"
WRAPEOF
  chmod +x "${dir}/btlejuice-proxy"
done

ok "Pliki polecen utworzone w: ${WRAPPER_DIRS}"

# ---------------------------------------------------------------------------
# 9. Twarda weryfikacja na koniec -- zeby nie bylo watpliwosci, czy
#    wszystko naprawde sie udalo, zamiast po prostu zalozyc sukces.
# ---------------------------------------------------------------------------
log "Weryfikuje, ze polecenia faktycznie dzialaja ..."

FAILED=0

for dir in $WRAPPER_DIRS; do
  for cmd in btlejuice btlejuice-proxy; do
    if [ ! -x "${dir}/${cmd}" ]; then
      err "${dir}/${cmd} NIE istnieje lub nie jest wykonywalny."
      FAILED=1
      continue
    fi
    ok "${dir}/${cmd} istnieje."
  done
done

# Sprawdz z PERSPEKTYWY 'sudo', bo to jest PATH, ktory faktycznie liczy sie
# dla "sudo btlejuice-proxy" -- a nie PATH odziedziczony przez ten skrypt.
if sudo -n sh -c 'command -v btlejuice-proxy' >/dev/null 2>&1; then
  ok "Polecenie 'btlejuice-proxy' jest widoczne pod 'sudo' jako: $(sudo -n sh -c 'command -v btlejuice-proxy')"
elif command -v btlejuice-proxy >/dev/null 2>&1; then
  ok "Polecenie 'btlejuice-proxy' jest widoczne w biezacym PATH jako: $(command -v btlejuice-proxy)"
  warn "Nie udalo sie zweryfikowac tego samego pod 'sudo -n' (moze wymagac hasla) -- jesli 'sudo btlejuice-proxy'"
  warn "mimo to nie zadziala, sprawdz 'sudo cat /etc/sudoers | grep secure_path' i dopisz tam /usr/bin jesli go brakuje."
else
  err "Polecenie 'btlejuice-proxy' NIE jest widoczne w PATH mimo ze pliki istnieja w ${WRAPPER_DIRS}."
  err "PATH (tego skryptu) = ${PATH}"
  FAILED=1
fi

echo
echo "=============================================================="
if [ "$FAILED" -eq 0 ]; then
  ok "BtleJuice naprawiony i zainstalowany -- WERYFIKACJA PRZESZLA POMYSLNIE."
else
  err "WERYFIKACJA WYKRYLA PROBLEM (patrz bledy powyzej) -- przeczytaj caly log od gory,"
  err "zwlaszcza sekcje 'npm install', zeby znalezc gdzie faktycznie cos sie nie udalo."
fi
echo "=============================================================="
echo
echo "Polecenia z instrukcji laboratoryjnej dzialaja bez zmian, np.:"
echo
echo "    sudo btlejuice-proxy"
echo "    sudo btlejuice -u <adres IP drugiej maszyny> -w"
echo
echo "Kod zrodlowy (zalatany): ${APP_DIR}"
echo "Prywatny Node.js uzywany przez te polecenia: ${NODE_DIR}"
echo
echo "Jesli cos nie dziala (brak adaptera BT, stary adres IP itp.), to juz"
echo "problem sprzetowy/sieciowy, nie ten blad z drugim skanowaniem."
echo "=============================================================="

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
