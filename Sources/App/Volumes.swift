import DiskArbitration
import Foundation
import IOKit

struct Drive: Identifiable, Equatable, Sendable {
    let id: UInt64  // IOMedia generation, changes on unplug even if diskXsY is reused
    let bsd: String
    let physical: String
    let root: URL
    let label: String
    let model: String
    let bus: String
    let fs: String
    let total: Int64
    let free: Int64
    let kernelReadOnly: Bool
    let hardwareReadOnly: Bool
    let receipt: MountReceipt?
    let siblings: Int
    var browsable = true
    var volumeUUID: UUID?
    var volumeType: String?
    var isImage: Bool { bus == "Virtual Interface" || model == "Disk Image" }
    var isNTFS: Bool { Self.recognizesNTFS(fs) }
    var format: String {
        switch fs {
        case "exfat": "exFAT"
        case "msdos": ["FAT32", "FAT16", "FAT12"].first { volumeType?.contains($0) == true } ?? "FAT"
        case "apfs": "APFS"
        case "hfs": "HFS+"
        default: isNTFS ? "NTFS" : fs.uppercased()
        }
    }
    var canInspect: Bool { isNTFS && mode == .readOnly && receipt?.canInspectCopy != false && !unconfirmed }
    var handled: Bool { fs == "qdntfs" }
    var native: Bool { fs == "ntfs" }
    var omi: Bool { fs == "omni_ntfs" }
    var unconfirmed: Bool {
        handled && !hardwareReadOnly && !kernelReadOnly && receipt?.key.isUsable != true
    }
    var accessTitle: String { unconfirmed ? String(localized: "待确认") : mode.title }
    var mode: AccessMode {
        if kernelReadOnly || hardwareReadOnly { return .readOnly }
        if handled {
            guard let receipt, receipt.key.isUsable, receipt.warning == nil,
                receipt.systemReadOnly != true else { return .readOnly }
            return receipt.mode
        }
        return .readWrite
    }
    var editable: Bool {
        handled && !hardwareReadOnly && receipt?.key.isUsable == true && receipt?.warning == nil
    }

    static func recognizesNTFS(_ kind: String) -> Bool {
        ["ntfs", "qdntfs", "ntfs3g", "ufsd_ntfs", "tuxera_ntfs", "ttntfs", "ntfs4mac",
         "ntfstool", "omni_ntfs", "ms_ntfs"].contains(kind)
    }
    static func recognizes(_ kind: String) -> Bool {
        ["exfat", "msdos", "apfs", "hfs"].contains(kind) || recognizesNTFS(kind)
    }

    /// Never change a third-party mount, a disk image, a protected session
    /// or a volume deliberately mounted out of sight by another application.
    func defaultAction(policy: PolicyStore) -> DefaultAction? {
        guard isNTFS, browsable, !hardwareReadOnly, !bus.isEmpty, !isImage,
            mode == .readOnly else { return nil }
        if native && kernelReadOnly { return .remount }
        // FSKit may not have been able to determine the physical location.
        // Here Disk Arbitration has identified this volume as external.
        guard editable, let receipt, receipt.systemReadOnly == false, receipt.reason == 1,
            receipt.mode == .readOnly else { return nil }
        do { return try policy.preference(for: receipt.key) == nil ? .requestWrite : nil }
        catch { return nil }
    }

    enum DefaultAction: Equatable { case remount, requestWrite }

    func sameMount(as other: Drive) -> Bool {
        id == other.id && bsd == other.bsd && physical == other.physical && root == other.root
            && fs == other.fs && volumeUUID == other.volumeUUID
            && mode == other.mode && hardwareReadOnly == other.hardwareReadOnly
            && kernelReadOnly == other.kernelReadOnly && browsable == other.browsable
            && receipt?.instance == other.receipt?.instance && receipt?.key == other.receipt?.key
            && receipt?.warning == other.receipt?.warning && receipt?.systemReadOnly == other.receipt?.systemReadOnly
    }

    static func registryID(_ disk: DADisk) -> UInt64? {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(media, &id) == KERN_SUCCESS ? id : nil
    }

