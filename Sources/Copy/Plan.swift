import Darwin
import Foundation

struct DeliveryError: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }

    // Capture errno before a localized file label can trigger a resource lookup.
    static func posix(_ file: @autoclosure () -> String, code: Int32 = errno) -> Self {
        let explanation: String
        switch code {
        case ENOSPC, EDQUOT: explanation = String(localized: "空间不足，请释放空间后继续")
        case EROFS: explanation = String(localized: "磁盘处于只读模式")
        case EEXIST: explanation = String(localized: "目标已存在，已保留原文件")
        case ELOOP: explanation = String(localized: "检测到符号链接，已停止")
        case ENXIO, ENODEV, ESTALE: explanation = String(localized: "磁盘连接已断开，请重新接入原盘")
        case EPERM, EACCES: explanation = String(localized: "访问受限，请检查文件权限或磁盘保护模式")
        case EIO: explanation = String(localized: "磁盘读写出错，请先检查设备")
        default: explanation = String(cString: strerror(code))
        }
        return Self("\(explanation) · \(file())")
    }
}

// Foundation shortens /private/var/... back to /var/... after resolving symlinks.
// Resolve the initial selection once, then keep O_NOFOLLOW_ANY for all later opens.
func canonical(_ url: URL) throws -> URL {
    guard url.isFileURL else { throw DeliveryError(String(localized: "需要本地文件。")) }
    let stamp = try FileStamp.read(url)
    guard let ptr = realpath(url.path, nil) else { throw DeliveryError.posix(url.path) }
    defer { free(ptr) }
    return URL(fileURLWithFileSystemRepresentation: ptr, isDirectory: stamp.directory, relativeTo: nil)
}

struct FileStamp: Codable, Equatable, Sendable {
    let inode: UInt64
    let size: Int64
    let time: Int
    let nanos: Int
    let directory: Bool

    init(_ info: stat, name: String) throws {
        let type = info.st_mode & S_IFMT
        guard type == S_IFREG || type == S_IFDIR else {
            throw DeliveryError(String(localized: "暂不交付链接或特殊文件 · \(name)"))
        }
        inode = info.st_ino
        directory = type == S_IFDIR
        size = directory ? 0 : info.st_size
        time = info.st_mtimespec.tv_sec
        nanos = info.st_mtimespec.tv_nsec
    }

    static func read(_ url: URL) throws -> Self { try read(url.path) }
    static func read(_ path: String) throws -> Self {
        var v = stat()
        guard lstat(path, &v) == 0 else { throw DeliveryError.posix(path) }
        return try Self(v, name: path)
    }
}

enum Windows {
    private static let invalid = CharacterSet(charactersIn: "<>:\"/\\|?*").union(
        .init(charactersIn: "\u{0}"..."\u{1F}"))
    private static let devices: Set<String> = ["AUX", "PRN", "NUL", "CON", "CONIN$", "CONOUT$"]
    private static let endings = CharacterSet(charactersIn: " .")
    static func key(_ s: String) -> String {
        // Swift strings compare canonically. Keep the original normalization
        // before uppercasing non-ASCII (the order can affect case folding).
        if s.utf8.allSatisfy({ $0 < 128 }) { return s.uppercased() }
        return s.precomposedStringWithCanonicalMapping.uppercased()
    }
    static func isReserved(_ s: String) -> Bool {
        // A device name must start with A, C, L, N or P after trimming.
        // Preserve full Unicode case/whitespace handling for the other cases.
        if let c = s.utf8.first, c > 32 && c < 128, !"aclnp".utf8.contains(c | 32) { return false }
        // Only the part before the first dot can be a device name.
        // Avoid a Foundation trim and case conversion for common long stems.
        let bytes = s.utf8.prefix(while: { $0 != 46 })
        if bytes.count > 7, bytes.allSatisfy({ $0 > 32 && $0 < 128 }) { return false }
        let stem = key(String(s.prefix { $0 != "." }).trimmingCharacters(in: .whitespaces))
        if devices.contains(stem) { return true }
        return stem.count == 4 && (stem.hasPrefix("LPT") || stem.hasPrefix("COM"))
            && "123456789¹²³".contains(stem.last!)
    }

