# iPadSDR

SDR-Empfänger für iPads mit M-Chip, in der Bedienung an SDR++ angelehnt:
Spektrum, Wasserfall, verschiebbarer Kanal, WFM (Stereo), NFM, AM, DSB, USB, LSB
und CW. Der Name ist ein Arbeitstitel. Fahrplan: [PLAN.md](PLAN.md).

Die App empfängt über **rtl_tcp**, also von
[RTLBridge](https://github.com/arvedviehweger/RTL-SDR-USB-iPadOS) auf demselben iPad
oder von einem Rechner im Netz. Ohne Empfänger läuft sie mit einer eingebauten
**Simulation** erfundener Sender.

Geplant ist der **ADALM-PLUTO** als zweites Gerät: Empfang, dazu Senden in SSB und NFM.

## Aufbau

| Ordner | Inhalt | läuft auf |
|---|---|---|
| `SDRCore/Sources/SDRCore` | Signalverarbeitung, rtl_tcp-Client, Abstimmregeln, App-Modell | Linux, macOS, iPadOS |
| `SDRCore/Sources/SDRSimulation` | rtl_tcp-Server mit erfundenen Sendern | Linux, macOS |
| `SDRCore/Sources/sdrtool` | Kommandozeilenwerkzeug | Linux, macOS |
| `App` | SwiftUI-Oberfläche, Metal-Grafik, Tonausgabe | iPadOS 26 |
| `AppUITests` | Bedienung der App im Simulator | Xcode |

Alles, was nicht Bildschirm oder Lautsprecher ist, liegt in `SDRCore` und wird
unter Linux getestet. Fremde Pakete gibt es nicht.

## Unter Linux

Swift 6.2 oder neuer genügt.

```sh
cd SDRCore
swift test --no-parallel

# Empfang mit echtem Stick an diesem Rechner (rtl_tcp starten) oder simuliert:
swift run sdrtool serve &
swift run sdrtool receive --frequency 100,3 --mode wfm --seconds 10 --wav ton.wav --png wasserfall.png
```

`sdrtool serve --lan` stellt die Simulation auch dem iPad im selben Netz bereit.

## CI

Jeder Push testet den Kern unter Linux, baut die App in Xcode 26 und bedient sie im
iPad-Simulator. Die Bildschirmfotos hängen als `fotos-…` am Lauf.

## Auf dem iPad

1. `iPadSDR.xcodeproj` in Xcode 26 öffnen. Fehlt dort die Metal-Toolchain, lädt sie
   `xcodebuild -downloadComponent MetalToolchain`.
2. Unter *Signing & Capabilities* für das Ziel `iPadSDR` das eigene Team wählen und bei
   Bedarf die Bundle-ID ändern. Sonderrechte braucht die App für rtl_tcp nicht.
3. iPad wählen und starten.
4. In RTLBridge unter *Network* den Server einschalten, dann in iPadSDR als Quelle
   `rtl_tcp` mit `127.0.0.1` und Port `1234` wählen.
