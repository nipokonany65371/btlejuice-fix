#!/bin/bash
# Noble diagnostic for BtleJuice "no devices" issue. Run with: sudo bash noble-diag.sh
# Writes everything to /tmp/noble-diag.log
NODE=/opt/btlejuice-fix/node-v8.17.0-linux-x64/bin/node
LOG=/tmp/noble-diag.log
cd /opt/btlejuice-fix/app || exit 1
{
echo "=== kernel: $(uname -r)"
echo "=== hciconfig:"; hciconfig -a hci0 2>&1 | head -6
echo "=== btmgmt info:"; timeout 3 btmgmt --index 0 info 2>&1 | head -8
echo "=== processes holding bluetooth:"; ps aux | grep -Ei 'bluetoothd|btlejuice|noble|node ' | grep -v grep
echo
echo "=== TEST 1: plain noble, DEBUG=hci,bindings,gap  (12s)"
DEBUG=hci,bindings,gap timeout 12 "$NODE" -e "
  var noble = require('noble');
  noble.on('stateChange', function(s){ console.log('EVENT stateChange:', s); });
  setInterval(function(){ console.log('poll state:', noble.state); }, 3000);
" 2>&1
echo
echo "=== TEST 2: plain noble + manual kick of setScanParameters after 3s  (12s)"
DEBUG=hci timeout 12 "$NODE" -e "
  var noble = require('noble');
  noble.on('stateChange', function(s){
    console.log('EVENT stateChange:', s);
    if (s === 'poweredOn') noble.startScanning([], true);
  });
  noble.on('discover', function(p){ console.log('DISCOVERED', p.address, p.advertisement.localName); });
  setTimeout(function(){
    if (noble.state !== 'poweredOn') {
      console.log('--- kicking hci manually');
      var hci = noble._bindings._hci;
      hci.setScanEnabled(false, true);
      hci.setScanParameters();
    }
  }, 3000);
" 2>&1
echo
echo "=== TEST 3: HCI_CHANNEL_USER mode (takes adapter exclusively; hci0 is brought down first)  (12s)"
hciconfig hci0 down
HCI_CHANNEL_USER=1 NOBLE_HCI_DEVICE_ID=0 DEBUG=hci timeout 12 "$NODE" -e "
  var noble = require('noble');
  noble.on('stateChange', function(s){
    console.log('EVENT stateChange:', s);
    if (s === 'poweredOn') noble.startScanning([], true);
  });
  noble.on('discover', function(p){ console.log('DISCOVERED', p.address, p.advertisement.localName); });
" 2>&1
hciconfig hci0 up
echo "=== done"
} 2>&1 | tee "$LOG"
echo; echo "Log saved to $LOG"
