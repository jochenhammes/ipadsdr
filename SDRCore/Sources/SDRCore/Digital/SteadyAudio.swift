/// Macht aus Sprache, die in Stücken und mit Pausen kommt, einen lückenlosen Strom.
struct SteadyAudio {

    /// So viel muss bereitliegen, bevor es losgeht; darüber laufen die Stücke auseinander.
    private let reserve: Int
    private var waiting: [Float] = []
    private var isPlaying = false
    private var due = 0.0

    init(reserve: Int) { self.reserve = reserve }

    mutating func add(_ samples: [Float]) { waiting += samples }

    /// Die Sendung ist zu Ende: Auch ein kurzer Rest soll noch zu hören sein.
    mutating func finish() { isPlaying = isPlaying || !waiting.isEmpty }

    mutating func clear() { (waiting, isPlaying) = ([], false) }

    /// `count` darf gebrochen sein; der Rest zählt beim nächsten Mal.
    mutating func take(_ count: Double, into output: inout [Float]) {
        due += count
        let wanted = Int(due)
        due -= Double(wanted)
        output.removeAll(keepingCapacity: true)
        if !isPlaying && waiting.count >= reserve { isPlaying = true }
        if isPlaying {
            let ready = min(wanted, waiting.count)
            output += waiting.prefix(ready)
            waiting.removeFirst(ready)
            if waiting.isEmpty { isPlaying = false }
        }
        output += repeatElement(0, count: wanted - output.count)
    }
}