    static func legal(_ name: String) -> String {
        // Most camera filenames need no Unicode conversion or replacement.
        // Use the same device-name check even for otherwise clean ASCII.
        if let last = name.utf8.last, last != 32, last != 46,
           name.utf8.allSatisfy({ byte in
               switch byte {
               case 0...31, 34, 42, 47, 58, 60, 62, 63, 92, 124, 128...255: false
               default: true
               }
           }) {
            return isReserved(name) ? "_" + name : name
        }
        var s = name.precomposedStringWithCanonicalMapping
        if s.rangeOfCharacter(from: invalid) != nil {
            s = s.components(separatedBy: invalid).joined(separator: "_")
        }
        while let last = s.unicodeScalars.last, endings.contains(last) { s.unicodeScalars.removeLast() }
        if s.isEmpty { return "_" }
        return isReserved(s) ? "_" + s : s
    }

    /// Both common macOS byte limits and the Windows UTF-16 component limit are respected.
    static func fitted(_ name: String, suffix: String, limit: Int, portable: Bool = true) -> String {
        let maxUnits = max(24, min(255, limit))
        if suffix.isEmpty && name.utf8.count <= 255 && name.utf16.count <= maxUnits { return name }
        let ext = (name as NSString).pathExtension
        let tail = suffix + ((ext.isEmpty || ext.utf8.count > 16) ? "" : "." + ext)
        var stem = tail == suffix ? name : String(name.dropLast(ext.count + 1))
        while !stem.isEmpty
            && (stem.utf8.count + tail.utf8.count > 255 || stem.utf16.count + tail.utf16.count > maxUnits)
        { stem.removeLast() }
        let result = (stem.isEmpty ? "_" : stem) + tail
        return portable ? legal(result) : result
    }

    struct Scope {
        var taken: Set<String>
        private var next: [String: Int] = [:]
        private let portable: Bool
        private let caseSensitive: Bool
        init(_ existing: [String] = [], portable: Bool = true, caseSensitive: Bool = false) {
            self.portable = portable
            self.caseSensitive = caseSensitive && !portable
            taken = Set(minimumCapacity: existing.count)
            for name in existing { taken.insert(key(for: portable ? Windows.legal(name) : name)) }
        }

        private func key(for name: String) -> String { caseSensitive ? name : Windows.key(name) }

        mutating func allocate(_ original: String, budget: Int) -> String {
            let safe = portable ? Windows.legal(original) : original
            let base = portable ? Windows.fitted(safe, suffix: "", limit: budget) : safe
            let key = key(for: base)
            if taken.insert(key).inserted { return base }
            var index = next[key] ?? 2
            while true {
                let trial = Windows.fitted(safe, suffix: " (\(index))", limit: portable ? budget : 255, portable: portable)
                index += 1
                if taken.insert(self.key(for: trial)).inserted {
                    next[key] = index
                    return trial
                }
            }
        }
    }
}

struct TransferPlan: Codable, Sendable, Identifiable {
    struct Item: Codable, Sendable {
        // Store a path, not a full Foundation URL per directory entry. Earlier
        // JSON jobs encoded file URLs in the same string field.
        let source: String
        var sourcePath: String {
            guard source.hasPrefix("file:"), let old = URL(string: source), old.isFileURL else {
                return source
            }
            return old.path
        }
        var sourceName: String { Self.lastComponent(sourcePath) }
        let stamp: FileStamp
        let root: Int
        let path: String
        let longPath: Bool
        var leaf: String { Self.lastComponent(path) }
        private static func lastComponent(_ path: String) -> String {
            let bytes = path.utf8
            guard let slash = bytes.lastIndex(of: UInt8(ascii: "/")) else { return path }
            return String(decoding: bytes[bytes.index(after: slash)...], as: UTF8.self)
        }
        var renamed: Bool { sourceName != leaf }
    }
    struct Target: Codable, Sendable, Equatable {
        let url: URL
        let identity: String
        let folder: UInt64
        let requiresContainer: Bool

