#!/bin/sh
# Prüft waechter.sh an einem nachgebauten Geräteverzeichnis.
cd "$(dirname "$0")" || exit 1
dir=$(mktemp -d)
phy=$dir/iio:device0 tx=$dir/iio:device2
mkdir -p "$phy" "$tx/buffer"
echo ad9361-phy > "$phy/name"
echo cf-ad9361-dds-core-lpc > "$tx/name"
lo=$phy/out_altvoltage1_TX_LO_powerdown gain=$phy/out_voltage0_hardwaregain
echo 0 > "$lo"; echo -20 > "$gain"; echo 1 > "$tx/buffer/enable"

IIO=$dir INTERRUPTS=$dir/interrupts ${SHELL_UNDER_TEST:-sh} ./waechter.sh & pid=$!
trap 'kill $pid; rm -r "$dir"' EXIT
fail() { echo "FEHLER: $1"; exit 1; }
state() { echo "$(cat "$lo") $(cat "$gain")"; }

# Ohne Zähler gilt der offene Puffer.
sleep 3.5
[ "$(state)" = "0 -20" ] || fail "greift in eine laufende Sendung ein"
echo 0 > "$tx/buffer/enable"
sleep 0.5
[ "$(cat "$lo")" = 0 ] || fail "wartet nicht"
sleep 3
[ "$(state)" = "1 -89.75" ] || fail "schaltet nicht ab"
[ ! -e "$phy/out_voltage1_hardwaregain" ] || fail "legt Dateien an"

# Mit Zähler: Blöcke gehen hinaus, dann bleibt der Puffer offen, aber es kommt nichts mehr.
blocks() { printf ' 50: 77 GIC-0 89 Level 7c400000.dma\n 51: %s GIC-0 88 Level 7c420000.dma\n' "$1" > "$dir/interrupts"; }
blocks 0; echo 1 > "$tx/buffer/enable"; echo -20 > "$gain"; echo 0 > "$lo"
for n in 1 2 3 4 5 6 7 8 9 10; do sleep 0.4; blocks $n; done
[ "$(state)" = "0 -20" ] || fail "greift ein, obwohl Daten fließen"
sleep 4
[ "$(state)" = "1 -89.75" ] || fail "merkt nicht, dass keine Daten mehr kommen"
echo "Wächter in Ordnung"
