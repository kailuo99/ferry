import Darwin
import DiskArbitration
import Foundation

/// Only for an explicit recovery action on a read-only NTFS volume. Never
/// asks for write access and never accepts a caller-supplied device path.
enum DriveCapture {
    private static let changed = DeliveryError(String(localized: "磁盘身份或挂载状态发生变化，已停止。"))
    private final class Reply {
        var success = false
        let done = DispatchSemaphore(value: 0)
    }
    private static func unmount(_ disk: DADisk, session: DASession) throws {
        let state = Reply()
        DASessionSetDispatchQueue(session, DispatchQueue(label: "org.example.ferry.recovery.unmount"))
        defer { DASessionSetDispatchQueue(session, nil) }
        DADiskUnmount(
            disk, DADiskUnmountOptions(kDADiskUnmountOptionDefault),
            { _, error, ctx in
                guard let ctx else { return }
                let result = Unmanaged<Reply>.fromOpaque(ctx).takeRetainedValue()
                result.success = error == nil
                result.done.signal()
            }, Unmanaged.passRetained(state).toOpaque())
        state.done.wait()
        if !state.success { throw DeliveryError(String(localized: "磁盘正在使用或无法安全卸载，请关闭占用文件后重试。")) }
    }

    private static func matching(_ drive: Drive, unmounted: Bool) throws -> Int64 {
        guard drive.isNTFS, let session = DASessionCreate(nil), let disk = DADiskCreateFromBSDName(nil, session, drive.bsd),
            Drive.registryID(disk) == drive.id, let desc = DADiskCopyDescription(disk) as NSDictionary?,
            let size = (desc[kDADiskDescriptionMediaSizeKey] as? NSNumber)?.int64Value, size > 0,
            let whole = DADiskCopyWholeDisk(disk), let bsd = DADiskGetBSDName(whole),
            String(cString: bsd) == drive.physical,
            drive.receipt.map({ $0.key.capacity == size }) ?? true
        else { throw changed }
        if unmounted {
            var storage: UnsafeMutablePointer<statfs>?
            let n = getmntinfo_r_np(&storage, MNT_NOWAIT)
            guard n > 0, let storage else { throw changed }
            defer { free(storage) }
            for entry in UnsafeBufferPointer(start: storage, count: Int(n)) {
                let from = withUnsafeBytes(of: entry.f_mntfromname) {
                    String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
                }
                if from == "/dev/" + drive.bsd || from == "/dev/r" + drive.bsd { throw changed }
            }
        }
        return size
    }

    static func requiredSpace(_ drive: Drive) throws -> Int64 { try matching(drive, unmounted: false) }

    static func attachReadOnly(_ image: URL, expected: FileStamp) throws -> Drive {
        guard image.pathExtension == "img", !expected.directory, try FileStamp.read(image) == expected else {
            throw DeliveryError(String(localized: "修复镜像已改变，请重新核验。"))
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        task.arguments = ["image", "attach", "--readOnly", "--plist", image.path]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        try task.run()
        let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
        task.waitUntilExit()
        guard task.terminationStatus == 0,
            let result = try? PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any],
            let entries = result["system-entities"] as? [[String: Any]]
        else { throw DeliveryError(String(localized: "未能只读挂载修复镜像。请检查镜像文件和系统扩展。")) }
        let ids = Set(
            entries.compactMap { ($0["dev-entry"] as? String)?.split(separator: "/").last.map(String.init) })
        guard
            let drive = Drive.list().first(where: {
                $0.isNTFS && ids.contains($0.bsd) && $0.bus == "Virtual Interface" && $0.model == "Disk Image"
                    && $0.kernelReadOnly && $0.hardwareReadOnly
            })
        else { throw DeliveryError(String(localized: "未确认只读挂载状态，请在磁盘工具中检查。")) }
        return drive
    }

