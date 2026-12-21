import Foundation
import os

/// Only independent, small regular files may share an I/O window. Directory
/// creation, large streams, final checks and publication stay ordered.
enum FileBatch {
    static let chunk = 64 << 10
    static let maximumFile = 1 << 20
    static let byteLimit = 8 << 20
    private static let width = min(6, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))

    // concurrentPerform workers need an explicit signal. They don't all
    // inherit the Swift task that owns this transfer.
    struct Cancellation: Sendable {
        private let requested = OSAllocatedUnfairLock(initialState: false)

        func request() { requested.withLock { $0 = true } }
        func check() throws {
            if requested.withLock({ $0 }) { throw CancellationError() }
        }
    }

    static func ranges(_ items: [TransferPlan.Item], parallel: Bool) -> some Sequence<Range<Int>> {
        sequence(state: 0) { start -> Range<Int>? in
            guard start < items.count else { return nil }
            var end = start
            if parallel {
                // Bound the amount of I/O between coordinator cancellation checks.
                // A file can span several chunks without increasing worker memory.
                var room = byteLimit
                while end < min(start + 64, items.count), !items[end].stamp.directory,
                    items[end].stamp.size <= maximumFile, items[end].stamp.size <= room
                {
                    room -= Int(items[end].stamp.size)
                    end += 1
                }
            }
            if end - start < 4 { end = start + 1 }
            defer { start = end }
            return start..<end
        }
    }

    /// Workers own their buffers. Merge results in plan order on the calling
    /// thread, and wait for all descriptors to close before propagating errors.
    static func map<T: Sendable>(
        _ range: Range<Int>, _ operation: @Sendable (Int, UnsafeMutableRawPointer) throws -> T
    ) throws -> [T] {
        let lanes = min(width, range.count)
        guard lanes > 0 else { return [] }
        let state = OSAllocatedUnfairLock(
            initialState: (
                parts: Array(repeating: [T](), count: lanes), error: Optional<Error>.none
            ))
        DispatchQueue.concurrentPerform(iterations: lanes) { lane in
            let lower = range.lowerBound + range.count * lane / lanes
            let upper = range.lowerBound + range.count * (lane + 1) / lanes
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk * 2, alignment: 16384)
            defer { buffer.deallocate() }
            var values = [T]()
            values.reserveCapacity(upper - lower)
            do {
                for i in lower..<upper {
                    if state.withLock({ $0.error != nil }) { return }
                    values.append(try operation(i, buffer))
                }
                state.withLock { [values] in $0.parts[lane] = values }
            } catch {
                state.withLock { if $0.error == nil { $0.error = error } }
            }
        }
        return try state.withLock {
            if let error = $0.error { throw error }
            return $0.parts.flatMap { $0 }
        }
    }
}
