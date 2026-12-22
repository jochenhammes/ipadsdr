import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Die Geräteliste von iiod.
struct IIOContext {

    struct Channel {
        var id: String
        var isOutput: Bool
        var attributes: Set<String> = []
    }

    struct Device {
        var id: String
        var name: String
        var attributes: Set<String> = []
        /// In der Reihenfolge der Beschreibung; danach zählt iiod die Bits der Maske.
        var channels: [Channel] = []

        func channel(_ id: String, isOutput: Bool) -> Channel? {
            channels.first { $0.id == id && $0.isOutput == isOutput }
        }

        /// Maske für `OPEN`: acht Hex-Ziffern je 32 Kanäle, höchstes Wort zuerst.
        func mask(_ ids: [String], isOutput: Bool) -> String? {
            var words = [UInt32](repeating: 0, count: (channels.count + 31) / 32)
            for id in ids {
                guard let bit = channels.firstIndex(where: { $0.id == id && $0.isOutput == isOutput }) else { return nil }
                words[bit / 32] |= 1 << UInt32(bit % 32)
            }
            return words.reversed().map { word in
                let digits = String(word, radix: 16)
                return String(repeating: "0", count: 8 - digits.count) + digits
            }.joined()
        }
    }

    private(set) var devices: [Device] = []
    private(set) var attributes: [String: String] = [:]

    init?(xml: String) {
        // iiod schickt eine DTD mit. Sie wird nicht gebraucht, und der
        // XMLParser unter Linux stürzt daran ab.
        var xml = xml
        if let start = xml.range(of: "<!DOCTYPE"), let end = xml.range(of: "]>", range: start.upperBound..<xml.endIndex) {
            xml.removeSubrange(start.lowerBound..<end.upperBound)
        }
        let reader = Reader()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.delegate = reader
        guard parser.parse(), !reader.devices.isEmpty else { return nil }
        devices = reader.devices
        attributes = reader.attributes
    }

    func device(named name: String) -> Device? { devices.first { $0.name == name } }

    private final class Reader: NSObject, XMLParserDelegate {
        var devices: [Device] = []
        var attributes: [String: String] = [:]
        private var inChannel = false

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                    qualifiedName: String?, attributes values: [String: String] = [:]) {
            switch element {
            case "context-attribute":
                if let name = values["name"] { attributes[name] = values["value"] ?? "" }
            case "device":
                devices.append(Device(id: values["id"] ?? "", name: values["name"] ?? ""))
            case "channel" where !devices.isEmpty:
                inChannel = true
                devices[devices.count - 1].channels.append(
                    Channel(id: values["id"] ?? "", isOutput: values["type"] == "output"))
            case "attribute" where !devices.isEmpty:
                guard let name = values["name"] else { return }
                let device = devices.count - 1
                if inChannel {
                    devices[device].channels[devices[device].channels.count - 1].attributes.insert(name)
                } else {
                    devices[device].attributes.insert(name)
                }
            default: break
            }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?,
                    qualifiedName: String?) {
            if element == "channel" { inChannel = false }
        }
    }
}
