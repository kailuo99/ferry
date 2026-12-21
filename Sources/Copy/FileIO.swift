import CryptoKit
import Darwin
import Foundation

/// One open destination directory. Each operation owns its source, output
/// and two buffers until the last hash finishes. No shared file offsets.
struct FileIO: Sendable {
    let targetFD: Int32
    let chunk: Int

    func openTarget(_ path: String, flags: Int32) throws -> Int32 {
        let fd = openat(targetFD, path, flags | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw DeliveryError.posix(path) }
        return fd
    }

    func statOf(_ fd: Int32, _ name: String, single: Bool = false) throws -> FileStamp {
        var s = stat()
        guard fstat(fd, &s) == 0 else { throw DeliveryError.posix(name) }
        if single && (s.st_nlink != 1 || (s.st_mode & S_IFMT) != S_IFREG) {
            throw DeliveryError(String(localized: "暂存文件异常，已停止 · \(name)"))
        }
        return try FileStamp(s, name: name)
    }

    func load(
        _ fd: Int32, _ buf: UnsafeMutableRawPointer, _ offset: Int64,
        _ length: Int, _ path: String
    ) throws {
        var done = 0
        while done < length {
            let n = pread(fd, buf + done, length - done, offset + Int64(done))
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw DeliveryError.posix(path) }
            guard n > 0 else { throw DeliveryError(String(localized: "文件长度发生变化 · \(path)")) }
            done += n
        }
    }

    func save(_ fd: Int32, _ buf: UnsafeRawPointer, _ offset: Int64, _ length: Int, _ path: String)
        throws
    {
        var done = 0
        while done < length {
            let n = pwrite(fd, buf + done, length - done, offset + Int64(done))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw DeliveryError.posix(path, code: n == 0 ? EIO : errno) }
            done += n
        }
    }

    func copyFile(
        _ entry: TransferPlan.Item, _ path: String, _ buffer: UnsafeMutableRawPointer,
        published: Bool, checkpoint: () throws -> Void = {},
        progress: (Int, Int) -> Void = { _, _ in }
    ) throws -> SHA256.Digest {
        let name = entry.path
        let second = buffer + chunk
        let source = open(entry.sourcePath, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard source >= 0 else { throw DeliveryError.posix(name) }
        defer { close(source) }
        func changed() -> DeliveryError { DeliveryError(String(localized: "源文件发生变化，请重新检查 · \(name)")) }
        guard try statOf(source, name) == entry.stamp else { throw changed() }
        var output: Int32 = -1
        defer { if output >= 0 { close(output) } }
        let size = entry.stamp.size
        var prefix: Int64 = 0
        var previouslyComplete = false
        let flags = O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC
        if !published {
            output = openat(targetFD, path, flags | O_RDWR | O_CREAT | O_EXCL, 0o600)
            if output < 0 && errno == EEXIST {
                output = try openTarget(path, flags: O_RDONLY)
                let partial = try statOf(output, name, single: true)
                prefix = partial.size
                previouslyComplete = prefix == size
                guard prefix <= size else { throw DeliveryError(String(localized: "暂存文件长度异常 · \(name)")) }
                if prefix < size {
                    let next = try openTarget(path, flags: O_RDWR)
                    close(output)
                    output = next
                    guard try statOf(output, name, single: true) == partial else {
                        throw DeliveryError(String(localized: "暂存文件已改变 · \(name)"))
                    }
                }
            }
            guard output >= 0 else { throw DeliveryError.posix(name) }
        }
        let hash = StreamHash(size: size)
        defer { hash.drain() }
        var offset: Int64 = 0
        while offset < size {
            try checkpoint()
            let n = min(chunk, Int(size - offset))
            let slot = hash.buffer(buffer, stride: chunk)
            try load(source, slot, offset, n, name)
            hash.update(slot, count: n, comparingPrefix: offset < prefix)
            let saved = Int(min(Int64(n), max(0, prefix - offset)))
            if saved > 0 {
                try load(output, second, offset, saved, name)
                guard memcmp(slot, second, saved) == 0 else {
                    throw DeliveryError(String(localized: "断点内容与源文件不一致，已停止 · \(name)"))
                }
            }
            if !published && saved < n {
                try save(output, slot + saved, offset + Int64(saved), n - saved, name)
            }
            offset += Int64(n)
            progress(n, published ? n : saved)
        }
        guard try statOf(source, name) == entry.stamp else { throw changed() }
        if published {
            let existing = try openTarget(path, flags: O_RDONLY)
            defer { close(existing) }
            _ = try statOf(existing, name, single: true)
            try Attributes.preserve(source, target: existing, entry: entry, complete: true, published: true)
        }
        if output >= 0 {
            try Attributes.preserve(source, target: output, entry: entry, complete: previouslyComplete)
            if size >= (1 << 20) && !previouslyComplete, fsync(output) != 0 {
                throw DeliveryError.posix(name)
            }
            let result = close(output)
            output = -1
            if result != 0 { throw DeliveryError.posix(name) }
        }
        return hash.finish()
    }

    func verify(
        _ entry: TransferPlan.Item, _ path: String, _ expected: SHA256.Digest,
        _ buffer: UnsafeMutableRawPointer, checkpoint: () throws -> Void = {},
        progress: (Int) -> Void = { _ in }
    ) throws -> FileStamp {
        let fd = try openTarget(path, flags: O_RDONLY)
        defer { close(fd) }
        let stamp = try statOf(fd, entry.path, single: true)
        func failure() -> DeliveryError { DeliveryError(String(localized: "回读校验失败，未交付此副本 · \(entry.path)")) }
        guard stamp.size == entry.stamp.size else { throw failure() }
        if stamp.size >= (1 << 20) { _ = fcntl(fd, F_NOCACHE, 1) }
        let hash = StreamHash(size: stamp.size)
        defer { hash.drain() }
        var offset: Int64 = 0
        while offset < stamp.size {
            try checkpoint()
            let n = min(chunk, Int(stamp.size - offset))
            let slot = hash.buffer(buffer, stride: chunk)
            try load(fd, slot, offset, n, entry.path)
            hash.update(slot, count: n)
            offset += Int64(n)
            progress(n)
        }
        guard hash.finish() == expected, try statOf(fd, entry.path, single: true) == stamp else {
            throw failure()
        }
        return stamp
    }

    // Detect an exchanged or modified staged file between its read-back and publication.
    func recheck(_ e: TransferPlan.Item, path: String, expected: FileStamp) throws {
        var info = stat()
        guard fstatat(targetFD, path, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_nlink == 1,
            try FileStamp(info, name: path) == expected
        else {
            throw DeliveryError(String(localized: "校验后副本已改变，未交付 · \(e.path)"))
        }
    }
}
