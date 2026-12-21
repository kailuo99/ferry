import CryptoKit
import Darwin
import Foundation

/// Offline repair only. The checker receives a descriptor for a newly
/// created regular file. The input descriptor is always read-only.
struct VolumeRepair {
    struct Report: Sendable {
        let image: URL?
        let records: Int
        let streams: Int
        let bytes: Int64
        let digest: String
        let fixes: [String]
        var imageStamp: FileStamp? = nil
    }
    enum Source: Sendable {
        case image(URL)
        #if !FERRY_APP_STORE
        case volume(Drive)
        #endif
    }
    struct Progress: Sendable {
        let step: String
        let fraction: Double?
        init(_ step: String, _ fraction: Double? = nil) {
            self.step = step
            self.fraction = fraction
        }
    }
    let helper: URL
    let progress: @Sendable (Progress) -> Void

    private struct Audit {
        let dirty: Bool
        let smallEmptyLog: Bool
        let records: Int
        let streams: Int
        let bytes: Int64
        let links: Int
        let digest: String
    }

    func run(_ source: Source, in directory: URL) throws -> Report {
        try Task.checkCancellation()
        let dest = try canonical(directory)
        let props = try dest.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsReadOnlyKey])
        guard props.volumeIsInternal == true, props.volumeIsReadOnly != true else {
            throw DeliveryError(String(localized: "请在 Mac 内置磁盘上选择可写文件夹。"))
        }
        let parent = open(dest.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard parent >= 0 else { throw DeliveryError.posix(dest.path) }
        defer { close(parent) }
        let id = UUID().uuidString
        let temp = ".ferry-repair-" + id
        guard mkdirat(parent, temp, 0o700) == 0 else { throw DeliveryError.posix(String(localized: "修复目录")) }
        defer { _ = unlinkat(parent, temp, AT_REMOVEDIR) }
        let folder = openat(parent, temp, O_DIRECTORY | O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard folder >= 0 else { throw DeliveryError.posix(String(localized: "修复目录")) }
        defer { close(folder) }
        let name = "working.ntfs"
        let fd = openat(folder, name, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
        guard fd >= 0 else { throw DeliveryError.posix(String(localized: "镜像副本")) }
        defer {
            close(fd)
            _ = unlinkat(folder, name, 0)
        }
        #if FERRY_APP_STORE
        let expectedSerial: UInt64? = nil
        #else
        var expectedSerial: UInt64?
        #endif
        switch source {
        case .image(let input):
            let file = try canonical(input)
            let original = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | O_SHLOCK)
            guard original >= 0 else { throw DeliveryError.posix(String(localized: "源镜像")) }
            defer { close(original) }
            var before = stat()
            guard fstat(original, &before) == 0, before.st_mode & S_IFMT == S_IFREG else {
                throw DeliveryError(String(localized: "请选择未挂载的 NTFS 分区原始镜像。"))
            }
            try copy(original, into: fd, length: before.st_size)
            var after = stat()
            guard fstat(original, &after) == 0, before.st_size == after.st_size,
                before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
                before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
            else {
                throw DeliveryError(String(localized: "源镜像已发生变化，已停止。"))
            }
        #if !FERRY_APP_STORE
        case .volume(let drive):
            expectedSerial = drive.receipt?.key.serial
            try requireSpace(on: fd, length: DriveCapture.requiredSpace(drive))
            progress(.init(String(localized: "正在安全卸载只读卷")))
            try DriveCapture.read(drive) { device, length in
                try copy(device, into: fd, length: length)
            }
        #endif
        }
        try Task.checkCancellation()
        progress(.init(String(localized: "正在核对启动扇区和主文件表")))
        let replicas = try NTFSRedundancy(workingCopy: fd)
        let basis = try replicas.check(repair: true, expectedSerial: expectedSerial)
        var fixes = [String]()
        if basis.fixes > 0 { fixes.append(String(localized: "恢复 \(basis.fixes) 处冗余元数据")) }
        let worker = Worker(directory: folder, name: name, identity: try Identity(fd), helper: helper)
        progress(.init(String(localized: "正在核对原始文件记录和数据流")))
        let prior = try worker.audit()
        try Task.checkCancellation()
        progress(.init(String(localized: "正在检查分配位图和目录索引")))
        let changes = try worker.check()
        if changes || prior.dirty {
            progress(.init(String(localized: "正在修复工作副本")))
            _ = try worker.execute("repair")
            if changes { fixes.append(String(localized: "修复卷结构")) }
            if prior.dirty { fixes.append(String(localized: "核验非正常卸载状态")) }
        }
        if prior.links > 0 {
            progress(.init(String(localized: "正在复核文件名与父目录")))
            _ = try worker.execute("links")
            fixes.append(String(localized: "核对文件名与链接"))
        }
        if prior.smallEmptyLog {
            guard try !worker.check() else { throw NTFSRedundancy.conflict }
            progress(.init(String(localized: "正在核对并扩展空白日志")))
            _ = try worker.execute("extend-empty-log")
            fixes.append(String(localized: "扩展空白日志"))
        }
        if !fixes.isEmpty {
            guard fsync(fd) == 0 else { throw DeliveryError.posix(String(localized: "修复副本")) }
            progress(.init(String(localized: "正在复检卷结构和文件内容")))
            guard try replicas.check(repair: false).layout == basis.layout, try !worker.check() else {
                throw DeliveryError(String(localized: "修复后仍有卷错误，未交付镜像。请使用 Windows 检查。"))
            }
            let result = try worker.audit()
            guard !result.dirty, !result.smallEmptyLog, result.links == 0, result.digest == prior.digest,
                result.bytes == prior.bytes, result.records == prior.records, result.streams == prior.streams
            else { throw DeliveryError(String(localized: "修复前后的文件清单或数据流不一致。已保留原始数据，未交付副本。")) }
        }
        try Task.checkCancellation()
        var output: URL?
        if !fixes.isEmpty {
            let finalName = String(localized: "轻渡修复-\(String(id.prefix(12))).img")
            try worker.ensureSameFile()
            guard renameatx_np(folder, name, parent, finalName, UInt32(RENAME_EXCL)) == 0 else {
                throw DeliveryError.posix(finalName)
            }
            output = dest.appendingPathComponent(finalName)
        }
        return Report(
            image: output, records: prior.records, streams: prior.streams,
            bytes: prior.bytes, digest: prior.digest, fixes: fixes,
            imageStamp: try output.map { try FileStamp.read($0) })
    }

    private func requireSpace(on fd: Int32, length: Int64) throws {
        var info = statfs()
        guard length > 0, fstatfs(fd, &info) == 0, info.f_bsize > 0,
            info.f_bavail >= UInt64(length - 1) / UInt64(info.f_bsize) + 1
        else {
            throw DeliveryError(String(localized: "内置盘空间不足或无法确认可用空间，需能容纳完整分区。"))
        }
    }

    private func copy(_ input: Int32, into fd: Int32, length: Int64) throws {
        guard length >= 1 << 20, length % 512 == 0, (fcntl(input, F_GETFL) & O_ACCMODE) == O_RDONLY else {
            throw DeliveryError(String(localized: "源必须是只读的 NTFS 分区或原始镜像。"))
        }
        try requireSpace(on: fd, length: length)
        let io = FileIO(targetFD: -1, chunk: 2 << 20)
        let buf = UnsafeMutableRawPointer.allocate(byteCount: io.chunk, alignment: 16384)
        defer { buf.deallocate() }
        var expected: SHA256.Digest?
        for pass in 0..<2 {
            var hash = SHA256()
            var pos: Int64 = 0
            let text = pass == 0 ? String(localized: "正在只读复制分区") : String(localized: "正在逐字节核对镜像")
            progress(.init(text, 0))
            var last = ProcessInfo.processInfo.systemUptime
            while pos < length {
                try Task.checkCancellation()
                let n = min(io.chunk, Int(length - pos))
                try io.load(pass == 0 ? input : fd, buf, pos, n, text)
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: buf, count: n))
                if pass == 0 { try io.save(fd, buf, pos, n, text) }
                pos += Int64(n)
                let now = ProcessInfo.processInfo.systemUptime
                if now - last >= 0.15 {
                    progress(.init(text, Double(pos) / Double(length)))
                    last = now
                }
            }
            if pass == 0 {
                guard fsync(fd) == 0 else { throw DeliveryError.posix(String(localized: "镜像副本")) }
                expected = hash.finalize()
                _ = fcntl(fd, F_NOCACHE, 1)
            } else {
                _ = fcntl(fd, F_NOCACHE, 0)
                guard hash.finalize() == expected else { throw DeliveryError(String(localized: "制镜像校验失败，已停止修复。")) }
            }
        }
    }
}

