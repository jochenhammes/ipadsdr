# Plan: SDR-Empfänger-App für das iPad (M4) im Stil von SDR++

Stand: 21.12.2026. Grundlage: [arvedviehweger/RTL-SDR-USB-iPadOS](https://github.com/arvedviehweger/RTL-SDR-USB-iPadOS)
(Commit `5cd0b84`, Build 23).

## 1. Kurzfassung

Der schwierigste Teil, USB-Zugriff auf den RTL-SDR unter iPadOS, ist gelöst:
das Projekt liefert einen DriverKit-Treiber, der als App **RTLBridge** kostenlos
[im App Store](https://apps.apple.com/us/app/rtlbridge/id6823332375) ist
([Meldung bei rtl-sdr.com](https://www.rtl-sdr.com/rtlbridge-rtl-sdr-ipad-driver-now-available-on-the-app-store-with-v4l-support/)).
Wir schreiben **keinen eigenen Treiber**, sondern eine Empfänger-App, die ihn nutzt.

Zwei Wege zu den IQ-Daten, beide hinter derselben Schnittstelle:

| | A: rtl_tcp | B: direkt am Treiber |
|---|---|---|
| Wie | TCP zu `127.0.0.1:1234` (RTLBridge) oder zu einem PC/Raspberry Pi | IOKit User Client + Shared-Memory-Ringpuffer |
| Sonderrecht von Apple | keines | `communicates-with-drivers` |
| RTLBridge muss | laufen, Server an | nur installiert und Treiber aktiviert sein |
| Simulator | ja (Server im Netz) | nein |
| Rolle | **zuerst bauen** | Zielzustand |

Einen eigenen, mit unserer App ausgelieferten Treiber (Fork) planen wir nicht ein:
er braucht zusätzlich Apples USB-Transport-Freigabe für die Vendor-ID, und zwei
installierte Treiber würden um denselben Stick konkurrieren.

## 2. Voraussetzungen

- iPad mit M-Chip, iPadOS 26 oder neuer (M4 passt).
- RTL-SDR (RTL2832U; Tuner R820T/R820T2/R860, R828D, R828S, E4000) und USB-C-Adapter.
  Laut Projekt am Gerät geprüft: R820T2 und teilweise V4L; V4 und E4000 noch nicht.
- Mac mit Xcode.
- Apple Developer Program (kostenpflichtig). Ob ein kostenloses Konto für das
  Treiber-Entitlement reicht, ließ sich nicht klären; davon nicht ausgehen.
- **Als Erstes erledigen:** `com.apple.developer.driverkit.communicates-with-drivers`
  bei Apple beantragen bzw. in Xcode prüfen, ob sich die Capability ohne Antrag
  hinzufügen lässt. Die Anleitung des Treiberprojekts sagt, sie müsse beantragt werden.
  Weg A ist davon nicht betroffen.

## 3. Architektur

```
 IQ-Quelle (Protokoll IQSource)
 ├─ RTLTCPSource     (Network.framework)
 ├─ RTLBridgeSource  (IOKit, RTLSDRShared.h)
 └─ FileSource       (Aufnahme / Testsignal)
        │ u8 I/Q
        ▼
 Lese-Thread ──► eigener Puffer
        │
        ├──► FFT ──► Metal: Spektrum + Wasserfall
        │
        └──► VFO: Frequenzverschiebung ► Kanalfilter + Dezimation
                  ► Demodulator ► Squelch / AGC ► Resampler 48 kHz
                  ► Audio-Ringpuffer ► AVAudioSourceNode
```

Projektstruktur:

```
App/                  SwiftUI-Oberfläche, Metal-Views, Einstellungen
Packages/SDRCore/     IQSource, RTLTCPSource, FileSource, DSP (ohne UI)
Packages/RTLBridge/   C-Brücke + Swift-Wrapper (nur iPadOS)
```

Technik: Swift, SwiftUI, Metal, Accelerate (vDSP), AVFoundation, Network.
Ein C++-DSP-Kern ist für diese Datenraten auf einem M4 voraussichtlich nicht nötig.

```swift
protocol IQSource: AnyObject {
    var capabilities: SourceCapabilities { get }   // Frequenzbereich, Raten, Gains
    func open() async throws
    func setCenterFrequency(_ hz: UInt64) async throws
    func setSampleRate(_ sps: UInt32) async throws
    func setGain(_ gain: GainSetting) async throws
    func start(_ sink: @escaping @Sendable (UnsafeBufferPointer<UInt8>) -> Void) throws
    func stop()
}
```

## 4. Was wir aus dem Projekt übernehmen

| Datei (unter `RTL-SDR Host/`, außer Header) | Verwendung |
|---|---|
| `RTL-SDR/include/RTLSDRShared.h` | unverändert: der Vertrag mit dem Treiber |
| `RTLSDRBridge.c/.h` | unverändert: IOKit-Aufrufe und Hotplug |
| `RTLSDRClient.swift` | Vorlage für `RTLBridgeSource`, ohne Selbsttest |
| `Radio/SpectrumAnalyzer.swift` | FFT-Größe und Bildrate einstellbar machen |
| `Radio/FMReceiver.swift` | `AudioOutput`, `AudioRing`, Ausgleich der Taktdrift (±0,1 %) |
| `Radio/FMDemodulator.swift` | Stereo, Pilot-PLL, De-Emphasis; das feste Eingangsfilter (960 kS/s) durch den VFO ersetzen |
| `Radio/RDSDecoder.swift` | unverändert für WFM |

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

| Modus | Bandbreite (Vorgabe) | Phase |
|---|---|---|
| WFM (Stereo, RDS) | 180 kHz | 2 |
| NFM | 12,5 kHz | 3 |
| AM | 10 kHz | 3 |
| USB / LSB / DSB | 2,7 / 2,7 / 6 kHz | 4 |
| CW | 500 Hz | 4 |
| RAW (IQ) | = VFO | 5 |

## 6. Meilensteine

Jeder Schritt endet mit etwas, das man ausprobieren kann.

**M0 – Probelauf (vor jeder Zeile Code)**
RTLBridge installieren, Treiber in den Einstellungen aktivieren, Stick anstecken,
Diagnose ausführen. Parallel das Entitlement klären.
*Fertig, wenn:* der Verbindungstest grün ist.

**M1 – Gerüst und Spektrum**
Xcode-Projekt, `RTLTCPSource`, `FileSource`, FFT, Metal-Spektrum und -Wasserfall.
*Fertig, wenn:* das UKW-Band bei 2,048 MS/s flüssig läuft.

**M2 – UKW hören**
VFO, Kanalfilter, WFM mit Stereo/RDS, Audioausgabe, Frequenzanzeige, Gain.
*Fertig, wenn:* ein Sender zehn Minuten ohne Aussetzer spielt.

**M3 – Direktzugriff, NFM, AM**
`RTLBridgeSource` mit An-/Abstecken; NFM, AM, Squelch.
*Fertig, wenn:* Empfang funktioniert, ohne dass RTLBridge geöffnet ist.

**M4 – SSB, CW und Komfort**
USB/LSB/DSB/CW, AGC, Lesezeichen, Bandplan, ppm-Korrektur, Bias-T (standardmäßig aus),
Direct Sampling, gespeicherte Einstellungen.

**M5 – Aufnahme und Hintergrund**
Audio- und IQ-Aufnahme in die Dateien-App, Wiedergabe über `FileSource`,
Weiterlaufen im Hintergrund, Sperrbildschirm-Steuerung.

**M6 – Feinschliff und Verteilung**
Leistung und Akku messen, TestFlight, gegebenenfalls App Store.

Später möglich: Rauschunterdrückung, Scanner, ADS-B-Decoder.

## 7. Technische Fallstricke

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
- Für Server im Netz braucht die App `NSLocalNetworkUsageDescription`.

## 8. Testen

- DSP-Unit-Tests mit synthetischen Signalen (bekannter Träger, FM/AM mit 1-kHz-Ton):
  Frequenz, Pegel, Klirrfaktor, Spiegelunterdrückung.
- Aufgezeichnete IQ-Dateien als Regressionstests.
- GitHub Actions mit macOS-Runner: Pakete testen und App ohne Signierung bauen.
- Am Gerät: Abstecken im Betrieb, `dropCount`, Hintergrund, Kopfhörerwechsel, Dauerlauf.

## 9. Offene Fragen

1. Sind Mac und bezahltes Developer-Konto vorhanden?
2. Welcher Stick (V3, V4, generisch)?
3. Nur für eigene Geräte oder später App Store?
4. Was ist wichtiger: UKW/Flugfunk/Amateurfunk auf UKW, oder Kurzwelle (dann SSB vorziehen)?
