import Synchronization

/// Puffer für Stereo-Audio zwischen Signalverarbeitung (ein Schreiber) und
/// Audio-Thread (ein Leser). Lesen und Schreiben kommen ohne Sperren und
/// Speicheranforderungen aus. Nach einem Leerlauf bleibt es still, bis
/// wieder `target` Frames bereitliegen.
public final class AudioRing: @unchecked Sendable {

    public let capacity: Int
    public let target: Int

    private let samples: UnsafeMutablePointer<Float>
    private let written = Atomic<Int>(0)
    private let consumed = Atomic<Int>(0)
    private let underruns = Atomic<Int>(0)
    private var filling = true              // gehört dem Leser

    public init(capacity: Int, target: Int) {
        precondition(target < capacity)
        self.capacity = capacity
        self.target = target
        samples = .allocate(capacity: 2 * capacity)
        samples.initialize(repeating: 0, count: 2 * capacity)
    }

    deinit { samples.deallocate() }

    /// Gepufferte Frames.
    public var fill: Int { written.load(ordering: .acquiring) - consumed.load(ordering: .acquiring) }

    /// Wie oft die Wiedergabe leerlief.
    public var underrunCount: Int { underruns.load(ordering: .relaxed) }

    /// Hängt Frames an; was nicht mehr passt, entfällt.
    @discardableResult
    func write(left: [Float], right: [Float]) -> Int {
        let w = written.load(ordering: .relaxed)
        let room = capacity - (w - consumed.load(ordering: .acquiring))
        let count = min(left.count, right.count, room)
        for n in 0..<max(count, 0) {
            let k = 2 * ((w + n) % capacity)
            samples[k] = left[n]
            samples[k + 1] = right[n]
        }
        written.store(w + max(count, 0), ordering: .releasing)
        return max(count, 0)
    }

    /// Hängt Mono-Audio an, etwa vom Mikrofon. Für Audio-Threads geeignet.
    public func write(mono input: UnsafeBufferPointer<Float>) {
        let w = written.load(ordering: .relaxed)
        let room = capacity - (w - consumed.load(ordering: .acquiring))
        let count = max(min(input.count, room), 0)
        for n in 0..<count {
            let k = 2 * ((w + n) % capacity)
            samples[k] = input[n]
            samples[k + 1] = input[n]
        }
        written.store(w + count, ordering: .releasing)
    }

    /// Wirft alles Gepufferte weg. Nur für den Leser.
    func discard() {
        consumed.store(written.load(ordering: .acquiring), ordering: .releasing)
        filling = true
    }

    /// Füllt beide Kanäle vollständig, notfalls mit Stille.
    public func read(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count: Int) {
        let r = consumed.load(ordering: .relaxed)
        let available = written.load(ordering: .acquiring) - r
        if filling && available >= target { filling = false }
        let n = filling ? 0 : min(count, available)
        for k in 0..<n {
            let s = 2 * ((r + k) % capacity)
            left[k] = samples[s]
            right[k] = samples[s + 1]
        }
        for k in n..<max(count, n) {
            left[k] = 0
            right[k] = 0
        }
        if !filling && n < count {
            filling = true
            underruns.add(1, ordering: .relaxed)
        }
        consumed.store(r + n, ordering: .releasing)
    }
}
