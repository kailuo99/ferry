import CryptoKit
import Foundation

/// A single SHA-256 stream. With two 1 MiB buffers, the worker hashes the last
/// buffer while the next is filled. At most one outstanding worker. Small files
/// and prefix comparisons stay synchronous. Never retains a pointer past drain().
final class StreamHash: @unchecked Sendable {
    private let pending: DispatchGroup?
    private var digest = SHA256()
    private var useSecond = false
    private struct Chunk: @unchecked Sendable {
        let bytes: UnsafeRawBufferPointer
    }

    init(size: Int64) {
        pending = size >= (4 << 20) ? DispatchGroup() : nil
    }

    /// Must be called by the single I/O owner on a fixed two-buffer allocation.
    func buffer(_ base: UnsafeMutableRawPointer, stride: Int) -> UnsafeMutableRawPointer {
        useSecond ? base + stride : base
    }
    func update(_ buffer: UnsafeMutableRawPointer, count: Int, comparingPrefix: Bool = false) {
        let chunk = Chunk(bytes: UnsafeRawBufferPointer(start: buffer, count: count))
        // The prefix comparison owns the second buffer. Once the prefix
        // ends, alternate both buffers again, continuing the same digest.
        if let pending, !comparingPrefix {
            pending.wait()
            DispatchQueue.global(qos: .userInitiated).async(group: pending) { [self, chunk] in
                digest.update(bufferPointer: chunk.bytes)
            }
            useSecond.toggle()
        } else {
            pending?.wait()
            digest.update(bufferPointer: chunk.bytes)
        }
    }
    func drain() { pending?.wait() }
    func finish() -> SHA256.Digest {
        drain()
        return digest.finalize()
    }
}