        static let preview = Target()
        private init() {
            self.url = URL(fileURLWithPath: "/", isDirectory: true)
            self.identity = "preview"
            self.folder = 0
            self.requiresContainer = false
        }
        struct Volume {
            let kind: String
            let id: fsid_t
            let cluster: Int64
            let caseSensitive: Bool
            var macNames: Bool { kind == "apfs" || kind == "hfs" }
        }

        init(_ destination: URL, detect: (Volume) -> Void = { _ in }) throws {
            let resolved = try canonical(destination)
            let stamp = try FileStamp.read(resolved)
            guard stamp.directory else { throw DeliveryError(String(localized: "请选择目标文件夹。")) }
            let values = try resolved.resourceValues(forKeys: [
                .volumeUUIDStringKey, .volumeIsReadOnlyKey, .volumeSupportsCaseSensitiveNamesKey,
            ])
            guard values.volumeIsReadOnly != true else { throw DeliveryError(String(localized: "目标磁盘只读，启用写入后再试。")) }
            var fs = statfs()
            guard statfsForPath(resolved.path, &fs) == 0 else { throw DeliveryError.posix(resolved.path) }
            let device = withUnsafeBytes(of: fs.f_mntfromname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            let kind = withUnsafeBytes(of: fs.f_fstypename) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            detect(Volume(kind: kind, id: fs.f_fsid, cluster: Int64(fs.f_bsize),
                          caseSensitive: values.volumeSupportsCaseSensitiveNames == true))
            requiresContainer = kind != "qdntfs" && !hasExclusiveRename(resolved)
            if kind == "qdntfs" {
                let bsd = String(device.split(separator: "/").last ?? "")
                guard let receipt = PolicyStore.shared?.receipt(bsd), receipt.key.isUsable,
                    receipt.mode != .readOnly, receipt.exclusiveStaging == true
                else {
                    throw DeliveryError(String(localized: "磁盘身份或写权限尚未确认。"))
                }
                identity = "ntfs:" + receipt.key.value
            } else if let uuid = values.volumeUUIDString {
                identity = "uuid:" + uuid
            } else {
                identity = "\(kind):\(device):\(fs.f_fsid.val.0):\(fs.f_fsid.val.1)"
            }
            url = resolved
            folder = stamp.inode
        }
    }

    let id: UUID
    let target: Target
    let roots: [String]
    let items: [Item]
    let bytes: Int64
    let files: Int
    let ignored: Int
    let flagged: [Int]?
    // Kept separate from Finder metadata, including in a resumed job.
    var skippedItems: Int? = nil
    // Container paths are part of the resume protocol. Older jobs omit this flag
    // and must keep the original Chinese filenames even after a language change.
    var englishContainer: Bool? = nil
    var isPreview: Bool { target.identity == Target.preview.identity }
    var suggestions: [Item] {
        if let flagged { return flagged.compactMap { items.indices.contains($0) ? items[$0] : nil } }
        return items.filter { $0.renamed || $0.longPath }
    }

    /// Filter the reviewed snapshot, never rescan and silently include new files.
    /// prepare() emits each directory immediately before its entire subtree.
    func skippingIssues() throws -> TransferPlan? {
        guard !isPreview, let flagged, !flagged.isEmpty else { return nil }
        var issues = flagged.makeIterator()
        var nextIssue = issues.next()
        var excluded: String?
        var kept: [Item] = []
        var names: [String] = []
        var size: Int64 = 0
        var count = 0
        for (index, item) in items.enumerated() {
            try Task.checkCancellation()
            let flaggedHere = index == nextIssue
            if flaggedHere { nextIssue = issues.next() }
            if let prefix = excluded {
                if item.path.utf8.starts(with: prefix.utf8) { continue }
                excluded = nil
            }
            if flaggedHere {
                if item.stamp.directory { excluded = item.path + "/" }
                continue
            }
            if item.path == roots[item.root] { names.append(item.path) }
            if !item.stamp.directory {
                count += 1
                size += item.stamp.size
            }
            kept.append(Item(source: item.source, stamp: item.stamp, root: names.count - 1,
                             path: item.path, longPath: false))
        }
        guard !kept.isEmpty, count > 0 || files == 0 else { return nil }
        return TransferPlan(id: id, target: target, roots: names, items: kept, bytes: size,
                            files: count, ignored: ignored, flagged: [], skippedItems: items.count - kept.count,
                            englishContainer: englishContainer)
    }
    var containerName: String {
        (englishContainer == true ? "Copy-" : "轻渡副本-") + id.uuidString.prefix(10)
    }
    var markerName: String {
        let prefix = englishContainer == true ? "Transferring-Do-Not-Eject-" : "传输中-请勿拔出-"
        return prefix + id.uuidString + ".txt"
    }
    var outputDirectory: URL {
        target.requiresContainer
            ? target.url.appendingPathComponent(containerName, isDirectory: true) : target.url
    }
    struct Destinations: Sendable {
        let roots: [String?]
        func path(_ item: Item) -> String {
            guard let root = roots[item.root] else { return item.path }
            return item.under(root)
        }
    }
    func destinations(committed: Int) -> Destinations {
        Destinations(
            roots: roots.indices.map {
                $0 < committed || target.requiresContainer ? nil : StagingName.make(id, $0)
            })
    }

