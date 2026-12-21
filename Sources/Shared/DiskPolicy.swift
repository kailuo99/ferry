import Foundation

enum AccessMode: String, CaseIterable, Codable, Sendable {
    case readOnly, addOnly, readWrite
    var title: String {
        switch self {
        case .readOnly: return String(localized: "只读")
        case .addOnly: return String(localized: "仅新增")
        case .readWrite: return String(localized: "读写")
        }
    }
    var symbol: String {
        switch self {
        case .readOnly: return "lock"
        case .addOnly: return "lock.shield"
        case .readWrite: return "pencil"
        }
    }
}

/// Stable across name, port and BSD index changes. A block-for-block clone shares this identity.
struct VolumeKey: Codable, Hashable, Sendable {
    let serial: UInt64
    let capacity: UInt64
    var isUsable: Bool { serial != 0 && serial != .max && capacity > 0 }
    var value: String { String(serial, radix: 16) + "-" + String(capacity, radix: 16) }
    var uuid: UUID {
        let id = String(format: "%016llx", serial)
        return UUID(uuidString: "51444E54-4653-4E54-\(id.prefix(4))-\(id.suffix(12))")!
    }
}

struct MountReceipt: Codable, Sendable, Equatable {
    let bsd: String
    let key: VolumeKey
    let instance: UUID
    let date: Date
    let mode: AccessMode
    let reason: Int
    let dirty: Bool
    let hibernated: Bool
    let logClean: Bool
    var exclusiveStaging: Bool? = nil
    var storage: StorageKind? = nil
    // Older receipts didn't distinguish an OS read-only request from a preference.
    var systemReadOnly: Bool? = nil
    var driverBuild: String? = nil

    var warning: String? {
        if hibernated || reason == 4 { return String(localized: "Windows 仍处于休眠状态。请返回 Windows 完全关机后重新接入。") }
        if !logClean || reason == 5 { return String(localized: "NTFS 日志尚未提交。请在 Windows 检查磁盘后安全弹出。") }
        #if FERRY_APP_STORE
        if dirty || reason == 3 { return String(localized: "此卷的 NTFS 状态需要由 Windows 处理。") }
        #else
        if dirty || reason == 3 { return String(localized: "上次未正常卸载。可在本机检查并修复副本，原盘保持只读。") }
        #endif
        switch reason {
        case 2: return String(localized: "设备或系统限制了写入。请检查写保护开关。")
        case 6: return String(localized: "此卷的 NTFS 状态需要由 Windows 处理。")
        case 7: return String(localized: "检测到磁盘错误，已停止写入。请先备份文件。")
        case 8: return String(localized: "无法独占此盘的写入权限。请检查是否接入了相同的克隆卷。")
        default: return nil
        }
    }

    var canInspectCopy: Bool {
        mode == .readOnly && logClean && !hibernated && ![4, 5, 6, 8].contains(reason)
    }
}

/// Files are local, atomic and per-volume. The driver never infers trust from a mount path.
struct PolicyStore: Sendable {
    let directory: URL
    static let shared: PolicyStore? = {
        guard let name = Bundle.main.object(forInfoDictionaryKey: "QDSuite") as? String,
            let group = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: name)
        else { return nil }
        return PolicyStore(directory: group.appendingPathComponent("Policy", isDirectory: true))
    }()

    fileprivate func prepareDirectory() throws {
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
    }

    private func save<T: Encodable>(_ value: T, to filename: String) throws {
        try prepareDirectory()
        try JSONEncoder().encode(value).write(
            to: directory.appendingPathComponent(filename), options: .atomic)
    }
    private func load<T: Decodable>(_ type: T.Type, _ filename: String) -> T? {
        guard let d = try? Data(contentsOf: directory.appendingPathComponent(filename)) else { return nil }
        return try? JSONDecoder().decode(type, from: d)
    }

    func set(_ mode: AccessMode, for key: VolumeKey) throws {
        guard key.isUsable else { throw POSIXError(.EINVAL) }
        try save(mode, to: key.value + ".json")
    }
    /// Only a genuinely absent preference can take the default. In particular
    /// never turn corrupt JSON, a dangling link or a permission failure into RW.
    func preference(for key: VolumeKey) throws -> AccessMode? {
        guard key.isUsable else { throw POSIXError(.EINVAL) }
        let url = directory.appendingPathComponent(key.value + ".json")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            (1...256).contains(info.st_size)
        else { throw POSIXError(.EINVAL) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try file.read(upToCount: 257), data.count == info.st_size else {
            throw POSIXError(.EIO)
        }
        return try JSONDecoder().decode(AccessMode.self, from: data)
    }

    func access(for key: VolumeKey, defaultMode: AccessMode = .readWrite) -> AccessMode {
        do { return try preference(for: key) ?? defaultMode }
        catch { return .readOnly }
    }

    func restore(_ previous: AccessMode?, for key: VolumeKey, replacing mode: AccessMode) throws {
        guard try preference(for: key) == mode else { return }
        if let previous { try set(previous, for: key) }
        else { try FileManager.default.removeItem(at: directory.appendingPathComponent(key.value + ".json")) }
    }
    func publish(_ status: MountReceipt) throws {
        guard Self.isDeviceID(status.bsd) else { throw POSIXError(.EINVAL) }
        try save(status, to: status.bsd + ".mounted")
    }
    func receipt(_ bsd: String) -> MountReceipt? {
        guard Self.isDeviceID(bsd), let r = load(MountReceipt.self, bsd + ".mounted"),
            r.bsd == bsd, r.date >= Date(timeIntervalSinceNow: -ProcessInfo.processInfo.systemUptime - 30)
        else { return nil }
        return r
    }
    func remove(_ bsd: String, instance: UUID) {
        guard receipt(bsd)?.instance == instance else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(bsd + ".mounted"))
    }
    static func isDeviceID(_ bsd: String) -> Bool {
        bsd.range(of: #"^disk[0-9]+(s[0-9]+)*$"#, options: .regularExpression) != nil
    }
}

/// A simultaneous clone has the same serial and capacity. Serialize write
/// permission across extension processes. The kernel releases this file lock
/// even if an extension is killed without a matching deactivate callback.
final class WriteLease {
    private let fd: Int32
    init?(store: PolicyStore, key: VolumeKey) {
        guard key.isUsable else { return nil }
        // The first clean disk can acquire the lease before publishing any receipt.
        do { try store.prepareDirectory() } catch { return nil }
        let path = store.directory.appendingPathComponent(key.value + ".lease").path
        let descriptor = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        fd = descriptor
    }
    deinit { close(fd) }
}

/// On 26.x and 27.0–27.2 FSKit rejects renamex_np flags before they reach
/// a filesystem. Only our own authenticated volume uses plain renameat for
/// these names. Its FSKit callback always takes the no-replace core path.
enum StagingName {
    static func make(_ uuid: UUID, _ index: Int) -> String { "QD-\(uuid.uuidString)-\(index).partial" }
    static func recognizes(_ s: String) -> Bool {
        guard s.hasPrefix("QD-"), s.hasSuffix(".partial") else { return false }
        let name = s.dropFirst(3).dropLast(8)
        guard name.utf8.count >= 38, name.dropFirst(36).first == "-",
            UUID(uuidString: String(name.prefix(36))) != nil
        else { return false }
        let digits = name.dropFirst(37)
        return !digits.isEmpty && digits.utf8.allSatisfy { (48...57).contains($0) }
    }
}
