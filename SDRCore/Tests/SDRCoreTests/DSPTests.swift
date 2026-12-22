import Foundation
import Testing
@testable import SDRCore

/// Anteil eines Sinustons: Amplitude und Abstand zu allem Übrigen in dB.
func measureTone(_ x: some Collection<Float>, _ frequency: Double, rate: Double = 48_000) -> (amplitude: Double, sinad: Double) {
    let n = Double(x.count)
    let mean = x.reduce(0.0) { $0 + Double($1) } / n
    var c = 0.0, s = 0.0, total = 0.0
    for (k, v) in x.enumerated() {
        let angle = 2 * Double.pi * frequency * Double(k) / rate, d = Double(v) - mean
        c += d * cos(angle)
        s += d * sin(angle)
        total += d * d
    }
    let amplitude = 2 * (c * c + s * s).squareRoot() / n
    let tone = amplitude * amplitude / 2, rest = max(total / n - tone, 1e-15)
    return (amplitude, 10 * log10(tone / rest))
}

func decibels(_ ratio: Double) -> Double { 20 * log10(max(ratio, 1e-12)) }

@Suite struct BuildingBlocks {

    @Test(arguments: [2, 8, 16, 256, 1024])
    func fftMatchesDefinition(size: Int) {
        var generator = SystemRandomNumberGenerator()
        var x = IQBuffer(count: size)
        for n in 0..<size {
            x.i[n] = .random(in: -1...1, using: &generator)
            x.q[n] = .random(in: -1...1, using: &generator)
        }
        var y = x
        FFT(size: size).transform(&y)
        for k in stride(from: 0, to: size, by: max(size / 32, 1)) {
            var re = 0.0, im = 0.0
            for n in 0..<size {
                let angle = -2 * Double.pi * Double(k * n % size) / Double(size)
                re += Double(x.i[n]) * cos(angle) - Double(x.q[n]) * sin(angle)
                im += Double(x.i[n]) * sin(angle) + Double(x.q[n]) * cos(angle)
            }
            #expect(abs(re - Double(y.i[k])) < 1e-3 * Double(size).squareRoot())
            #expect(abs(im - Double(y.q[k])) < 1e-3 * Double(size).squareRoot())
        }
    }

