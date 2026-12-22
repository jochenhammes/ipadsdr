import Foundation
import SDRCore

enum Files {

    static func wav(_ samples: [Int16], rate: Int) -> Data {
        var data = Data()
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let size = samples.count * 2
        data += Data("RIFF".utf8); add(UInt32(36 + size)); data += Data("WAVEfmt ".utf8)
        add(UInt32(16)); add(UInt16(1)); add(UInt16(2)); add(UInt32(rate)); add(UInt32(rate * 4))
        add(UInt16(4)); add(UInt16(16)); data += Data("data".utf8); add(UInt32(size))
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }

    /// Oben die letzte Spektrumkurve, darunter der Wasserfall, neueste Zeile oben.
    static func waterfall(_ rows: [SpectrumFrame], range: LevelRange, colors: ColorMap, width: Int) -> Data {
        guard let last = rows.last else { return Data() }
        let window = FrequencyWindow(center: last.center, span: last.span)
        let table = colors.table
        let curve = 250, low = Float(range.low), scale = 1 / Float(range.high - range.low)
        var pixels = [UInt8](repeating: 12, count: 3 * width * (curve + rows.count))
        let topValue = Float(curve - 1)
        func share(_ level: Float) -> Float { min(max((level - low) * scale, 0), 1) }
        func set(_ x: Int, _ y: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
            let k = 3 * (y * width + x)
            (pixels[k], pixels[k + 1], pixels[k + 2]) = (r, g, b)
        }
        for (x, level) in SpectrumTrace.levels(of: last, in: window, columns: width).enumerated() {
            let top = Int((1 - share(level)) * topValue)
            for y in top..<curve { set(x, y, 30, 60, 100) }
            set(x, top, 230, 240, 255)
        }
        for (r, row) in rows.reversed().enumerated() {
            for (x, level) in SpectrumTrace.levels(of: row, in: window, columns: width).enumerated() {
                let k = 4 * Int(share(level) * 255)
                set(x, curve + r, table[k], table[k + 1], table[k + 2])
            }
        }
        return png(pixels, width: width, height: curve + rows.count)
    }

    /// PNG ohne Kompression; das spart eine Abhängigkeit.
    private static func png(_ rgb: [UInt8], width: Int, height: Int) -> Data {
        func big(_ value: UInt32) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> UInt32($0)) } }
        var crcTable: [UInt32] = []
        for n in 0..<256 {
            var c = UInt32(n)
            for _ in 0..<8 { c = c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
            crcTable.append(c)
        }
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            let content = Array(type.utf8) + body
            var crc = UInt32.max
            for byte in content { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
            crc ^= UInt32.max
            return big(UInt32(body.count)) + content + big(crc)
        }
        var raw: [UInt8] = []
        raw.reserveCapacity(height * (3 * width + 1))
        for y in 0..<height {
            raw.append(0)
            raw += rgb[3 * width * y..<3 * width * (y + 1)]
        }
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in raw {
            a = (a + UInt32(byte)) % 65_521
            b = (b + a) % 65_521
        }
        var stream: [UInt8] = [0x78, 0x01]
        for start in stride(from: 0, to: raw.count, by: 65_535) {
            let block = raw[start..<min(start + 65_535, raw.count)]
            let n = UInt16(block.count)
            stream += [start + block.count == raw.count ? 1 : 0, UInt8(n & 0xFF), UInt8(n >> 8),
                       UInt8(~n & 0xFF), UInt8(~n >> 8)]
            stream += block
        }
        stream += big(b << 16 | a)
        return Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            + chunk("IHDR", big(UInt32(width)) + big(UInt32(height)) + [8, 2, 0, 0, 0])
            + chunk("IDAT", stream) + chunk("IEND", []))
    }
}