    static func prepare(
        _ input: [URL], to destination: URL?, preferMacNames: Bool = false,
        expectedTarget: Target? = nil,
        cancelled: () -> Bool = { false }
    ) throws -> TransferPlan {
        guard !input.isEmpty else { throw DeliveryError(String(localized: "请选择文件或文件夹。")) }
        let fm = FileManager.default
        var format: Target.Volume?
        let target = try destination.map { try Target($0) { format = $0 } } ?? Target.preview
        if let expectedTarget, target != expectedTarget {
            throw DeliveryError(String(localized: "目标磁盘已改变，请重新选择。"))
        }
        let kind = format?.kind ?? ""
        let cluster = (kind == "msdos" || kind == "exfat") ? max(1, format?.cluster ?? 1) : 1
        let portable = !preferMacNames || format?.macNames != true
        let caseSensitive = !portable && format?.caseSensitive == true
        let volume = try destination?.resourceValues(forKeys: [.volumeURLKey]).volume
        let prefix = target.url.pathComponents.dropFirst(volume?.pathComponents.count ?? 1)
        let base = 3 + prefix.reduce(0) { $0 + $1.utf16.count + 1 } + (target.requiresContainer ? 16 : 0)
        var rootScope = Windows.Scope(
            target.requiresContainer
                ? [] : try destination.map { _ in try fm.contentsOfDirectory(atPath: target.url.path) } ?? [],
            portable: portable, caseSensitive: caseSensitive)
        var entries: [Item] = []
        var flagged: [Int] = []
        var roots: [String] = []
        var bytes: Int64 = 0
        var allocated: Int64 = 0
        var files = 0
        var ignored = 0

        func add(_ original: String, path: String, renamed: Bool, index: Int, measured: FileStamp? = nil)
            throws
        {
            if cancelled() { throw CancellationError() }
            let stamp = try measured ?? FileStamp.read(original)
            let length = portable ? base + path.utf16.count : 0
            if renamed || length >= 260 { flagged.append(entries.count) }
            entries.append(
                Item(
                    source: original, stamp: stamp, root: index, path: path,
                    longPath: length >= 260))
            if !stamp.directory {
                try checkSize(stamp.size, on: kind, path: path)
                guard stamp.size <= Int64.max - bytes else { throw DeliveryError(String(localized: "文件总大小超出支持范围。")) }
                files += 1
                bytes += stamp.size
                if cluster > 1 {
                    allocated = try Self.requiredBytes(after: allocated, adding: stamp.size, cluster: cluster)
                }
                return
            }
            var scope = Windows.Scope(portable: portable, caseSensitive: caseSensitive)
            var children = try DirectoryEntry.read(original, cancelled: cancelled)
            children.sort {
                $0.name.utf8.lexicographicallyPrecedes($1.name.utf8)
            }
            scope.taken.reserveCapacity(children.count)
            let budget = 259 - length - 1
            let relative = path + "/"
            let absolute = original + "/"
            for child in children {
                let name = child.name
                if name == ".DS_Store" {
                    ignored += 1
                    continue
                }
                let leaf = scope.allocate(name, budget: budget)
                try add(
                    absolute + name, path: relative + leaf, renamed: name != leaf,
                    index: index, measured: child.stamp)
            }
        }
        // Finder often hands us thousands of siblings. Once a parent has
        // been resolved, an exact byte match can skip repeated realpath calls.
        // lstat still rejects links, and the actual copy opens O_NOFOLLOW_ANY.
        var resolvedParent: Substring?
        for source in input {
            if cancelled() { throw CancellationError() }
            let path = source.path
            let url: URL
            if let parent = resolvedParent, source.isFileURL,
               let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")), path[..<slash].utf8.elementsEqual(parent.utf8),
               !path.hasSuffix("/."), !path.hasSuffix("/.."), !path.hasSuffix("/") {
                url = source
            } else {
                url = try canonical(source)
                let resolved = url.path
                resolvedParent = resolved.utf8.lastIndex(of: UInt8(ascii: "/")).map { resolved[..<$0] }
            }
            let sourcePath = url.path, name = url.lastPathComponent
            let stamp = try FileStamp.read(sourcePath)
            guard !name.isEmpty, sourcePath != "/" else { throw DeliveryError(String(localized: "请选具体文件或文件夹。")) }
            if destination != nil, stamp.directory {
                var relationship = FileManager.URLRelationship.other
                try fm.getRelationship(&relationship, ofDirectoryAt: url, toItemAt: target.url)
                guard relationship == .other else { throw DeliveryError(String(localized: "目标位置不能放在源文件夹里。")) }
            }
            let rootName = rootScope.allocate(name, budget: 259 - base)
            try add(
                sourcePath, path: rootName, renamed: name != rootName,
                index: roots.count, measured: stamp)
            roots.append(rootName)
        }
        if let free = try destination?.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            .volumeAvailableCapacity,
            Int64(free) < max(bytes, allocated)
        {
            throw DeliveryError(String(localized: "可用空间不足，请更换磁盘。"))
        }
        return TransferPlan(
            id: UUID(), target: target, roots: roots, items: entries, bytes: bytes, files: files,
            ignored: ignored, flagged: flagged,
            englishContainer: target.requiresContainer && Bundle.main.preferredLocalizations.first == "en" ? true : nil)
    }

