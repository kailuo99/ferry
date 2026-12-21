import Darwin
import Foundation

/// Ask for the selected volume's system report only while the sheet is open.
/// Some USB bridges never reply. No polling, raw device access or privilege prompt.
struct DriveHealth: Sendable {
    enum Status: Sendable { case verified, failing, unsupported, unknown }
    let status: Status
    let storage: StorageKind

    static func status(_ value: String?) -> Status {
        switch value?.lowercased() {
        case "verified": .verified
        case "failing", "failed": .failing
        case "not supported", "unsupported": .unsupported
        default: .unknown
        }
    }

    static func query(_ drive: Drive) async -> Self {
        let process = Process()
        let worker = Task.detached(priority: .utility) { read(drive, task: process) }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
            if process.isRunning { process.terminate() }
        }
    }

    static func read(_ drive: Drive, task: Process = Process()) -> Self {
        let unknown = Self(status: .unknown, storage: .unknown)
        guard PolicyStore.isDeviceID(drive.bsd), drive.isMounted else { return unknown }
        if drive.isImage { return Self(status: .unsupported, storage: .unknown) }
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        task.arguments = ["info", "-plist", drive.bsd]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        do {
            try Task.checkCancellation()
            try task.run()
            if Task.isCancelled && task.isRunning { task.terminate() }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 6) {
                if task.isRunning { task.terminate() }
            }
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            task.waitUntilExit()
            guard !Task.isCancelled, task.terminationStatus == 0,
                let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                info["DeviceIdentifier"] as? String == drive.bsd,
                info["MountPoint"] as? String == drive.root.path, drive.isMounted else { return unknown }
            let storage = drive.receipt?.storage ?? MediaTuning.probe(drive.physical).kind
            return Self(status: status(info["SMARTStatus"] as? String), storage: storage)
        } catch { return unknown }
    }
}

extension Drive {
    var isMounted: Bool {
        Drive.list(includingImages: isImage).contains { $0.sameMount(as: self) }
    }
}

enum SpeedTest {
    static let size = 128 << 20
    private static let chunk = 2 << 20

    struct Sample: Sendable {
        let fraction: Double
        let write: Double?
        let read: Double?
        let uncached: Bool
        let bytes: Int
    }

    static func run(on drive: Drive, reading file: URL? = nil,
                    progress: (Sample) -> Void = { _ in }) throws -> Sample {
        let disconnected = DeliveryError(String(localized: "磁盘连接已改变，请重新选择。"))
        try Task.checkCancellation()
        guard !drive.unconfirmed, drive.isMounted else { throw disconnected }
        let root = open(drive.root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard root >= 0 else { throw DeliveryError.posix(drive.label) }
        defer { close(root) }
        var volume = statfs()
        guard fstatfs(root, &volume) == 0,
              withUnsafeBytes(of: volume.f_mntonname, { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) == drive.root.path,
              drive.isMounted else { throw disconnected }
        let io = FileIO(targetFD: root, chunk: chunk)
        let result: Sample
        if let file {
            let path = try canonical(file).path
            let fd = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw DeliveryError.posix(file.lastPathComponent) }
            defer { close(fd) }
            var selected = statfs()
            let stamp = try io.statOf(fd, file.lastPathComponent)
            guard !stamp.directory, stamp.size >= 8 << 20,
                fstatfs(fd, &selected) == 0, selected.f_fsid.val == volume.f_fsid.val else {
                throw DeliveryError(String(localized: "请选择此磁盘上至少 8 MiB 的普通文件。"))
            }
            result = try measure(io, fd: fd, name: file.lastPathComponent,
                                 length: min(size, Int(stamp.size)), writing: false, progress: progress)
            guard try io.statOf(fd, file.lastPathComponent) == stamp else { throw disconnected }
        } else {
            guard drive.mode == .readWrite, volume.f_flags & UInt32(MNT_RDONLY) == 0 else {
                throw DeliveryError(String(localized: "此磁盘只支持读取测速。"))
            }
            let block = Int(volume.f_bsize)
            guard block > 0, volume.f_bavail >= (size + (32 << 20) + block - 1) / block else {
                throw DeliveryError(String(localized: "测速需至少 160 MiB 可用空间。"))
            }
            result = try temporaryFile(io, progress: progress)
        }
        try Task.checkCancellation()
        guard drive.isMounted else { throw disconnected }
        return result
    }

    /// A random exclusive file, never a user file or a raw block device.
    /// Re-check the name before cleanup, including after cancellation.
    private static func temporaryFile(_ io: FileIO, progress: (Sample) -> Void) throws -> Sample {
        let name = ".Ferry-\(UUID().uuidString).tmp"
        let fd = try io.openTarget(name, flags: O_RDWR | O_CREAT | O_EXCL)
        let result = Result {
            try measure(io, fd: fd, name: name, length: size, writing: true, progress: progress)
        }
        var own = stat(), current = stat()
        let known = fstat(fd, &own) == 0 && own.st_nlink == 1
        let closed = close(fd)
        guard known, fstatat(io.targetFD, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_dev == own.st_dev, current.st_ino == own.st_ino, current.st_nlink == 1,
              current.st_mode & S_IFMT == S_IFREG, unlinkat(io.targetFD, name, 0) == 0 else {
            throw DeliveryError(String(localized: "未能确认测速文件已清理，请检查磁盘 · \(name)"))
        }
        guard closed == 0 else { throw DeliveryError(String(localized: "磁盘读写出错，请先检查设备")) }
        return try result.get()
    }

    private static func measure(_ io: FileIO, fd: Int32, name: String, length: Int, writing: Bool,
                                progress: (Sample) -> Void) throws -> Sample {
        let uncached = fcntl(fd, F_NOCACHE, 1) == 0
        let data = UnsafeMutableRawPointer.allocate(byteCount: chunk * 2, alignment: 16384)
        defer { data.deallocate() }
        if writing { arc4random_buf(data, chunk) }
        let read = data + chunk
        let clock = ProcessInfo.processInfo
        var written: Double?
        var last = 0.0
        func sample(_ offset: Int, write: Double?, read: Double?) -> Sample {
            Sample(fraction: Double(offset) / Double(writing ? length * 2 : length),
                   write: write, read: read, uncached: uncached, bytes: length)
        }
        for write in (writing ? [true, false] : [false]) {
            let start = clock.systemUptime
            for offset in stride(from: 0, to: length, by: chunk) {
                try Task.checkCancellation()
                let count = min(chunk, length - offset)
                if writing { data.storeBytes(of: offset, as: Int.self) }
                if write {
                    try io.save(fd, data, Int64(offset), count, name)
                } else {
                    try io.load(fd, read, Int64(offset), count, name)
                    if writing && memcmp(data, read, count) != 0 {
                        throw DeliveryError(String(localized: "测速数据回读不一致，请检查磁盘。"))
                    }
                }
                let now = clock.systemUptime
                if now - last >= 0.10 {
                    let speed = Double(offset + count) / max(0.000001, now - start)
                    progress(sample(offset + count + (write || !writing ? 0 : length),
                                    write: write ? speed : written, read: write ? nil : speed))
                    last = now
                }
            }
            if write && fsync(fd) != 0 { throw DeliveryError.posix(name) }
            let speed = Double(length) / max(0.000001, clock.systemUptime - start)
            if !write { return sample(writing ? length * 2 : length, write: written, read: speed) }
            written = speed
        }
        throw DeliveryError(String(localized: "磁盘读写出错，请先检查设备"))
    }
}
