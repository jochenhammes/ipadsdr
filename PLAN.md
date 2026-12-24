# Plan: SDR-App für das iPad (M4) im Stil von SDR++

Stand: 22.12.2026. Grundlage: [arvedviehweger/RTL-SDR-USB-iPadOS](https://github.com/arvedviehweger/RTL-SDR-USB-iPadOS)
(Commit `5cd0b84`, Build 23).

## 1. Kurzfassung

Eine App im Stil von SDR++ für zwei Geräte: **RTL-SDR** (Empfang) und **ADALM-PLUTO**
(Empfang sowie Senden in SSB und NFM). Empfang und Senden sind gebaut und
unter Linux und im Simulator geprüft, aber noch nicht an echten Geräten.

Drei Wege zu den IQ-Daten, alle hinter derselben Schnittstelle:

| | A: rtl_tcp | B: Pluto | C: RTL-SDR direkt |
|---|---|---|---|
| Wie | TCP zu RTLBridge auf dem iPad oder zu einem Rechner | TCP zum Pluto am USB-Anschluss oder im Netz | Treiber von RTLBridge (IOKit) |
| Sonderrecht von Apple | keines | keines | `communicates-with-drivers` |
| Kostenloses Apple-Konto | genügt | genügt | vermutlich nicht |
| Senden | nein | **ja** | nein |
| Unter Linux testbar | ja | ja | nein |
| Rolle | **gebaut** | **gebaut** | wahlfrei, später |

Den USB-Zugriff auf den RTL-SDR löst
[RTLBridge](https://apps.apple.com/us/app/rtlbridge/id6823332375), kostenlos im App Store
([Meldung bei rtl-sdr.com](https://www.rtl-sdr.com/rtlbridge-rtl-sdr-ipad-driver-now-available-on-the-app-store-with-v4l-support/)).
Wir schreiben **keinen eigenen Treiber**: Er bräuchte Apples USB-Freigabe für die Vendor-ID,
und zwei Treiber würden um denselben Stick konkurrieren.

## 2. Voraussetzungen

- iPad mit M-Chip, iPadOS 26 oder neuer (M4 passt).
- Für A und C: RTL-SDR und USB-C-Adapter. Laut RTLBridge am Gerät geprüft: R820T2 und
  teilweise V4L; V4 und E4000 noch nicht.
- Für B: Pluto oder Pluto+, einmalig auf NCM umgestellt (Abschnitt 6.1).
- Zum Senden: Amateurfunklizenz, Abschlusswiderstand, Dämpfungsglieder, passender Tief- oder Bandpass.
- Mac mit Xcode 26 und ein **kostenloses Apple-Konto**. Die App läuft damit auf dem eigenen
  iPad, muss aber alle sieben Tage neu installiert werden. TestFlight und App Store brauchen das
  bezahlte Konto, Weg C vermutlich auch.

## 3. Architektur

```
 IQ-Quelle (Protokoll IQSource)
 ├─ RTLTCPSource     (Sockets)
 ├─ SimulatedSource  (erfundene Sender)
 ├─ PlutoSource      (iiod über Sockets)
 └─ RTLBridgeSource  (IOKit, RTLSDRShared.h; wahlfrei)
        │ I/Q als u8 oder s16
        ▼
 Lese-Thread ──► eigener Puffer
        │
        ├──► FFT ──► Metal: Spektrum + Wasserfall
        │
        └──► VFO: Frequenzverschiebung ► Kanalfilter + Dezimation
                  ► Demodulator ► Squelch / AGC ► Resampler 48 kHz
                  ► Audio-Ringpuffer ► AVAudioSourceNode
```

Der Sendeweg läuft in Gegenrichtung und getrennt davon (Abschnitt 6.4). Nur der Pluto bietet ihn an.

Projektstruktur (siehe [README](README.md)):

```
SDRCore/              Swift-Paket ohne Apple-Abhängigkeiten: DSP, Quellen,
                      Abstimmregeln, App-Modell; Tests laufen unter Linux
App/                  SwiftUI, Metal, AVFoundation
```

Technik: eigene Signalverarbeitung in Swift mit SIMD-Typen statt Accelerate, POSIX-Sockets
statt Network.framework. Beides läuft dadurch auch unter Linux. Gemessen: etwa 7 % eines
Kerns bei 3,2 MS/s (x86-Server).

Die Schnittstelle `IQSource` steht in `SDRCore/Sources/SDRCore/Sources/IQSource.swift`.

## 4. Was wir aus RTL-SDR-USB-iPadOS übernehmen

Bisher keinen Code: Die Signalverarbeitung ist neu geschrieben, damit sie unter Linux testbar
ist. Für den Direktzugriff kommen dazu:

| Datei | Verwendung |
|---|---|
| `RTL-SDR/include/RTLSDRShared.h` | unverändert: der Vertrag mit dem Treiber |
| `RTL-SDR Host/RTLSDRBridge.c/.h` | unverändert: IOKit-Aufrufe und Hotplug |
| `RTL-SDR Host/RTLSDRClient.swift` | Vorlage für `RTLBridgeSource`, ohne Selbsttest |
| `RTL-SDR Host/Radio/RDSDecoder.swift` | möglich für RDS; nutzt Accelerate |

Lizenz ist Apache 2.0: Lizenztext und die passenden Teile der `NOTICE` mitliefern,
Copyright-Köpfe behalten, geänderte Dateien kennzeichnen.

**SDR++ dient nur als Vorbild für die Bedienung.** Der Code steht unter GPL-3.0 und
verträgt sich schlecht mit dem App Store; also keinen Code, keine Grafiken und nicht
den Namen übernehmen. Ein Port ist mir für iPadOS auch nicht bekannt.

## 5. Oberfläche

```
┌──────────────────────────────────────────────────────────────┐
│ ▶  🔊━━━   100.300.000 Hz           SNR ▮▮▮▮▯                │
├──────────────┬───────────────────────────────────────────────┤
│ Quelle       │ Spektrum           ┌─VFO─┐              max ┃ │
│ Radio        │ ──────╱╲───────────│ ╱╲  │─────╱╲──────  min ┃ │
│ Anzeige      │ 99.5      100.0    100.3     101.0     Zoom ┃ │
│ Aufnahme     ├───────────────────────────────────────────────┤
│ Lesezeichen  │ Wasserfall                                    │
│ Bandplan     │                                               │
└──────────────┴───────────────────────────────────────────────┘
```

Bedienung für Touch, Trackpad und Tastatur:

- Frequenzanzeige: jede Ziffer einzeln durch Wischen oder Scrollen ändern, Antippen für Direkteingabe.
- Spektrum: Tippen setzt den VFO, Ziehen verschiebt, Pinch zoomt, Kanten des VFO ändern die Bandbreite.
- VFO bewegt sich innerhalb der aufgenommenen Bandbreite ohne Umstimmen des Tuners; erst am Rand wird neu abgestimmt.
- Seitenleiste mit einklappbaren Abschnitten wie bei SDR++.

Betriebsarten:

| Modus | Bandbreite (Vorgabe) | Empfang | Senden (Pluto) |
|---|---|---|---|
| WFM (Stereo) | 200 kHz | ✅ | – |
| NFM | 12,5 kHz | ✅ | M4/M5 |
| AM, DSB | 10 / 6 kHz | ✅ | – |
| USB / LSB | 2,7 kHz | ✅ | M4/M5 |
| CW | 500 Hz | ✅ | später möglich |
| RAW (IQ) | = VFO | M7 | – |

## 6. ADALM-PLUTO

Der Pluto ist aus Sicht des iPads kein USB-Funkgerät, sondern ein Netzwerkadapter mit einem
Server dahinter. Die App braucht deshalb **weder Treiber noch Sonderrecht noch bezahltes
Konto**. Dieselbe Anbindung gilt für USB, Ethernet (Pluto+) und WLAN.

```
 iPad ── USB-C ──► Pluto: USB-Ethernet (NCM) ──► iiod, TCP 30431 ──► AD9361/AD9363
```

### 6.1 Einmalig am Pluto einrichten (am Rechner)

1. **USB-Netzwerk auf NCM stellen.** Der Auslieferungszustand RNDIS funktioniert auf
   iPadOS nicht. In `config.txt` auf dem Pluto-Laufwerk:

   ```ini
   [SYSTEM]
   usb_ethernet_mode = ncm
   ```

   Speichern, Laufwerk **auswerfen** (nicht abziehen), kurz warten, neu anstecken.
   Die Tezuka-Firmware kennt dieselbe Einstellung.
2. **Adresse prüfen.** Voreinstellung ist `192.168.2.1`. Nutzt der WLAN-Router dasselbe
   Netz (`192.168.2.x`, verbreitet bei Speedport), unter `[NETWORK]` `ipaddr` und
   `ipaddr_host` ändern, etwa auf `192.168.42.1` und `192.168.42.10`.
3. **Frequenzbereich.** Ein unveränderter Pluto reicht von 325 bis 3800 MHz: 70 cm und
   23 cm gehen, **2 m und UKW nicht**. Als AD9364 angemeldet sind es 70 bis 6000 MHz, dann
   allerdings außerhalb der zugesicherten Werte des Chips. Per SSH auf dem Pluto:

   ```sh
   fw_setenv attr_name compatible
   fw_setenv attr_val ad9364
   fw_setenv compatible ad9364
   reboot
   ```

   Kurzwelle geht nur mit Konverter. Pluto+ und Tezuka können schon anders eingestellt sein.

**Probe ohne eine Zeile Code:** Pluto ans iPad, in Safari `http://192.168.2.1` öffnen.
Erscheint die Seite des Pluto, trägt der Weg.

Die App fragt den erlaubten Bereich beim Gerät ab (`frequency_available`) und nimmt ihn
nicht an. In der Verbindungsmaske steht die **IP-Adresse** als Vorgabe; `pluto.local` oder
`plutoplus.local` lieferte in `pluto-tx` zeitweise unerreichbare Adressen.

### 6.2 Anbindung

Ein eigener kleiner iiod-Client in Swift auf dem vorhandenen `Socket`, kein libiio. Das
Textprotokoll umfasst wenige Befehle:

| Befehl | Zweck |
|---|---|
| `VERSION`, `PRINT`, `TIMEOUT` | Verbindung, Geräteliste (XML) |
| `READ` / `WRITE` `<gerät> INPUT\|OUTPUT <kanal> <attribut>` | Einstellungen |
| `OPEN`, `READBUF` / `WRITEBUF`, `CLOSE` | Abtastwerte |

| Gerät im Pluto | Rolle |
|---|---|
| `ad9361-phy` | Frequenz (`altvoltage0` RX, `altvoltage1` TX), Rate, Bandbreite, Verstärkung, Dämpfung |
| `cf-ad9361-lpc` | Empfangsdaten |
| `cf-ad9361-dds-core-lpc` | Sendedaten |

**Vier getrennte Verbindungen:** Empfangsdaten, Sendedaten, Einstellungen des Empfängers und eine
nur für Oszillator und Dämpfung des Senders. Diese darf nie hinter etwas anderem warten,
denn über sie wird abgeschaltet.

- **Abtastrate 3,072 MS/s** für RX und TX gemeinsam: Beide hängen im AD9361 am selben Takt;
  verschiedene Raten waren schon in `pluto-tx` ein ungelöstes Problem. 3,072 MS/s ist
  64 × 48 kHz und liegt über der Grenze von 2,083 MS/s, ab der es ohne Zusatzfilter geht.
- Über USB sind dauerhaft knapp 5 MS/s realistisch (`pluto-tx` maß 4,7–4,9 über das Netz).
- **Raten unter 2,083 MS/s** (384, 768 und 1152 kS/s) entstehen mit den ×8-Filtern in der Logik des Pluto: Der Chip
  läuft achtmal so schnell, `cf-ad9361-lpc` und `cf-ad9361-dds-core-lpc` teilen durch 8. Am Gerät noch offen: ob
  der Sendepegel mit Filter derselbe ist und wie weit die Spiegel bei Vielfachen der kleinen Rate gedämpft sind.
- Empfang: 12 Bit rechtsbündig in 16 Bit. Senden: linksbündig, die unteren 4 Bit entfallen.
  Verwechselt man das, ist das Signal um 24 dB falsch.
- Verstärkung von Hand 0–73 dB oder AGC des Chips (`slow_attack`).

**Pluto im Netz.** Gleiche Verbindungen, aber jede Antwort kostet einen Umlauf, und WLAN stockt:

| | USB | Netz |
|---|---|---|
| Abtastrate (Vorgabe) | 3,072 MS/s | 768 kS/s |
| Empfang: Puffer im Pluto, je Anfrage | 4 × 20 ms, 1 | 16 × 20 ms, 5 |
| Vorrat vor der Wiedergabe | 150 ms | 400 ms |
| Senden: Schlange im Pluto | 6 × 10 ms | 6 × 60 ms |

- Ein Name wird nur beim Verbinden aufgelöst. Danach gilt die Adresse, die geantwortet hat; das Abschalten
  hängt also nicht an mDNS. Führt ein Name auf mehrere Adressen, bekommt jede ihren Teil der Zeit.
- Der Pluto meldet nicht, wenn er Empfangsdaten wegwirft. Die App vergleicht die Menge mit der Uhr
  (8 s) und warnt unter 95 %. Beim Senden zählt sie Blöcke, die zu spät kamen.
- Gegen die Simulation geprüft mit 15 ms je Umlauf, mit Hängern von 180 ms und mit zu wenig Durchsatz.

### 6.3 Umbauten am vorhandenen Code ✅

| Vorher | Jetzt |
|---|---|
| `IQSink` liefert immer `u8` | Datenformat dazu: `u8` oder `s16` mit Vollausschlag |
| Feste RTL-Raten in `DeviceSettings` | Fähigkeiten je Gerät: Bereich, Raten, Verstärkung, Extras, `transmitPort` |
| `SourceKind` = Simulation, rtl_tcp | plus `pluto` mit eigenen gemerkten Einstellungen |
| `SDRSimulation` = rtl_tcp-Server | plus **simulierter Pluto** (iiod), der aufzeichnet, was in die Antenne ginge |

### 6.4 Senden: Signalweg

SSB (USB/LSB) und NFM. Reihenfolge und Startwerte stammen aus `pluto-tx`, wo sie offline
gemessen und auf Sendung gehört wurden:

```
Mikrofon 48 kHz
  ► Bandpass 300–2700 Hz (SSB) / 300–3000 Hz (NFM)
  ► Rauschtor ► AGC (höchstens ×4) ► Kompressor 4:1 ab −18 dB ► Mikrofonregler
  ► weicher Begrenzer 20:1 ab −3 dB ► harter Begrenzer ±1
        │
        ├─ SSB: +12 dB ► komplexer Bandpass bei 48 kHz (nur USB oder LSB) ► Spitzenbegrenzer
        │
        └─ NFM: +12 dB ► Preemphasis 750 µs ► Begrenzer 0,75 ► Tiefpass 3 kHz ► Spitzenbegrenzer
                ► + CTCSS/DCS (12 % des Hubs) ► FM, Hub ±2,5 oder ±5 kHz
        │
        ▼
  Hochsetzen ×64 auf 3,072 MS/s ► Sendetor ► s16 ► WRITEBUF
```

- **Seitenbandfilter bei 48 kHz, nicht bei der Senderate:** sonst entstehen beide Seitenbänder.
  Statt Hilbert-Filter wie in `pluto-tx` ein komplexer Bandpass: Er entfernt zugleich, was der Begrenzer
  neben dem Kanal erzeugt.
- **Spitzenbegrenzer mit Vorausschau** (neu): So bleibt der Hub sicher unter dem Sollwert, ohne hart zu kappen.
- **Sendetor ganz am Ende:** FM aus Stille ist ein voller Träger. Nur das Mikrofon stumm zu schalten reicht nicht.
- **Digital nahe Vollausschlag, Leistung über die Dämpfung** (0 bis −89,75 dB).
- Relaisbetrieb: Ablage −600 kHz (2 m) und −7,6 MHz (70 cm), CTCSS/DCS, 1750-Hz-Rufton.
- Mikrofon und Pluto haben verschiedene Takte. Bei 50 ppm sind das in 3 Minuten 9 ms, das fängt
  ein Puffer von etwa 60 ms ab.

**Offener Punkt bei SSB: Seitenband-Unterdrückung.** `pluto-tx` unterdrückt das falsche
Seitenband rechnerisch um mehr als 60 dB, auf Sendung kamen in einem Versuch nur etwa **13 dB** an.
Die Ursache ist nicht geklärt, vermutet wird der analoge Teil des Chips. Der Treiber gleicht ihn nach einem
Frequenzwechsel erst bei Sprüngen über 100 MHz neu ab. Vorgehen:

1. Nach dem Abstimmen gezielt abgleichen (`calib_mode` = `tx_quad`), nie während einer
   Sendung. Dabei kann kurz ein Messton austreten; das erst am Abschlusswiderstand prüfen.
2. Per Kabel mit einem zweiten Empfänger messen, bei mehreren `rf_bandwidth`.
3. Reicht das nicht: Amplituden- und Phasenfehler digital vorab ausgleichen.

**SSB geht erst auf die Antenne, wenn Restträger und falsches Seitenband mindestens 40 dB
unter dem Nutzsignal liegen** (mein Vorschlag für die Grenze).

### 6.5 Senden: Sicherheit

Grundsatz aus `pluto-tx`: Das Schließen des Datenstroms schaltet den Sender **nicht** ab, und
Dämpfung allein lässt Reste des Trägers durch. Sicher ist nur **Dämpfung −89,75 dB und
Sende-Oszillator aus** (`powerdown = 1`).

`Transmitter` ist die einzige Stelle, die den Sender einschaltet; `PlutoTransmitter` hat dafür die
eigene Verbindung. Ein Thread sendet, ein zweiter überwacht ihn:

| | Reihenfolge |
|---|---|
| Verbinden | **zuerst sicherer Zustand**, dann alles andere |
| PTT drücken | prüfen ► abschalten ► Daten (Stille) laufen ► Oszillator an, abgleichen, zurücklesen ► Dämpfung auf Sollwert ► Tor weich auf |
| PTT loslassen | Tor weich zu ► warten, bis alles gesendet ist ► Dämpfung −89,75 ► Oszillator aus ► zurücklesen |
| Fehler, NOT-AUS | Dämpfung und Oszillator, jeder Schritt unabhängig vom anderen, wiederholbar |

Abgeschaltet wird bei:

- PTT los, NOT-AUS, Sendezeit abgelaufen (Vorgabe 3 min)
- App verlassen, Bildschirm gesperrt, Anruf, Mikrofon oder Tonweg gewechselt
- Datenstrom stockt, Steuerung antwortet nicht, Frequenz außerhalb des Bandes

Weitere Regeln:

- **Freischalten:** Senden ist ab Werk aus. Es verlangt Rufzeichen und Bestätigung der Lizenz.
- **Nur in Amateurbändern**, das ganze Signal samt Bandbreite muss hineinpassen. Anders als in
  `pluto-tx` ist das eine Sperre, keine Warnung. Start mit 2 m, 70 cm und 23 cm; weitere Bänder erst nach
  Abgleich mit der AFuV.
- **Leistungsgrenze −20 dB** wie in `pluto-tx`, mehr nur nach eigenem Entsperren.
- Alle 500 ms wird das Gerät **zurückgelesen**. Steht es anders als verlangt, wird abgeschaltet.
- Lässt sich das Abschalten nicht bestätigen, sagt die App das bildschirmfüllend und versucht es weiter.
- Jeder Tastendruck ist ein eigener Vorgang. Ein verspäteter Schritt eines alten kann nichts mehr einschalten.
- „Senden aktiv" wird nie gespeichert.

**Restrisiko:** Stürzt die App beim Senden ab, kann sie nicht mehr abschalten. Der Oszillator
bliebe an. Beim Abziehen des USB-Kabels verliert der Pluto den Strom, mit eigenem Netzteil oder
im Netzwerk nicht. Gegenmittel ist der **Wächter auf dem Pluto**
([`Pluto/waechter.sh`](Pluto/waechter.sh), Anleitung darin): Läuft der Oszillator etwa zwei Sekunden
ohne dass Blöcke hinausgehen, schaltet er in den sicheren Zustand. Der offene Sendepuffer allein sagt nichts:
Verschwindet das Netz, hält `iiod` ihn bis zu 70 Sekunden offen (Keepalive 10 s + 6 × 10 s). Der Wächter zählt
deshalb die Unterbrechungen des Sende-DMA (`7c420000`) in `/proc/interrupts`. Vor Betrieb mit Endstufe Pflicht. Er ist an
einem nachgebauten Geräteverzeichnis geprüft, am Pluto noch nicht.

### 6.6 Senden: Oberfläche

Abschnitt „Senden" in der Seitenleiste: Rufzeichen, Zulassung, **Sendebereit**, Leistung, Hub,
Unterton, Relaisablage, Mikrofon, Höchstdauer. Erst mit „Sendebereit" läuft das Mikrofon, und unter
dem Wasserfall erscheint die Sendeleiste:

```
┌───────────────────────────────────────────────────────────────┐
│ [NOT-AUS]  SENDET              12 / 180 s   [1750]  [ Senden ] │  halten, wahlweise einrastend
│            ▮▮▮▮▮▯▯▯  145,5 MHz · NFM · −40 dB                  │  Esc oder ⌘. = NOT-AUS
└───────────────────────────────────────────────────────────────┘
```

Beim Senden: roter Rahmen, Empfang stumm, Abstimmung gesperrt, das Spektrum zeigt das eigene Signal.
Mit angeschlossener Tastatur ist die Leertaste die Sendetaste; in Textfeldern bleibt sie ein Leerzeichen.

Halbduplex: Beim Senden pausiert der Empfang. Betriebsart und Frequenz kommen vom VFO. Eine
Erinnerung an das Rufzeichen erscheint spätestens alle zehn Minuten.

### 6.7 Frequenzgenauigkeit

Der Oszillator eines Standard-Pluto darf um ±25 ppm abweichen, auf 70 cm rund ±11 kHz. Für NFM ist das
grenzwertig, für SSB unbrauchbar. Deshalb **kein SSB-Senden ohne Abgleich**: Ein bekanntes Signal (Bake,
Relais) im Wasserfall antippen, Sollfrequenz eingeben, die App rechnet die ppm. Vorzeichen:
positiv heißt, der Oszillator schwingt zu schnell; **beim Empfang erscheint dann alles zu tief**. Das Beispiel
in `freq_correction.py` von `pluto-tx` nennt es umgekehrt (die Formel dort stimmt). Derselbe Wert gilt für RX und TX.

### 6.8 Was aus `pluto-tx` kommt

[jochenhammes/pluto-tx](https://github.com/jochenhammes/pluto-tx) (Stand `1c21042`) ist Python auf
GNU Radio und läuft so nicht auf dem iPad. Übernommen werden **Verfahren, Zahlenwerte und
Prüfungen**, neu geschrieben in Swift:

| Datei in `pluto-tx` | Verwendung |
|---|---|
| `pluto_tx/safety.py`, `devices/pluto.py` | Vorlage für `Transmitter` und `PlutoTransmitter`: sicherer Zustand, Reihenfolge, Rücklesen |
| `pluto_tx/dynamics.py` | Kompressor und Begrenzer, fast 1:1 übertragbar |
| `pluto_tx/emphasis.py`, `freq_correction.py` | reine Formeln, 1:1 |
| `pluto_tx/dcs.py`, CTCSS-Tabelle in `config.py` | Codes, Golay-Wort, nahtlose Schleife |
| `pluto_tx/flowgraph.py` | Reihenfolge der Kette, AGC- und Filterwerte |
| `config.py`: `DE_AMATEUR_BANDS_HZ` | Grundlage der Bandsperre |
| `tests/test_fm_voice.py`, `test_tx_subtone_lsb.py`, `test_freq_correction.py` | dieselben Prüfungen in Swift |
| `backlog/DEVELOPMENT_HISTORY.md` | Fehler, die wir nicht wiederholen |

Nicht übernommen: GNU-Radio-Blöcke, gr-iio, Oberfläche, Digimodes. FT8, JS8, APRS, M17 und
andere wären später möglich, dann mit eigener Lizenzprüfung.

**Lizenz:** `pluto-tx` steht unter GPLv3. Die Teile in der Tabelle hat ihr Urheber für dieses Repo unter
Apache 2.0 freigegeben (siehe [`NOTICE`](NOTICE)). `js8_tables.py` stammt aus JS8Call und bleibt GPL.

## 7. Meilensteine

Jeder Schritt endet mit etwas, das man ausprobieren kann.

**M0 – Probelauf (ohne Code)**
Pluto auf NCM stellen und am iPad in Safari öffnen (Abschnitt 6.1). RTLBridge installieren,
Treiber aktivieren, Diagnose ausführen.
*Fertig, wenn:* die Pluto-Seite erscheint und der Verbindungstest von RTLBridge grün ist.

**M1 – Gerüst und Spektrum** ✅ (am Gerät noch offen)
Projekt, rtl_tcp-Client, simulierte Sender, FFT, Metal-Spektrum und -Wasserfall, Oberfläche.

**M2 – Hören** ✅ (am Gerät noch offen)
WFM mit Stereo, NFM, AM, DSB, USB, LSB, CW; Rauschsperre, AGC, Verstärkung, ppm, Bias-T,
Direct Sampling, Lesezeichen, Bandplan, gespeicherte Einstellungen.
*Fertig, wenn:* ein echter Sender auf dem iPad zehn Minuten ohne Aussetzer spielt.

**M3 – Pluto empfangen** ✅ (am Gerät noch offen)
iiod-Client, simulierter Pluto, `PlutoSource`, Geräte-Fähigkeiten, Frequenzabgleich,
`sdrtool receive --pluto`. **Schon beim Verbinden wird der Sender abgeschaltet.** Der simulierte
Pluto ist mit den echten Programmen von libiio 0.25 gegengeprüft.
*Fertig, wenn:* `sdrtool` am echten Pluto unter Linux zehn Minuten lückenlos empfängt.

**M4 – Sendekette** ✅ (ohne HF)
Tonaufbereitung, SSB, NFM, CTCSS/DCS, 1750 Hz, Ablaufsteuerung, Bandsperre, Oberfläche, Wächter.
Die Prüfungen aus Abschnitt 9 bestehen gegen den simulierten Pluto. **Noch nie an echter Hardware gelaufen.**

**M5 – Senden am Gerät**, streng in dieser Reihenfolge:
1. `sdrtool safe` und `sdrtool transmit` am Pluto mit Abschlusswiderstand: Einschalten, Abschalten,
   Kabel ziehen, Restträger.
2. Wächter auf dem Pluto; App beim Senden abschießen und Verbindung trennen.
3. Per Kabel und Dämpfungsglied auf den zweiten Empfänger: Hub, Bandbreite, Seitenband, Oberwellen.
4. Oberfläche und Mikrofon auf dem iPad, wieder am Abschlusswiderstand.
5. NFM mit kleiner Leistung an der Antenne; SSB erst nach bestandener Messung (Abschnitt 6.4).

*Fertig, wenn:* eine Verbindung in NFM und eine in SSB geklappt hat.

**M5a – Digitale Sprache empfangen** (umgesetzt, am echten Funk noch nicht geprüft)
M17 und RADE V1, siehe Abschnitt 12.
*Fertig, wenn:* beide Arten von einem fremden Sender zu verstehen sind.

**M6 – Komfort**
RDS (umgesetzt, gegen `redsea` und dessen Aufnahme eines echten Senders geprüft), feinere Auflösung beim starken Vergrößern (Zoom-FFT).

**M7 – Aufnahme und Hintergrund**
Ton- und IQ-Aufnahme in die Dateien-App und Wiedergabe sind umgesetzt. Offen: Empfang im Hintergrund prüfen,
Sperrbildschirm-Steuerung. Gesendet wird im Hintergrund nie.

**M8 – Feinschliff**
Leistung und Akku messen. TestFlight oder App Store nur mit bezahltem Konto.

**Wahlfrei – RTL-SDR direkt**
`RTLBridgeSource` mit An- und Abstecken. Der Nutzen ist klein: RTLBridge muss dann nur nicht mehr geöffnet sein.

Später möglich: CW-Senden, Rauschunterdrückung, Scanner, Digimodes.

## 8. Technische Fallstricke

- **Ein Ringpuffer, ein Leser.** Im Direktmodus dürfen Radio und Server von RTLBridge
  nicht gleichzeitig laufen. Die App muss das erkennen und melden.
- **Ringpuffer fasst nur ca. 0,5 s** bei 2,048 MS/s. Lese-Thread kopiert nur; DSP läuft woanders.
- Zähler im C-Teil mit `__atomic_load_n(..., __ATOMIC_ACQUIRE)` lesen (wie in der
  Integrationsanleitung) und nach dem Kopieren prüfen, ob der Treiber überholt hat.
- **Audio bei Weg A:** die App muss ihre Audiositzung mit `.mixWithOthers` öffnen.
  Sonst unterbricht sie vermutlich die stille Wiedergabe, mit der RTLBridge im
  Hintergrund am Leben bleibt. In M2 am Gerät prüfen.
- **Abtastraten:** 225.001–300.000 oder 900.001–3.200.000 S/s; über 2,4 MS/s drohen Verluste.
- Tuner-Bandbreite und IF-Gain wirken derzeit nicht.
- Die ppm-Korrektur auf den bereits gesetzten Wert liefert einen Fehler; ignorieren.
- **DC-Spitze** in der Mitte: DC-Blocker und VFO beim Abstimmen neben die Mitte legen.
- Audio-Callback ohne Speicheranforderungen und Locks.
- Wasserfall: dB-Werte in eine Textur schreiben, Farben erst im Shader zuordnen und je
  Zeile die Mittenfrequenz merken. So wirken Regler und Umstimmen auch auf die Historie.
- rtl_tcp: 12 Byte Kopf (`RTL0`, Tunertyp, Anzahl Gains), Befehle 5 Byte (Kommando + 32 Bit
  Big Endian). RTLBridge bedient nur einen Client.
- Für Server im Netz und den Pluto braucht die App `NSLocalNetworkUsageDescription`,
  zum Senden `NSMicrophoneUsageDescription`.
- **Pluto-Kette:** iiod erwartet Zeilenende `\r\n`; Daten kommen in Blöcken mit eigener
  Längenzeile, die Kanalmaske nur vor dem ersten.
- **Zwei Programme am Pluto:** Läuft `pluto-tx` oder Web-TRX gleichzeitig, verstellen sie sich
  gegenseitig Rate und Frequenz. Weichen zurückgelesene Werte ab, meldet die App das und sendet nicht.
- **Stromversorgung:** Der Pluto braucht mehr Strom als ein RTL-Stick. Ob das iPad ihn dauerhaft
  auch beim Senden versorgt, in M5 messen; sonst Hub mit Netzteil.
- **Oberwellen und Nebenaussendungen:** Der Pluto hat keine Ausgangsfilter. An Antenne oder Endstufe
  nur mit Tief- oder Bandpass für das Band.
- **Kabelverbindung TX → RX** nur mit Dämpfungsglied, sonst droht Übersteuerung oder Schaden.

## 9. Testen

- DSP-Unit-Tests mit synthetischen Signalen (bekannter Träger, FM/AM mit 1-kHz-Ton):
  Frequenz, Pegel, Klirrfaktor, Spiegelunterdrückung.
- **Senden, unter Linux gegen den simulierten Pluto:** jeder Test sendet durch die ganze Kette und
  wertet aus, was am simulierten Antennenanschluss ankommt.

  | Prüfung | Soll |
  |---|---|
  | Falsches Seitenband (300–2700 Hz) und Restträger, digital | ≤ −60 dB |
  | NFM-Hub bei lauter Sprache | nie mehr als 3 % über dem Sollhub |
  | Ton nach Pre- und Deemphasis | im Sprachband gerade |
  | CTCSS-Ton | 12 % des Hubs, richtige Frequenz |
  | PTT los, NOT-AUS, Zeitablauf | Oszillator aus, Dämpfung −89,75 dB |
  | Verbindung reißt in jedem einzelnen Schritt ab | kein Zustand „Oszillator an" nach Neuverbindung |
  | Frequenz am Bandrand, Signal ragt hinaus | Sender bleibt aus |
  | Neustart der App | Sender bleibt aus |

- **Am echten Pluto unter Linux** mit `sdrtool`, bevor Mac und iPad nötig sind; Gegenprobe mit
  `pluto-advanced-rx` als unabhängigem Empfänger.
- Aufgezeichnete IQ-Dateien als Regressionstests.
- GitHub Actions mit macOS-Runner: Pakete testen und App ohne Signierung bauen.
- Am Gerät: Abstecken im Betrieb, `dropCount`, Hintergrund, Kopfhörerwechsel, Dauerlauf.

## 10. Offene Fragen

1. Pluto oder Pluto+, welche Firmware, schon auf 70–6000 MHz umgestellt?
2. Welche Bänder zuerst, und kommt eine Endstufe dahinter? Dann ist der Wächter Pflicht.
3. Womit lässt sich messen (Spektrumanalysator, zweiter Empfänger, Dämpfungsglieder)?
4. Welcher RTL-Stick (V3, V4, generisch)?

Geklärt: Mac mit Apple-Chip und iPad sind da, ein bezahltes Entwicklerkonto nicht. Lizenz ist
Apache 2.0.

## 11. Quellen zum Pluto

- [Analog Devices: Pluto anpassen](https://github.com/analogdevicesinc/documentation/blob/main/docs/tools/pluto/users/customizing.rst)
  (NCM, Adressen, Frequenzbereich) und
  [Senden](https://github.com/analogdevicesinc/documentation/blob/main/docs/tools/pluto/users/transmit.rst)
- [libiio 0.25](https://github.com/analogdevicesinc/libiio/tree/v0.25) (Protokoll von iiod) und der
  [Linux-Treiber `ad9361.c`](https://github.com/analogdevicesinc/linux/blob/main/drivers/iio/adc/ad9361.c)
- [Tezuka-Firmware](https://github.com/F5OEO/tezuka_fw)
- [AFuV](https://www.gesetze-im-internet.de/afuv_2005/): Rufzeichen (§ 11), Nebenaussendungen (§ 16),
  Bänder und Leistungen (Anlage 1). Vor M5 im Original nachlesen; ich konnte die Seite von hier nicht öffnen.

## 12. Digitale Sprache empfangen: M17 und RADE

Vorbild ist der Empfänger von `pluto-tx` (`pluto_advanced_rx`): **M17** für UKW, **RADE V1** für Kurzwelle.
Gesendet wird in beiden Arten vorerst nicht.

### 12.1 Was sich nicht übernehmen lässt

`pluto-tx` verbindet fertige Bausteine von GNU Radio. Am iPad gibt es die nicht, und zwei Lizenzen passen nicht:

| Baustein | Lizenz | Weg in dieser App |
|---|---|---|
| `gr-m17`, `libm17` | GPL | **Nicht übernommen.** Eigener Empfänger in Swift nach der M17-Spezifikation; `libm17` dient nur am Rechner als Gegenprobe |
| Codec2 (Sprache in M17) | LGPL 2.1 | Unveränderte C-Quellen als eigenes, austauschbares Modul `CCodec2` |
| `rade_c` (RADE V1) | BSD 2 | C-Quellen des Empfängers im Modul `CRADE` |
| Opus/FARGAN (Sprache in RADE) | BSD 3 | Nur die nötigen C-Quellen, ebenfalls in `CRADE`; `pluto-tx` startet dafür ein eigenes Programm, das verbietet iPadOS |

Die LGPL verlangt, dass jeder die App mit einem veränderten Codec2 neu bauen kann. Mit offenem Quelltext ist das
erfüllt. Vor einer Veröffentlichung im App Store muss man das neu bewerten.

### 12.2 M17

Die Kette folgt `pluto-tx`: FM-Demodulator → Gleichanteil → RRC-Filter → Symboltakt → Rahmen → Codec2.

1. Kanalfilter 10 kHz, Diskriminator, 48 kS/s (10 Werte je Symbol), RRC-Filter mit α = 0,5.
2. Rahmenanfang aus dem Synchronwort. Die normierte Korrelation liefert zugleich Takt, Hub und Frequenzablage;
   ein eigener Regelkreis entfällt.
3. Weiche Entscheidung, Zufallsfolge und Verschachtelung zurück, Viterbi (K = 5), Golay (24,12), CRC.
4. Rufzeichen, Ziel, CAN, Text und Position aus dem ersten Rahmen; wer später einschaltet, bekommt sie nach
   sechs Rahmen (240 ms) aus dem LICH.
5. Sprache mit 3200 und 1600 bit/s. Verschlüsseltes bleibt stumm und wird als solches angezeigt.
6. Paketmodus: Kurznachrichten (SMS) mit Absender.

### 12.3 RADE

1. Wie SSB abstimmen, dann komplex auf 8 kS/s. Der Empfänger selbst (Suche, OFDM, neuronales Netz) ist `rade_c`.
2. Er liefert Sprachmerkmale, FARGAN macht daraus Sprache mit 16 kS/s.
3. Zwei Betriebsarten: **RADE-U** (oberes Seitenband, ab 10 MHz üblich) und **RADE-L** (unteres, darunter).
   `pluto-tx` kennt nur das obere.
4. Die Suche reicht nur ± 50 Hz weit. Die App zeigt die gemessene Ablage an und zieht auf Tastendruck nach.
5. Die Gewichte des Netzes liegen als C-Quelltext vor. Ohne die Daten zur Fehlersuche schrumpfen sie auf ein Viertel.

### 12.4 Gemeinsames

- **Gleichmäßiger Ton:** Beide Decoder liefern Sprache in Stücken (40 und 120 ms) und in den Pausen nichts.
  Ein Zwischenspeicher macht daraus einen lückenlosen Strom.
- **Anzeige:** Rufzeichen, Ziel, Text und Gleichlauf unter den Betriebsarten; bei RADE Rauschabstand und Ablage.
- **Simulation:** je ein Sender für M17 und RADE mit künstlicher Stimme, damit alles ohne Funkgerät prüfbar ist.
- **Prüfung:** Rahmen Bit für Bit gegen `libm17`, RADE gegen die Programme von `rade_c`; mit Rauschen, Ablage und
  Taktfehler; alles auf Linux.

**Ergebnis der Prüfung**

| | |
|---|---|
| M17-Rahmen | Symbol für Symbol gleich mit `libm17`, Sprache und Kurznachricht |
| M17 bei Rauschen | verständlich bis etwa 6 dB Rauschabstand in 9 kHz |
| RADE | 5 Minuten echte Kurzwellenaufnahme aus `rade_c`: dieselben 2616 Rahmen wie das Original |
| Rechenzeit RADE | rund 5 ms je 120 ms Signal am Linux-Rechner |

### 12.5 Bewusst nicht dabei

Senden in M17 und RADE, RADE V2, das Rufzeichen am Ende einer RADE-Sendung (auch `pluto-tx` liest es nicht aus),
Entschlüsselung, FreeDV 2020.
