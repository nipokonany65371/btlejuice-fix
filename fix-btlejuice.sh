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
if ! hciconfig "hci${IFACE}" >/dev/null 2>&1; then
  echo "[!] Interfejs hci${IFACE} nie istnieje (sprawdz: hciconfig -a)." >&2
  exit 1
fi

echo "[i] Tryb HCI_CHANNEL_USER: hci${IFACE} zostaje przejety na wylacznosc (hciconfig down);"
echo "    po zakonczeniu (Ctrl+C) zostanie z powrotem podniesiony."
hciconfig "hci${IFACE}" down
restore() { hciconfig "hci${IFACE}" up 2>/dev/null; }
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