    @Test func lowpassMeetsItsSpecification() {
        let taps = FilterDesign.lowpass(passband: 100_000, stopband: 140_000, rate: 2_048_000, attenuation: 65)
        func gain(_ f: Double) -> Double {
            var re = 0.0, im = 0.0
            for (n, t) in taps.enumerated() {
                re += Double(t) * cos(2 * .pi * f / 2_048_000 * Double(n))
                im += Double(t) * sin(2 * .pi * f / 2_048_000 * Double(n))
            }
            return decibels((re * re + im * im).squareRoot())
        }
        for f in stride(from: 0.0, through: 100_000, by: 5_000) { #expect(abs(gain(f)) < 0.05) }
        for f in stride(from: 140_000.0, through: 1_024_000, by: 7_000) { #expect(gain(f) < -62) }
    }

    @Test func decimatorDoesNotCareAboutBlockSizes() {
        let taps = FilterDesign.lowpass(passband: 0.05, stopband: 0.1, rate: 1)
        let input = (0..<10_000).map { _ in Float.random(in: -1...1) }
        var whole: [Float] = [], part: [Float] = [], pieces: [Float] = []
        FIRDecimator(taps: taps, factor: 7).process(input, into: &whole)
        let filter = FIRDecimator(taps: taps, factor: 7)
        var start = 0
        while start < input.count {
            let end = min(start + .random(in: 1...300), input.count)
            filter.process(Array(input[start..<end]), into: &part)
            pieces += part
            start = end
        }
        #expect(whole == pieces)
    }

    @Test func oscillatorShiftsExactly() {
        var oscillator = Oscillator(frequency: 12_345, rate: 2_048_000)
        var worst: Float = 0
        var n = 0
        for size in [1, 7, 1024, 5_000, 333, 100_000] {
            var x = IQBuffer(count: size)
            for k in 0..<size { x.i[k] = 1 }
            oscillator.mix(&x)
            for k in 0..<size {
                let angle = 2 * Double.pi * 12_345 * Double(n) / 2_048_000
                worst = max(worst, abs(x.i[k] - Float(cos(angle))), abs(x.q[k] - Float(sin(angle))))
                n += 1
            }
        }
        #expect(worst < 1e-4)
    }

    @Test(arguments: [12_800.0, 48_000, 51_200, 48_761.9])
    func resamplerKeepsTonesClean(inputRate: Double) {
        let resampler = AudioResampler(inputRate: inputRate, outputRate: 48_000, channels: 1)
        var output: [Float] = [], block: [[Float]] = [[]]
        var n = 0
        for size in [500, 1, 0, 2_047, 9_000, 12_000] {
            let x = (n..<n + size).map { Float(sin(2 * .pi * 3_000 * Double($0) / inputRate)) }
            resampler.process([x], ratio: 1, into: &block)
            output += block[0]
            n += size
        }
        #expect(abs(output.count - Int(Double(n) * 48_000 / inputRate)) < 200)
        let tone = measureTone(output[1_000..<17_000], 3_000)
        #expect(abs(tone.amplitude - 1) < 0.01)
        #expect(tone.sinad > 60)
    }

    @Test func resamplerRatioStretches() {
        let resampler = AudioResampler(inputRate: 48_000, outputRate: 48_000, channels: 1)
        var count = 0, block: [[Float]] = [[]]
        for _ in 0..<100 {
            resampler.process([[Float](repeating: 0, count: 4_800)], ratio: 1.002, into: &block)
            count += block[0].count
        }
        #expect(abs(count - 480_960) < 50)
    }

    @Test func dcBlockerRemovesOffset() {
        var blocker = DCBlocker()
        var x = IQBuffer(count: 1_000)
        for n in 0..<1_000 { x.i[n] = 0.1; x.q[n] = -0.05 }
        blocker.process(&x, rate: 1_000_000)
        #expect(x.meanPower < 1e-10)
    }

    @Test func bytesMapToFullScale() {
        var x = IQBuffer()
        x.load([0, 255, 127, 128])
        #expect(zip(x.i + x.q, [-1, -0.0039216, 1, 0.0039216] as [Float]).allSatisfy { abs($0 - $1) < 1e-6 })
    }
}

@Suite struct Spectrum {

    private func carrier(_ offset: Double, rate: Double, count: Int, amplitude: Float = 1) -> IQBuffer {
        var x = IQBuffer(count: count)
        for n in 0..<count { x.i[n] = amplitude }
        var oscillator = Oscillator(frequency: offset, rate: rate)
        oscillator.mix(&x)
        return x
    }

    @Test(arguments: SpectrumAnalyzer.sizes, [-700_000.0, 250_000])
    func carrierHasRightPlaceAndLevel(size: Int, offset: Double) throws {
        let rate = 2_048_000.0
        let analyzer = SpectrumAnalyzer(size: size, rate: rate, framesPerSecond: 30)
        var frames: [SpectrumFrame] = []
        analyzer.process(carrier(offset, rate: rate, count: 200_000, amplitude: 0.1), center: 100e6) { frames.append($0) }
        let frame = try #require(frames.last)
        let peak = frame.levels.indices.max { frame.levels[$0] < frame.levels[$1] }!
        let frequency = frame.center - frame.span / 2 + Double(peak) * frame.span / Double(size)
        #expect(abs(frequency - (100e6 + offset)) <= rate / Double(size))
        #expect(abs(frame.levels[peak] + 20) < 0.9)     // bis 0,8 dB zwischen zwei Stützstellen
        // Fern vom Träger bleibt es dunkel.
        #expect(frame.levels[(peak + size / 2) % size] < -100)
    }

    @Test(arguments: [(250_000, 16_384, 60), (2_048_000, 8_192, 30), (3_200_000, 1_024, 10), (1_024_000, 4_096, 20)])
    func frameRateIsKept(rate: Int, size: Int, wanted: Int) {
        let analyzer = SpectrumAnalyzer(size: size, rate: Double(rate), framesPerSecond: Double(wanted))
        var count = 0
        for _ in 0..<200 { analyzer.process(IQBuffer(count: rate / 100), center: 0) { _ in count += 1 } }
        #expect(abs(count - 2 * wanted) <= 2 + wanted * size / rate)
    }

    @Test func signalToNoise() {
        var levels = [Float](repeating: -80, count: 1_024)
        levels[612] = -30
        let frame = SpectrumFrame(levels: levels, center: 1_000_000, span: 1_024_000)
        #expect(SignalMeter.noiseFloor(frame) == -80)
        #expect(SignalMeter.signalToNoise(frame, low: 1_095_000, high: 1_105_000) == 50)
        #expect(SignalMeter.signalToNoise(frame, low: 900_000, high: 910_000) == 0)
        #expect(SignalMeter.signalToNoise(frame, low: 9e6, high: 9.1e6) == 0)
    }
}
