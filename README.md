# iPadSDR

SDR-App für iPads mit M-Chip, in der Bedienung an SDR++ angelehnt:
Spektrum, Wasserfall, verschiebbarer Kanal, WFM (Stereo), NFM, AM, DSB, USB, LSB
und CW, dazu RDS und digitale Sprache in M17 und RADE; mit dem ADALM-PLUTO auch Senden in SSB und NFM. Der Name ist ein Arbeitstitel. Fahrplan: [PLAN.md](PLAN.md).

| Quelle | |
|---|---|
| **ADALM-PLUTO** | direkt am USB-C-Anschluss (USB-Modus NCM, [PLAN.md 6.1](PLAN.md#61-einmalig-am-pluto-einrichten-am-rechner)) oder unter IP-Adresse oder Hostname [im Netz](#pluto-im-netz) |
| **rtl_tcp** | [RTLBridge](https://github.com/arvedviehweger/RTL-SDR-USB-iPadOS) auf demselben iPad oder ein Rechner im Netz |
| **Datei** | IQ-Aufnahmen (WAV) aus dieser App und aus anderen SDR-Programmen |
| **Simulation** | erfundene Sender und ein Übungssender, ohne Hardware |

> **Stand:** Alles ist gegen Simulationen geprüft, nichts bisher an echten Geräten.

## Digitale Sprache

| Betriebsart | wo üblich | Anzeige |
|---|---|---|
| **M17** | 2 m und 70 cm, z. B. 433,475 MHz | Rufzeichen, Ziel, Text, Standort, Kurznachrichten |
| **RADE-U**, **RADE-L** (FreeDV RADE V1) | Kurzwelle, z. B. 14,236 MHz im oberen, unter 10 MHz im unteren Seitenband | Rauschabstand, Frequenzablage |

Nur Empfang. RADE sucht den Sender bis 50 Hz neben der eingestellten Frequenz; „Nachziehen“ gleicht den Rest aus.
Verschlüsseltes M17 bleibt stumm. In der Simulation senden 433,475 MHz, 433,45 MHz (Nachricht), 14,236 und 7,177 MHz.

## Pluto im Netz

Quelle `Pluto` → *Gerät* → *Pluto im Netz …*, dann IP-Adresse oder Hostname eintragen. *Verbindung prüfen*
zeigt Modell, Firmware und Antwortzeit und verstellt nichts. Mehrere Plutos sind möglich; jeder behält
Frequenz, Verstärkung und Abgleich für sich.

- Empfang und Senden gehen wie am Kabel, das Gesprochene geht etwa 0,4 s später hinaus. NOT-AUS wirkt sofort.
- Vorgabe sind 768 kS/s (3 MB/s). Meldet die App, dass die Verbindung nicht nachkommt, hilft eine kleinere
  Abtastrate, bei gutem Netz geht auch mehr.
- **Vor dem Senden den [Wächter](Pluto/waechter.sh) einrichten.** Reißt das Netz während einer Sendung ab, kann
  die App nicht mehr abschalten; der Wächter tut es nach etwa zwei Sekunden.
- Der Pluto kennt kein Kennwort. Gib Port 30431 nie ins Internet frei, sondern geh von unterwegs über ein VPN.

## Aufnahmen

Unter „Aufnahmen“ zeichnet die App den ganzen Empfangsbereich (IQ) oder den Ton als WAV auf. IQ-Aufnahmen spielt sie
wie ein Gerät wieder ab, samt Abstimmen und Betriebsart. Die Dateien liegen in der Dateien-App unter
*Auf meinem iPad → iPadSDR*. Eine Datei fasst höchstens 4 GB, das sind bei 2,048 MS/s vom RTL-SDR etwa 17 Minuten.

## Senden

Nur mit Amateurfunkzulassung, und nur auf 2 m, 70 cm und 23 cm; außerhalb sperrt die App.
Der Sender ist beim Verbinden, beim Loslassen der Taste, bei jedem Fehler und beim Verlassen der App
aus, jeweils beim Gerät nachgelesen. Nach einem **Absturz der App** beim Senden kann sie das
nicht mehr, ebenso wenig, wenn das Netz abreißt: Dafür gibt es den Wächter [`Pluto/waechter.sh`](Pluto/waechter.sh), der auf dem Pluto läuft.

Der Pluto hat keine Filter am Ausgang und sendet Oberwellen. Die ersten Versuche gehören an einen
Abschlusswiderstand, die Reihenfolge steht in [PLAN.md](PLAN.md#7-meilensteine) unter M5.

## Aufbau

| Ordner | Inhalt | läuft auf |
|---|---|---|
| `SDRCore/Sources/SDRCore` | Signalverarbeitung, Geräte, Sendekette, Abstimmregeln, App-Modell | Linux, macOS, iPadOS |
| `SDRCore/Sources/CCodec2`, `CRADE` | fremder C-Code für die Sprache in M17 und RADE, Herkunft jeweils in `HERKUNFT.md` | überall |
| `SDRCore/Sources/SDRSimulation` | simulierter rtl_tcp-Server und simulierter Pluto | Linux, macOS |
| `SDRCore/Sources/sdrtool` | Kommandozeilenwerkzeug | Linux, macOS |
| `App` | SwiftUI-Oberfläche, Metal-Grafik, Ton und Mikrofon | iPadOS 26 |
| `Pluto` | Wächter, der auf dem Pluto selbst läuft | Pluto |
| `AppUITests` | Bedienung der App im Simulator | Xcode |

Alles, was nicht Bildschirm oder Lautsprecher ist, liegt in `SDRCore` und wird
unter Linux getestet. Pakete werden keine nachgeladen.

## Unter Linux

Swift 6.2 oder neuer genügt.

```sh
cd SDRCore
swift test --no-parallel

# Empfang mit echtem Stick an diesem Rechner (rtl_tcp starten) oder simuliert:
swift run sdrtool serve &
swift run sdrtool receive --frequency 100,3 --mode wfm --seconds 10 --wav ton.wav --png wasserfall.png
```

Mit einem Pluto, echt oder simuliert (`sdrtool serve --pluto`, dann `127.0.0.1`):

```sh
swift run sdrtool safe --pluto 192.168.2.1                # Sender aus und nachlesen
swift run sdrtool receive --pluto 192.168.2.1 --frequency 433,5 --mode nfm --seconds 600
swift run sdrtool check --pluto plutoplus.local           # im Netz: wer antwortet, wie schnell?
swift run sdrtool receive --pluto plutoplus.local --network --frequency 433,5 --mode nfm --seconds 60
# Sendet einen Ton! Zuerst in einen Abschlusswiderstand.
swift run sdrtool transmit --pluto 192.168.2.1 --frequency 433,5 --callsign … --seconds 5 --really-transmit
```

Aufnehmen und auswerten geht auch hier:

```sh
swift run sdrtool receive --frequency 100,3 --seconds 60 --record aufnahme.wav
swift run sdrtool receive --file aufnahme.wav --frequency 101,5 --seconds 60 --wav ton.wav
```

`sdrtool serve --lan` stellt die Simulation auch dem iPad im selben Netz bereit, `sdrtool serve --pluto --lan`
einen simulierten Pluto.

## CI

Jeder Push testet den Kern unter Linux, baut die App in Xcode 26 und bedient sie im
iPad-Simulator. Die Bildschirmfotos hängen als `fotos-…` am Lauf.

## Auf dem iPad

1. `iPadSDR.xcodeproj` in Xcode 26 öffnen. Fehlt dort die Metal-Toolchain, lädt sie
   `xcodebuild -downloadComponent MetalToolchain`.
2. Unter *Signing & Capabilities* für das Ziel `iPadSDR` das eigene Team wählen und bei
   Bedarf die Bundle-ID ändern. Sonderrechte braucht die App nicht, ein kostenloses Apple-Konto genügt.
3. iPad wählen und starten.
4. In RTLBridge unter *Network* den Server einschalten, dann in iPadSDR als Quelle
   `rtl_tcp` mit `127.0.0.1` und Port `1234` wählen.
   Oder den Pluto anstecken und die Quelle `Pluto` wählen.

## Lizenz

[Apache License 2.0](LICENSE). Teile der Sendekette stammen aus
[pluto-tx](https://github.com/jochenhammes/pluto-tx), von dessen Urheber dafür freigegeben.
Codec 2 steht unter der LGPL 2.1, `rade_c` und Opus unter BSD-Lizenzen; Einzelheiten in [NOTICE](NOTICE).
