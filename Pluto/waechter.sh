#!/bin/sh
# Wächter auf dem Pluto: schaltet den Sender ab, wenn sein Oszillator läuft,
# aber etwa zwei Sekunden lang keine Sendedaten mehr ankommen. Das ist der Fall, wenn
# die App abstürzt oder die Verbindung abreißt. Bei einer gewöhnlichen
# Sendung greift er nicht ein.
#
# Verschwindet das Netz, merkt der Server auf dem Pluto das erst nach gut einer
# Minute und lässt den Sendepuffer so lange offen. Deshalb zählt nicht der offene
# Puffer, sondern ob noch Blöcke hinausgehen: Jeder löst eine Unterbrechung aus.
#
# Einrichten (Kennwort ab Werk: analog):
#   scp -O waechter.sh root@192.168.2.1:/mnt/jffs2/waechter.sh
#   ssh root@192.168.2.1
#     echo 'sh /mnt/jffs2/waechter.sh &' >> /mnt/jffs2/autorun.sh
#     reboot
#
# Achtung: Auch Programme, die den Oszillator lange vor den Daten einschalten,
# werden abgeschaltet.

IIO=${IIO:-/sys/bus/iio/devices}
INTERRUPTS=${INTERRUPTS:-/proc/interrupts}
# Adresse des Bausteins, der die Sendedaten holt
DMA=7c420000

find_device() {
	for d in "$IIO"/iio:device*; do
		[ "$(cat "$d/name" 2>/dev/null)" = "$1" ] && echo "$d" && return 0
	done
	return 1
}

# Beim Hochfahren kann der Treiber noch fehlen.
until phy=$(find_device ad9361-phy) && tx=$(find_device cf-ad9361-dds-core-lpc); do sleep 1; done

make_safe() {
	# Beide Schritte unabhängig voneinander; der Pluto+ hat zwei Ausgänge.
	for gain in "$phy"/out_voltage[01]_hardwaregain; do
		[ -e "$gain" ] && echo -89.75 > "$gain"
	done
	echo 1 > "$phy/out_altvoltage1_TX_LO_powerdown"
}

# Fließen Sendedaten? Fehlt der Zähler, muss der offene Puffer genügen.
is_fed() {
	[ "$(cat "$tx/buffer/enable")" = 1 ] || return 1
	blocks=$(grep "$DMA" "$INTERRUPTS" 2>/dev/null)
	[ -z "$blocks" ] && return 0
	[ "$blocks" = "$last" ] && return 1
	last=$blocks
}

idle=0
while true; do
	if [ "$(cat "$phy/out_altvoltage1_TX_LO_powerdown")" != 1 ] && ! is_fed; then
		idle=$((idle + 1))
	else
		idle=0
	fi
	if [ "$idle" -ge 2 ]; then
		make_safe
		logger -t waechter "Sender ohne Daten, abgeschaltet" 2>/dev/null
		idle=0
	fi
	sleep 1
done