    static func read(_ drive: Drive, copy: (Int32, Int64) throws -> Void) throws {
        guard PolicyStore.isDeviceID(drive.bsd), drive.canInspect,
            let live = Drive.list().first(where: { $0.sameMount(as: drive) }),
            live.root == drive.root, live.mode == .readOnly,
            live.receipt?.instance == drive.receipt?.instance,
            live.receipt?.canInspectCopy != false,
            live.kernelReadOnly || (live.handled && live.receipt?.mode == .readOnly),
            let session = DASessionCreate(nil), let disk = DADiskCreateFromBSDName(nil, session, drive.bsd),
            Drive.registryID(disk) == drive.id
        else { throw changed }
        let size = try matching(drive, unmounted: false)
        try Task.checkCancellation()
        try unmount(disk, session: session)
        var failure: Error?
        do {
            try Task.checkCancellation()
            guard try matching(drive, unmounted: true) == size else { throw changed }
            let path = "/dev/r" + drive.bsd
            let fd = try openDevice(path)
            defer { close(fd) }
            var source = stat()
            var node = stat()
            guard fstat(fd, &source) == 0, lstat(path, &node) == 0, source.st_mode & S_IFMT == S_IFCHR,
                node.st_rdev == source.st_rdev, fcntl(fd, F_GETFL) & O_ACCMODE == O_RDONLY,
                try matching(drive, unmounted: true) == size
            else { throw changed }
            try copy(fd, size)
            guard try matching(drive, unmounted: true) == size else { throw changed }
        } catch { failure = error }
        guard try matching(drive, unmounted: true) == size else { throw changed }
        let remount = Process()
        remount.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        remount.arguments = ["mount", "readOnly", drive.bsd]
        remount.standardOutput = FileHandle.nullDevice
        remount.standardError = FileHandle.nullDevice
        try remount.run()
        remount.waitUntilExit()
        if remount.terminationStatus != 0 {
            throw DeliveryError(String(localized: "无法重新只读挂载。请重新接入原磁盘。"))
        }
        if let failure { throw failure }
    }

    private static func openDevice(_ path: String) throws -> Int32 {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        if fd >= 0 { return fd }
        guard errno == EACCES || errno == EPERM else { throw DeliveryError.posix(String(localized: "只读设备")) }
        var ends = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw DeliveryError.posix(String(localized: "授权通道")) }
        defer { close(ends[0]) }
        let child = FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)
        let auth = Process()
        auth.executableURL = URL(fileURLWithPath: "/usr/libexec/authopen")
        auth.arguments = ["-stdoutpipe", path]
        auth.standardOutput = child
        auth.standardInput = FileHandle.nullDevice
        auth.standardError = FileHandle.nullDevice
        try auth.run()
        try child.close()
        defer { auth.waitUntilExit() }
        return try receiveReadOnlyDescriptor(ends[0])
    }

    static func receiveReadOnlyDescriptor(_ socket: Int32) throws -> Int32 {
        let denied = DeliveryError(String(localized: "未取得只读访问权限。磁盘不会被修改。"))
        return try withUnsafeTemporaryAllocation(byteCount: 128, alignment: 8) { control in
            var message = msghdr()
            message.msg_control = control.baseAddress
            message.msg_controllen = socklen_t(control.count)
            let n = withUnsafeTemporaryAllocation(byteCount: 16, alignment: 8) { bytes in
                var vector = iovec(iov_base: bytes.baseAddress, iov_len: bytes.count)
                return withUnsafeMutablePointer(to: &vector) {
                    message.msg_iov = $0
                    message.msg_iovlen = 1
                    return recvmsg(socket, &message, 0)
                }
            }
            let offset = (MemoryLayout<cmsghdr>.size + 3) & ~3  // Darwin CMSG_DATA alignment
            guard n >= 0, message.msg_controllen >= offset + 4, message.msg_flags & MSG_CTRUNC == 0 else {
                throw denied
            }
            let header = control.load(as: cmsghdr.self)
            guard header.cmsg_level == SOL_SOCKET, header.cmsg_type == SCM_RIGHTS,
                header.cmsg_len == offset + 4
            else { throw denied }
            let fd = control.loadUnaligned(fromByteOffset: offset, as: Int32.self)
            guard fd >= 0, fcntl(fd, F_GETFL) & O_ACCMODE == O_RDONLY, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
            else {
                if fd >= 0 { close(fd) }
                throw denied
            }
            return fd
        }
    }
}