    // FAT allocates a whole number of clusters per file. Keep the report
    // and progress in logical bytes, even when most of each cluster is unused.
    static func requiredBytes(after total: Int64, adding size: Int64, cluster: Int64) throws -> Int64 {
        let remainder = size % cluster
        let padding = remainder == 0 ? 0 : cluster - remainder
        guard size <= Int64.max - total - padding else {
            throw DeliveryError(String(localized: "文件总大小超出支持范围。"))
        }
        return total + size + padding
    }

    static func checkSize(_ size: Int64, on kind: String, path: String) throws {
        if kind == "msdos" && size > Int64(UInt32.max) {
            throw DeliveryError(String(localized: "FAT 单个文件必须小于 4 GiB，请换用其他格式的磁盘 · \(path)"))
        }
    }
}

extension TransferPlan.Item {
    fileprivate func under(_ root: String) -> String {
        guard let slash = path.utf8.firstIndex(of: UInt8(ascii: "/")) else { return root }
        return root + String(decoding: path.utf8[slash...], as: UTF8.self)
    }
}

func statfsForPath(_ path: String, _ result: inout statfs) -> Int32 {
    let fd = open(path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW_ANY)
    guard fd >= 0 else { return -1 }
    defer { _ = close(fd) }
    return fstatfs(fd, &result)
}

private func hasExclusiveRename(_ url: URL) -> Bool {
    struct VolumeCapabilities {
        var length: UInt32 = 0
        var bits = vol_capabilities_attr_t()
    }
    var attrs = attrlist()
    attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    attrs.volattr = attrgroup_t(ATTR_VOL_INFO | UInt32(ATTR_VOL_CAPABILITIES))
    var info = VolumeCapabilities()
    guard getattrlist(url.path, &attrs, &info, MemoryLayout<VolumeCapabilities>.size, 0) == 0 else {
        return false
    }
    let mask = UInt32(VOL_CAP_INT_RENAME_EXCL)
    return info.bits.valid.1 & mask != 0 && info.bits.capabilities.1 & mask != 0
}