    // A synthesized APFS whole disk sits above its physical store. Count other
    // mounts on both layers, including hidden volumes and non-APFS partitions.
    private static func backingDisk(_ container: String) -> String? {
        guard let match = IOBSDNameMatching(kIOMainPortDefault, 0, container) else { return nil }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, match)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        var parents: io_iterator_t = 0
        let flags = IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively)
        guard IORegistryEntryCreateIterator(media, kIOServicePlane, flags, &parents) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(parents) }
        var devices = Set<String>()
        while true {
            let entry = IOIteratorNext(parents)
            if entry == 0 { break }
            defer { IOObjectRelease(entry) }
            guard IOObjectConformsTo(entry, "IOMedia") != 0,
                IORegistryEntryCreateCFProperty(entry, "Whole" as CFString, nil, 0)?.takeRetainedValue() as? Bool == true,
                let name = IORegistryEntryCreateCFProperty(entry, "BSD Name" as CFString, nil, 0)?.takeRetainedValue() as? String,
                PolicyStore.isDeviceID(name) else { continue }
            devices.insert(name)
        }
        return devices.count == 1 ? devices.first : nil
    }

    static func list(policy: PolicyStore? = .shared, includingImages: Bool = false) -> [Drive] {
        // The partition type "Windows_NTFS" is also used for exFAT. Ask the
        // mounted VFS first. Do not scan other volumes or open device nodes.
        guard let session = DASessionCreate(nil) else { return [] }
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
        guard let mounts, count > 0 else { return [] }
        defer { Darwin.free(mounts) }
        func str<T>(_ v: T) -> String {
            withUnsafeBytes(of: v) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        let table = UnsafeBufferPointer(start: mounts, count: Int(count))
        var containers = Set<String>()
        let parents = table.compactMap { fs -> String? in
            let path = str(fs.f_mntfromname)
            guard path.hasPrefix("/dev/disk") else { return nil }
            let parent = "disk" + path.dropFirst(9).prefix(while: { $0.isNumber })
            if str(fs.f_fstypename) == "apfs" { containers.insert(parent) }
            return parent
        }
        let stores = Dictionary(uniqueKeysWithValues: containers.compactMap { container in
            backingDisk(container).map { (container, $0) }
        })
        let counts = Dictionary(grouping: parents, by: { stores[$0] ?? $0 }).mapValues(\.count)
        return table.compactMap { fs in
            let kind = str(fs.f_fstypename).lowercased()
            guard recognizes(kind) else { return nil }
            let path = str(fs.f_mntonname)
            guard path.hasPrefix("/Volumes/") else { return nil }
            let root = URL(fileURLWithPath: path, isDirectory: true)
            guard let disk = DADiskCreateFromVolumePath(nil, session, root as CFURL),
                let desc = DADiskCopyDescription(disk) as NSDictionary?,
                let name = DADiskGetBSDName(disk), let id = registryID(disk),
                let whole = DADiskCopyWholeDisk(disk), let device = DADiskGetBSDName(whole)
            else { return nil }
            let bus = desc[kDADiskDescriptionDeviceProtocolKey] as? String ?? ""
            let model = (desc[kDADiskDescriptionDeviceModelKey] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let browsable = fs.f_flags & UInt32(MNT_DONTBROWSE) == 0
            if bus == "Virtual Interface" || model == "Disk Image" {
                guard bus == "Virtual Interface", model == "Disk Image",
                    includingImages || recognizesNTFS(kind) else { return nil }
            } else {
                // The SD reader itself can be built in. Only removable media
                // on that bus qualify, never internal system or data volumes.
                let card = bus == "Secure Digital" && desc[kDADiskDescriptionMediaRemovableKey] as? Bool == true
                guard desc[kDADiskDescriptionDeviceInternalKey] as? Bool == false || card,
                    browsable || recognizesNTFS(kind) else { return nil }
            }
            let bsd = String(cString: name)
            let wholeName = String(cString: device)
            let parent = stores[wholeName] ?? wholeName
            if !recognizesNTFS(kind) || kind == "ntfs" || kind == "qdntfs" {
                guard str(fs.f_mntfromname) == "/dev/\(bsd)" else { return nil }
            }
            let size = (desc[kDADiskDescriptionMediaSizeKey] as? NSNumber)?.uint64Value
            var status = kind == "qdntfs" ? policy?.receipt(bsd) : nil
            // The BSD number and even partition size can be reused on hot-plug.
            let value = desc[kDADiskDescriptionVolumeUUIDKey]
            var uuid = value as? UUID
            if let value, CFGetTypeID(value as CFTypeRef) == CFUUIDGetTypeID() {
                uuid = UUID(uuidString: CFUUIDCreateString(nil, (value as! CFUUID)) as String)
            }
            if let receipt = status {
                if receipt.key.capacity != size || receipt.key.uuid != uuid { status = nil }
            }
            let siblings = kind == "apfs" && stores[wholeName] == nil ? -1 : (counts[parent] ?? 0) - 1
            let label = (desc[kDADiskDescriptionVolumeNameKey] as? String) ?? root.lastPathComponent
            let bytes = Int64(fs.f_bsize)
            return Drive(
                id: id, bsd: bsd, physical: parent, root: root, label: label,
                model: model, bus: bus,
                fs: kind, total: Int64(fs.f_blocks) * bytes, free: Int64(fs.f_bavail) * bytes,
                kernelReadOnly: fs.f_flags & UInt32(MNT_RDONLY) != 0,
                hardwareReadOnly: (desc[kDADiskDescriptionMediaWritableKey] as? Bool) != true,
                receipt: status, siblings: siblings, browsable: browsable, volumeUUID: uuid,
                volumeType: desc[kDADiskDescriptionVolumeTypeKey] as? String)
        }.sorted { $0.bsd < $1.bsd }
    }
}

private final class DiskReply {
    let result: CheckedContinuation<Void, Error>
    let action: String
    init(_ result: CheckedContinuation<Void, Error>, _ action: String) {
        self.result = result
        self.action = action
    }
    static let finish: DADiskMountCallback = { _, failure, ctx in
        guard let ctx else { return }
        let handler = Unmanaged<DiskReply>.fromOpaque(ctx).takeRetainedValue()
        if let failure {
            let code = DADissenterGetStatus(failure)
            let why = code == kDAReturnBusy ? String(localized: "有文件正在使用，请关闭后再试。") : String(localized: "请检查连接或重新插入磁盘。")
            handler.result.resume(throwing: DeliveryError(String(localized: "\(handler.action)失败。\(why)（\(Int(code))）")))
        } else {
            handler.result.resume()
        }
    }
}

/// Use unforced Disk Arbitration operations on the exact media object selected by the user.
/// No shell, no root helper, no global mount policy changes.
enum DriveAction {
    static func change(_ drive: Drive, eject: Bool) async throws {
        guard eject || drive.native || drive.handled, let session = DASessionCreate(nil),
            let disk = DADiskCreateFromBSDName(nil, session, drive.bsd),
            Drive.registryID(disk) == drive.id,
            let whole = DADiskCreateFromBSDName(nil, session, drive.physical),
            let wholeID = Drive.registryID(whole),
            let valid = Drive.list(includingImages: drive.isImage).first(where: { $0.sameMount(as: drive) })
        else {
            throw DeliveryError(String(localized: "磁盘连接已改变，请重新选择。"))
        }
        if eject && valid.siblings != 0 { throw DeliveryError(String(localized: "同一设备还有其他分区，请从访达弹出整个设备。")) }
        let queue = DispatchQueue(label: "org.example.ferry.disk-actions")
        DASessionSetDispatchQueue(session, queue)
        defer { DASessionSetDispatchQueue(session, nil) }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            DADiskUnmount(
                disk, DADiskUnmountOptions(kDADiskUnmountOptionDefault), DiskReply.finish,
                Unmanaged.passRetained(DiskReply(c, String(localized: "卸载"))).toOpaque())
        }
        guard let physical = DADiskCreateFromBSDName(nil, session, drive.physical),
            Drive.registryID(physical) == wholeID,
            let current = DADiskCreateFromBSDName(nil, session, drive.bsd),
            Drive.registryID(current) == drive.id else { throw DeliveryError(String(localized: "磁盘已断开。")) }
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let ctx = Unmanaged.passRetained(DiskReply(c, eject ? String(localized: "弹出") : String(localized: "重新挂载"))).toOpaque()
                if eject {
                    DADiskEject(whole, DADiskEjectOptions(kDADiskEjectOptionDefault), DiskReply.finish, ctx)
                } else if drive.browsable {
                    DADiskMount(current, nil, DADiskMountOptions(kDADiskMountOptionDefault), DiskReply.finish, ctx)
                } else {
                    mount(current, options: ["nobrowse"], context: ctx)
                }
            }
        } catch {
            // If an automatic handoff failed after unmounting, try to leave
            // the same device accessible read-only. Never force a mount.
            guard !eject, Drive.registryID(current) == drive.id,
                let desc = DADiskCopyDescription(current) as NSDictionary?,
                desc[kDADiskDescriptionVolumePathKey] == nil else { throw error }
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                let ctx = Unmanaged.passRetained(DiskReply(c, String(localized: "恢复只读挂载"))).toOpaque()
                mount(current, options: drive.browsable ? ["rdonly"] : ["rdonly", "nobrowse"], context: ctx)
            }
            throw DeliveryError(String(localized: "未能切换访问方式，已恢复只读挂载。"))
        }
    }

    private static func mount(_ disk: DADisk, options: [String], context: UnsafeMutableRawPointer) {
        let values = options.map { $0 as CFString }
        withExtendedLifetime(values) {
            var args: [Unmanaged<CFString>?] = values.map { .passUnretained($0) } + [nil]
            DADiskMountWithArguments(disk, nil, 0, DiskReply.finish, context, &args)
        }
    }
}
