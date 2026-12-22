import Foundation

/// Komplexe FFT für Zweierpotenzen, direkt im Puffer.
public final class FFT {

    public let size: Int
    private let reversed: [Int32]
    /// Drehfaktoren aller Stufen hintereinander: 1, 2, 4, … size/2 Werte.
    private let cosines: [Float]
    private let sines: [Float]

    public init(size: Int) {
        precondition(size >= 2 && size.nonzeroBitCount == 1)
        self.size = size
        let bits = size.trailingZeroBitCount
        reversed = (0..<size).map { n in
            Int32(truncatingIfNeeded: UInt64(n).bitSwapped >> UInt64(64 - bits))
        }
        var c: [Float] = [], s: [Float] = []
        var half = 1
        while half < size {
            for k in 0..<half {
                let angle = -Double.pi * Double(k) / Double(half)
                c.append(Float(cos(angle)))
                s.append(Float(sin(angle)))
            }
            half *= 2
        }
        cosines = c
        sines = s
    }

    public func transform(_ buffer: inout IQBuffer) {
        precondition(buffer.count == size)
        buffer.i.withUnsafeMutableBufferPointer { i in
            buffer.q.withUnsafeMutableBufferPointer { q in
                transform(i.baseAddress!, q.baseAddress!)
            }
        }
    }

    private func transform(_ re: UnsafeMutablePointer<Float>, _ im: UnsafeMutablePointer<Float>) {
        reversed.withUnsafeBufferPointer { r in
            for n in 0..<size {
                let m = Int(r[n])
                if m > n {
                    (re[n], re[m]) = (re[m], re[n])
                    (im[n], im[m]) = (im[m], im[n])
                }
            }
        }
        cosines.withUnsafeBufferPointer { cb in
            sines.withUnsafeBufferPointer { sb in
                var half = 1
                while half < size {
                    let c = cb.baseAddress! + (half - 1), s = sb.baseAddress! + (half - 1)
                    var start = 0
                    while start < size {
                        FFT.butterflies(re + start, im + start, half, c, s)
                        start += 2 * half
                    }
                    half *= 2
                }
            }
        }
    }

    @inline(__always)
    private static func butterflies(_ re: UnsafeMutablePointer<Float>, _ im: UnsafeMutablePointer<Float>,
                                    _ half: Int, _ c: UnsafePointer<Float>, _ s: UnsafePointer<Float>) {
        if half < 8 {
            for k in 0..<half {
                let xr = re[half + k] * c[k] - im[half + k] * s[k]
                let xi = re[half + k] * s[k] + im[half + k] * c[k]
                re[half + k] = re[k] - xr
                im[half + k] = im[k] - xi
                re[k] += xr
                im[k] += xi
            }
            return
        }
        let r0 = UnsafeMutableRawPointer(re), i0 = UnsafeMutableRawPointer(im)
        let r1 = UnsafeMutableRawPointer(re + half), i1 = UnsafeMutableRawPointer(im + half)
        let cr = UnsafeRawPointer(c), sr = UnsafeRawPointer(s)
        typealias V = SIMD8<Float>
        for offset in stride(from: 0, to: half * 4, by: 32) {
            let vc = cr.loadUnaligned(fromByteOffset: offset, as: V.self)
            let vs = sr.loadUnaligned(fromByteOffset: offset, as: V.self)
            let br = r1.loadUnaligned(fromByteOffset: offset, as: V.self)
            let bi = i1.loadUnaligned(fromByteOffset: offset, as: V.self)
            let ar = r0.loadUnaligned(fromByteOffset: offset, as: V.self)
            let ai = i0.loadUnaligned(fromByteOffset: offset, as: V.self)
            let xr = br * vc - bi * vs
            let xi = br * vs + bi * vc
            r0.storeBytes(of: ar + xr, toByteOffset: offset, as: V.self)
            i0.storeBytes(of: ai + xi, toByteOffset: offset, as: V.self)
            r1.storeBytes(of: ar - xr, toByteOffset: offset, as: V.self)
            i1.storeBytes(of: ai - xi, toByteOffset: offset, as: V.self)
        }
    }
}

extension UInt64 {
    fileprivate var bitSwapped: UInt64 {
        var v = self
        v = (v >> 1) & 0x5555_5555_5555_5555 | (v & 0x5555_5555_5555_5555) << 1
        v = (v >> 2) & 0x3333_3333_3333_3333 | (v & 0x3333_3333_3333_3333) << 2
        v = (v >> 4) & 0x0F0F_0F0F_0F0F_0F0F | (v & 0x0F0F_0F0F_0F0F_0F0F) << 4
        return v.byteSwapped
    }
}
