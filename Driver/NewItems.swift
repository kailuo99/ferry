// SPDX-License-Identifier: GPL-2.0-only
import Foundation

/// A fresh instance per mount. Deletion, replacement, linking, and renaming pre-existing
/// objects are forbidden, so an inode marked new cannot be reused by another object.
final class NewItems {
    private let lock = NSLock()
    private var newIDs: Set<UInt64> = []
    private var sealedIDs: Set<UInt64> = []

    func created(_ id: UInt64) { lock.withLock { _ = newIDs.insert(id) } }
    func canMove(_ id: UInt64) -> Bool { lock.withLock { newIDs.contains(id) } }
    func canWrite(_ id: UInt64) -> Bool { lock.withLock { newIDs.contains(id) && !sealedIDs.contains(id) } }
    func seal(_ id: UInt64) { lock.withLock { if newIDs.contains(id) { _ = sealedIDs.insert(id) } } }
    func reset() {
        lock.withLock {
            newIDs.removeAll()
            sealedIDs.removeAll()
        }
    }
}
