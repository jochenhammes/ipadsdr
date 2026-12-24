import SDRSimulation
import XCTest

/// Bedient die App im Simulator wie ein Mensch, mit der eingebauten
/// Signalsimulation. Die Bildschirmfotos landen im Testergebnis.
@MainActor final class AppUITests: XCTestCase {

    /// Echte Tonausgabe nur, wo es um den Empfang geht; siehe `SilentOutput`.
    private func launch(_ more: [String] = [], withSound: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        // Die Startargumente überdecken auch gemerkte Zustände der Oberfläche.
        app.launchArguments = ["-frische-einstellungen", "-seitenleiste", "1", "-abschnitt-quelle", "1",
                               "-abschnitt-radio", "1", "-AppleLanguages", "(de)", "-AppleLocale", "de_DE"] + more
        if !withSound { app.launchArguments.append("-ohne-ton") }
        app.launch()
        return app
    }

    private func photo(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func start(_ app: XCUIApplication) {
        app.buttons["empfang-starten"].tap()
        XCTAssertTrue(app.buttons["empfang-starten"].waitForNonExistence(timeout: 10))
    }

    /// Wartet, bis der Signalabstand mindestens `minimum` dB erreicht.
    private func waitForSignal(_ app: XCUIApplication, atLeast minimum: Int, timeout: Double = 15) {
        let meter = app.descendants(matching: .any)["signal"]
        let end = Date().addingTimeInterval(timeout)
        var last = ""
        while Date() < end {
            last = meter.value as? String ?? ""
            if let value = Int(last.prefix { $0.isNumber }), value >= minimum { return }
            Thread.sleep(forTimeInterval: 0.3)
        }
        XCTFail("Signal blieb bei „\(last)“")
    }

    private func frequency(_ app: XCUIApplication) -> String? {
        app.descendants(matching: .any)["frequenz"].value as? String
    }

    private func enter(_ text: String, _ app: XCUIApplication) {
        app.buttons["frequenz-eingeben"].tap()
        let field = app.textFields["frequenz-feld"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(text)
        app.buttons["abstimmen"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
    }

    func testReceivingBroadcast() {
        let app = launch(withSound: true)
        XCTAssertTrue(app.buttons["empfang-starten"].waitForExistence(timeout: 20))
        photo("01-start")
        start(app)
        waitForSignal(app, atLeast: 25)
        XCTAssertTrue(app.buttons["pegel-auto"].isEnabled)
        app.buttons["pegel-auto"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["rds-name"].waitForExistence(timeout: 40))
        Thread.sleep(forTimeInterval: 6)
        photo("02-ukw")
        XCTAssertEqual(frequency(app), "100,3 MHz")

        // Tippen im Spektrum stimmt ab, Kneifen vergrößert.
        let spectrum = app.descendants(matching: .any)["spektrum"]
        spectrum.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.7)).tap()
        XCTAssertNotEqual(frequency(app), "100,3 MHz")
        spectrum.pinch(withScale: 3, velocity: 2)
        Thread.sleep(forTimeInterval: 2)
        photo("03-vergroessert")

        // Waagerecht ziehen verschiebt den Ausschnitt, bis der Tuner folgt.
        let from = spectrum.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.8))
        from.press(forDuration: 0.05, thenDragTo: spectrum.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.8)))
        Thread.sleep(forTimeInterval: 2)
        photo("04-verschoben")

        app.buttons["start-stopp"].tap()
        XCTAssertTrue(app.buttons["empfang-starten"].waitForExistence(timeout: 5))
    }

    func testModesAndFrequencyEntry() {
        let app = launch()
        start(app)
        app.buttons["modus-nfm"].tap()
        enter("145,75", app)
        XCTAssertEqual(frequency(app), "145,75 MHz")
        waitForSignal(app, atLeast: 25)
        app.buttons["pegel-auto"].tap()
        Thread.sleep(forTimeInterval: 5)
        photo("05-nfm")

        app.buttons["modus-usb"].tap()
        enter("14200k", app)
        XCTAssertEqual(frequency(app), "14,2 MHz")
        waitForSignal(app, atLeast: 15)
        photo("06-usb")
    }

    func testDigitalVoice() {
        let app = launch()
        start(app)
        app.buttons["modus-m17"].tap()
        enter("433,475", app)
        let source = app.descendants(matching: .any)["m17-von"]
        XCTAssertTrue(source.waitForExistence(timeout: 40))
        XCTAssertTrue(app.staticTexts["m17-text"].waitForExistence(timeout: 20))
        app.buttons["pegel-auto"].tap()
        Thread.sleep(forTimeInterval: 4)
        photo("14-m17")
        XCTAssertFalse(app.switches["rauschsperre"].exists)

        app.buttons["modus-rade-u"].tap()
        enter("14,236", app)
        XCTAssertTrue(app.buttons["rade-nachziehen"].waitForExistence(timeout: 60))
        photo("15-rade")
    }

    /// Aufnehmen und gleich wieder abspielen.
    func testRecording() {
        let app = launch(["-abschnitt-aufnahmen", "1", "-abschnitt-radio", "0", "-abschnitt-lesezeichen", "0"])
        start(app)
        waitForSignal(app, atLeast: 25)
        app.buttons["aufnahme-iq"].tap()
        XCTAssertTrue(app.staticTexts["aufnahme-stand"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 8)
        photo("16-aufnahme")
        app.buttons["aufnahme-beenden"].tap()
        let play = app.buttons["aufnahme-abspielen"].firstMatch
        XCTAssertTrue(play.waitForExistence(timeout: 10))
        play.tap()
        XCTAssertTrue(app.sliders["wiedergabe-stelle"].waitForExistence(timeout: 20))
        waitForSignal(app, atLeast: 25)
        photo("17-wiedergabe")
    }

    func testErrorIsExplained() {
        let app = launch()
        app.segmentedControls["quelle-art"].buttons["rtl_tcp"].tap()
        app.buttons["start-stopp"].tap()
        let message = app.staticTexts["fehlermeldung"]
        XCTAssertTrue(message.waitForExistence(timeout: 15))
        XCTAssertTrue(message.label.contains("127.0.0.1:1234"))
        photo("07-fehler")
    }

    func testPortrait() {
        let app = launch()
        start(app)
        XCUIDevice.shared.orientation = .portrait
        waitForSignal(app, atLeast: 25)
        app.buttons["pegel-auto"].tap()
        Thread.sleep(forTimeInterval: 4)
        photo("08-hochformat")

        // Weitere Abschnitte: Farben und Bandplan.
        app.buttons["abschnitt-quelle"].tap()
        app.buttons["abschnitt-anzeige"].tap()
        app.buttons["abschnitt-bandplan"].tap()
        Thread.sleep(forTimeInterval: 1)
        photo("09-abschnitte")
        XCUIDevice.shared.orientation = .landscapeLeft
    }

    /// Schaltet um; ein Tippen auf die Mitte träfe nur die Beschriftung.
    private func flip(_ name: String, _ app: XCUIApplication) {
        app.switches[name].coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
    }

    /// Senden mit dem Übungssender: einschalten, Taste, NOT-AUS, Hintergrund.
    func testTransmitting() {
        // Startargumente überstimmen das Auf- und Zuklappen, die Abschnitte bleiben also so.
        let app = launch(["-abschnitt-senden", "1", "-abschnitt-quelle", "0", "-abschnitt-lesezeichen", "0"])
        start(app)
        app.buttons["modus-nfm"].tap()
        enter("145,5", app)

        // Ohne Rufzeichen und Zulassung geht nichts.
        flip("sendebereit", app)
        XCTAssertFalse(app.buttons["sendetaste"].waitForExistence(timeout: 2))
        let callsign = app.textFields["rufzeichen"]
        callsign.tap()
        callsign.typeText("DL0ABC\n")
        flip("zulassung", app)
        flip("sendebereit", app)
        let key = app.buttons["sendetaste"], status = app.staticTexts["sendestatus"]
        XCTAssertTrue(key.waitForExistence(timeout: 10))
        XCTAssertEqual(status.label, "Bereit")
        photo("10-sendebereit")

        // Halten sendet, Loslassen beendet.
        key.press(forDuration: 3)
        wait(status, "Bereit")

        // Einrastend, damit sich dabei etwas prüfen lässt.
        app.swipeUpInPanel()
        flip("sendetaste-rastet", app)
        app.buttons["sendetaste"].tap()
        wait(status, "SENDET")
        Thread.sleep(forTimeInterval: 4)
        photo("11-sendet")
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'stockt'")).firstMatch.exists)
        app.buttons["not-aus"].tap()
        wait(status, "Bereit")

        // Dasselbe mit der Leertaste einer Tastatur.
        app.typeKey(" ", modifierFlags: [])
        wait(status, "SENDET")
        app.typeKey(" ", modifierFlags: [])
        wait(status, "Bereit")

        // Im Hintergrund wird nicht gesendet, und danach ist die Bereitschaft weg.
        app.buttons["sendetaste"].tap()
        wait(status, "SENDET")
        XCUIDevice.shared.press(.home)
        // Auf den Rechnern der CI geht der Tastendruck manchmal verloren.
        if !isInBackground(app) { XCUIDevice.shared.press(.home) }
        XCTAssertTrue(isInBackground(app), "Die App ging nicht in den Hintergrund.")
        Thread.sleep(forTimeInterval: 2)
        app.activate()
        XCTAssertTrue(app.buttons["sendetaste"].waitForNonExistence(timeout: 10))
        photo("12-nach-hintergrund")
    }

    private func isInBackground(_ app: XCUIApplication) -> Bool {
        let end = Date().addingTimeInterval(10)
        while Date() < end {
            if app.state == .runningBackground || app.state == .runningBackgroundSuspended { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return false
    }

    /// Reichlich Zeit: Eine einzige Abfrage dauert auf den Rechnern der CI bis zu zehn
    /// Sekunden. Wie schnell der Sender schaltet, prüfen die Tests des Kerns.
    private func wait(_ element: XCUIElement, _ label: String) {
        let done = expectation(for: NSPredicate(format: "label == %@", label), evaluatedWith: element)
        wait(for: [done], timeout: 40)
    }

    func testPlutoIsExplained() {
        let app = launch()
        app.segmentedControls["quelle-art"].buttons["Pluto"].tap()
        XCTAssertEqual(frequency(app), "433,5 MHz")
        app.textFields["adresse"].tap()
        // Eine Adresse, an der sicher niemand antwortet
        app.textFields["adresse"].typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 15) + "127.0.0.1\n")
        app.buttons["start-stopp"].tap()
        let message = app.staticTexts["fehlermeldung"]
        XCTAssertTrue(message.waitForExistence(timeout: 15))
        XCTAssertTrue(message.label.contains("NCM"))
        photo("13-pluto")
    }

    /// Solange ein Formular noch einfährt, geht das Antippen ins Leere.
    private func type(_ text: String, into field: XCUIElement) {
        let hasFocus = NSPredicate(format: "hasKeyboardFocus == true")
        for _ in 0..<4 {
            let focused = expectation(for: hasFocus, evaluatedWith: field)
            if XCTWaiter().wait(for: [focused], timeout: 5) == .completed { break }
            field.tap()
        }
        field.typeText(text)
    }

    /// Ein Pluto im Netz: eintragen, prüfen, empfangen, senden. Er läuft hier im Test
    /// und zeichnet auf, was aus der Antenne käme.
    func testNetworkPluto() throws {
        let pluto = try XCTUnwrap(SimulatedPluto(port: 0))
        pluto.start()
        defer { pluto.stop() }
        let app = launch(["-abschnitt-senden", "1", "-abschnitt-radio", "0", "-abschnitt-lesezeichen", "0"])
        app.segmentedControls["quelle-art"].buttons["Pluto"].tap()
        app.buttons["pluto-wahl"].tap()
        app.buttons["Pluto im Netz …"].tap()
        let host = app.textFields["pluto-host"]
        XCTAssertTrue(host.waitForExistence(timeout: 10))
        type("localhost:\(pluto.port)", into: host)
        type("Dachboden", into: app.textFields["pluto-name"])
        XCTAssertFalse(app.buttons["pluto-entfernen"].exists)
        app.buttons["pluto-pruefen"].tap()
        let result = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Firmware v0.39'")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 20))
        photo("18-pluto-im-netz")
        app.buttons["pluto-sichern"].tap()
        XCTAssertTrue(host.waitForNonExistence(timeout: 10))

        start(app)
        enter("145,5", app)
        app.buttons["start-stopp"].tap()                        // merkt sich die Wahl über einen Neustart
        XCTAssertTrue(app.buttons["empfang-starten"].waitForExistence(timeout: 10))
        start(app)
        waitForSignal(app, atLeast: 20)
        XCTAssertEqual(frequency(app), "145,5 MHz")

        let callsign = app.textFields["rufzeichen"]
        callsign.tap()
        callsign.typeText("DL0ABC\n")
        flip("zulassung", app)
        flip("sendebereit", app)
        let key = app.buttons["sendetaste"], status = app.staticTexts["sendestatus"]
        XCTAssertTrue(key.waitForExistence(timeout: 10))
        pluto.clearRecording()
        key.press(forDuration: 4)
        wait(status, "Bereit")
        photo("19-pluto-im-netz-empfang")
        XCTAssertTrue(pluto.isDark)
        let sent = pluto.emissions.filter { $0.isOscillatorOn && $0.samples.contains { $0 != 0 } }
        XCTAssertGreaterThan(sent.count, 10)
        XCTAssertTrue(sent.allSatisfy { $0.frequency == 145_500_000 && $0.attenuation == -40 })
    }

    /// Seltene Abstürze beim Starten und Anhalten fallen erst bei Wiederholung auf.
    func testRestarting() {
        for _ in 0..<4 {
            let app = launch()
            for _ in 0..<3 {
                start(app)
                app.buttons["start-stopp"].tap()
                XCTAssertTrue(app.buttons["empfang-starten"].waitForExistence(timeout: 10))
            }
            XCTAssertEqual(app.state, .runningForeground)
        }
    }
}

private extension XCUIApplication {
    /// Rollt die Seitenleiste ein Stück weiter.
    func swipeUpInPanel() {
        let from = coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.8))
        from.press(forDuration: 0.05, thenDragTo: coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.35)))
    }
}
