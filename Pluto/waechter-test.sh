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

IIO=$dir ${SHELL_UNDER_TEST:-sh} ./waechter.sh & pid=$!
trap 'kill $pid; rm -r "$dir"' EXIT
fail() { echo "FEHLER: $1"; exit 1; }

sleep 3.5
[ "$(cat "$lo") $(cat "$gain")" = "0 -20" ] || fail "greift in eine laufende Sendung ein"
echo 0 > "$tx/buffer/enable"
sleep 0.5
[ "$(cat "$lo")" = 0 ] || fail "wartet nicht"
sleep 3
[ "$(cat "$lo") $(cat "$gain")" = "1 -89.75" ] || fail "schaltet nicht ab"
[ ! -e "$phy/out_voltage1_hardwaregain" ] || fail "legt Dateien an"
echo "Wächter in Ordnung"
