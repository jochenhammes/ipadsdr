import Foundation

/// Entkoppelt den Lese-Thread der Quelle von der Signalverarbeitung. Kommt
/// diese nicht nach, fallen die ältesten Daten weg.
final class SampleQueue: @unchecked Sendable {

    private let condition = NSCondition()
    private let storage: UnsafeMutableRawBufferPointer
    private var start = 0
    private var count = 0
    private var dropped = 0
    private var closed = false

    /// `pair`: Byte je I/Q-Paar. Beim Verwerfen dürfen keine halben entstehen.
    init(capacity: Int, pair: Int = 2) {
        storage = .allocate(byteCount: capacity / pair * pair, alignment: 16)
    }

    deinit { storage.deallocate() }

    var droppedBytes: Int { condition.withLock { dropped } }

    func write(_ bytes: UnsafeRawBufferPointer) {
        condition.withLock {
            guard !closed else { return }
            let capacity = storage.count
            let source = UnsafeRawBufferPointer(rebasing: bytes.suffix(capacity))
            dropped += bytes.count - source.count
            let excess = max(count + source.count - capacity, 0)
            start = (start + excess) % capacity
            count -= excess
            dropped += excess
            let end = (start + count) % capacity
            let first = min(source.count, capacity - end)
            guard let base = source.baseAddress else { return }
            (storage.baseAddress! + end).copyMemory(from: base, byteCount: first)
            storage.baseAddress!.copyMemory(from: base + first, byteCount: source.count - first)
            count += source.count
            condition.signal()
        }
    }

    /// Wartet, bis `target` gefüllt werden kann; false nach `close()`.
    func read(into target: UnsafeMutableRawBufferPointer) -> Bool {
        condition.withLock {
            while count < target.count && !closed { condition.wait() }
            guard !closed else { return false }
            let first = min(target.count, storage.count - start)
            target.baseAddress!.copyMemory(from: storage.baseAddress! + start, byteCount: first)
            (target.baseAddress! + first).copyMemory(from: storage.baseAddress!, byteCount: target.count - first)
            start = (start + target.count) % storage.count
            count -= target.count
            return true
        }
    }

    func removeAll() {
        condition.withLock { count = 0 }
    }

    func close() {
        condition.withLock {
            closed = true
            condition.broadcast()
        }
    }
}