extension VolumeRepair {
    private struct Identity: Equatable {
        let inode: UInt64
        let device: Int32
        let length: Int64
        init(_ fd: Int32) throws {
            var v = stat()
            guard fstat(fd, &v) == 0, v.st_mode & S_IFMT == S_IFREG, v.st_nlink == 1,
                v.st_uid == getuid(), v.st_mode & 0o077 == 0
            else { throw NTFSRedundancy.conflict }
            inode = v.st_ino
            device = v.st_dev
            length = v.st_size
        }
    }
    private struct Worker {
        let directory: Int32
        let name: String
        let identity: Identity
        let helper: URL

        func opened(write: Bool) throws -> FileHandle {
            let fd = openat(
                directory, name, (write ? O_RDWR : O_RDONLY) | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
            guard fd >= 0 else { throw DeliveryError.posix(String(localized: "镜像副本")) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard try Identity(fd) == identity else { throw NTFSRedundancy.conflict }
            return file
        }
        func ensureSameFile() throws { try opened(write: false).close() }

        func execute(_ mode: String) throws -> (code: Int32, output: String) {
            try Task.checkCancellation()
            let file = try opened(write: ["repair", "links", "extend-empty-log"].contains(mode))
            defer { try? file.close() }
            let process = Process()
            process.executableURL = helper
            process.arguments = [mode]
            process.standardInput = file
            let pipe = Pipe()
            process.standardOutput = mode == "audit" ? pipe : FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let done = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in done.signal() }
            try process.run()
            while done.wait(timeout: .now() + 0.2) == .timedOut {
                if Task.isCancelled && process.isRunning { process.terminate() }
            }
            try Task.checkCancellation()
            guard process.terminationReason == .exit else {
                throw DeliveryError(String(localized: "检查器异常退出，已停止。原始数据未改动。"))
            }
            let code = process.terminationStatus
            switch code {
            case 0: break
            case 1 where mode == "repair": break
            case 4 where mode == "check": break
            case 66: throw DeliveryError(String(localized: "NTFS 日志需要由 Windows 重放。没有重置日志。"))
            case 67: throw DeliveryError(String(localized: "检测到 Windows 休眠或无法核实关机状态，请返回 Windows 完全关机。"))
            case 69: throw DeliveryError(String(localized: "卷存在待处理的 Windows 操作。请先由 Windows 完成检查。"))
            default: throw DeliveryError(String(localized: "无法安全确认修复结果。原始数据未改动，请使用 Windows 检查。"))
            }
            let output =
                mode == "audit"
                ? String(decoding: try pipe.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self) : ""
            return (code, output)
        }
        func check() throws -> Bool { try execute("check").code == 4 }
        func audit() throws -> Audit {
            let f = try execute("audit").output.split(whereSeparator: { $0.isWhitespace })
            guard f.count == 7, f[0] == "FERRY", let flags = UInt8(f[1]), flags < 4,
                let records = Int(f[2]), let streams = Int(f[3]), let bytes = Int64(f[4]),
                let links = Int(f[5]),
                records >= 0, streams >= 0, bytes >= 0, links >= 0, f[6].count == 64,
                f[6].allSatisfy(\.isHexDigit)
            else { throw DeliveryError(String(localized: "无法核实文件清单，已停止。")) }
            return Audit(
                dirty: flags & 1 != 0, smallEmptyLog: flags & 2 != 0,
                records: records, streams: streams, bytes: bytes, links: links,
                digest: String(f[6]))
        }
    }
}
