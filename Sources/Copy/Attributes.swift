import Darwin
import Foundation

/// Preserve the cross-platform subset that affects safety or user data. Never copy
/// file-provider state, app privacy tokens or a Mac-specific owner onto a new disk.
enum Attributes {
    static let names = [
        "com.apple.quarantine", "com.apple.ResourceFork", "com.apple.FinderInfo",
        "com.apple.metadata:_kMDItemUserTags",
    ]
    static let limit = 64 * 1024
    // Most files have no portable metadata. A single list call also covers
    // files carrying only private Mac attributes. Fall back to probing the
    // four supported keys if the list cannot fit on the stack.
    private static func presentKeys(_ source: Int32, _ name: String) throws -> [String] {
        try withUnsafeTemporaryAllocation(of: CChar.self, capacity: 1024) { storage in
            let n = flistxattr(source, storage.baseAddress, storage.count, 0)
            if n == 0 || (n < 0 && errno == ENOTSUP) { return [] }
            if n < 0 && errno == ERANGE { return names }
            guard n >= 0 else { throw DeliveryError.posix(name) }
            let bytes = UnsafeRawBufferPointer(storage).prefix(n)
            guard n <= storage.count, bytes.last == 0 else { return names }
            var result: [String] = []
            var start = bytes.startIndex
            for end in bytes.indices where bytes[end] == 0 {
                let key = bytes[start..<end]
                if let found = names.first(where: { key.elementsEqual($0.utf8) }) {
                    result.append(found)
                }
                start = end + 1
            }
            return result
        }
    }
    private static func known(_ source: Int32, name: String) throws -> [String: Data] {
        var selected: [String: Data] = [:]
        for key in try presentKeys(source, name) {
            let size = fgetxattr(source, key, nil, 0, 0, 0)
            if size < 0 {
                if errno == ENOATTR || errno == ENOTSUP { continue }
                throw DeliveryError.posix(name)
            }
            // FSKit reports a 64 KiB maximum on this implementation. Fail visibly
            // rather than silently delivering a partial document.
            guard size <= limit else { throw DeliveryError(String(localized: "文件包含过大的 Mac 附加数据，请压缩后传输 · \(name)")) }
            var contents = Data(count: size)
            let actual = contents.withUnsafeMutableBytes {
                fgetxattr(source, key, $0.baseAddress, size, 0, 0)
            }
            guard actual == size else { throw DeliveryError(String(localized: "读取附加数据时文件变化 · \(name)")) }
            selected[key] = contents
        }
        return selected
    }

    /// A crash can leave all bytes but only some extended attributes on disk.
    /// After a full prefix comparison, only create missing keys. Never change
    /// an existing value on a closed file or modify a published copy.
    static func preserve(_ source: Int32, target: Int32, entry: TransferPlan.Item,
                         complete: Bool, published: Bool = false) throws {
        let attrs = try known(source, name: entry.path)
        if !attrs.isEmpty {
            // macOS can apply quarantine as soon as a sandboxed app creates
            // the file. Do not rewrite an identical, system-protected value.
            #if FERRY_APP_STORE
            let previous = try known(target, name: entry.path)
            #else
            let previous = complete ? try known(target, name: entry.path) : [:]
            #endif
            guard attrs.allSatisfy({ previous[$0.key] == nil || previous[$0.key] == $0.value }) else {
                throw DeliveryError(String(localized: "Mac 文件附加数据未能完整保留 · \(entry.path)"))
            }
            for (key, value) in attrs where !published && previous[key] == nil {
                let rc = value.withUnsafeBytes {
                    fsetxattr(target, key, $0.baseAddress, value.count, 0, complete ? XATTR_CREATE : 0)
                }
                guard rc == 0 else { throw DeliveryError(String(localized: "目标无法保存 \(key) · \(entry.path)")) }
            }
            let check = try known(target, name: entry.path)
            guard attrs.allSatisfy({ check[$0.key] == $0.value }) else {
                throw DeliveryError(String(localized: "Mac 文件附加数据未能完整保留 · \(entry.path)"))
            }
        }
        if !complete && !published {
            let ts = timespec(tv_sec: entry.stamp.time, tv_nsec: entry.stamp.nanos)
            _ = futimens(target, [ts, ts])
        }
    }
}
