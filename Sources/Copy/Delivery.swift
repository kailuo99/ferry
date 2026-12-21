import CryptoKit
import Darwin
import Foundation
import os

struct TransferProgress: Sendable {
    enum Phase: Sendable { case copy, verify, validating, publish }
    let phase: Phase
    let file: String
    let bytes: Int64
    let verified: Int64
    let checkedFiles: Int
    let total: Int64
    let files: Int
    let elapsed: TimeInterval
    var phaseElapsed: TimeInterval = 0
    var reusedBytes: Int64 = 0
    var processedFiles = 0

    var bytesPerSecond: Int64? {
        guard phaseElapsed > 0.4, phase == .copy || phase == .verify else { return nil }
        let count = phase == .copy ? bytes - reusedBytes : verified
        guard count > 0 else { return nil }
        return Int64(min(Double(Int64.max).nextDown, Double(count) / phaseElapsed))
    }

    var fraction: Double {
        // The success report follows validation, publication and journal cleanup.
        if total > 0 { return min(0.99, (Double(bytes) + Double(verified)) / (2 * Double(total))) }
        guard files > 0 else { return phase == .publish ? 0.99 : 0 }
        let written = phase == .copy ? processedFiles : files
        return min(0.99, (Double(written) + Double(checkedFiles)) / (2 * Double(files)))
    }
}

struct TransferReport: Codable, Sendable {
    struct File: Codable, Sendable {
        let path: String
        let bytes: Int64
        // The live report can contain hundreds of thousands of entries.
        // Retain fixed-size digests until text is actually displayed/exported.
        private enum Value: Sendable {
            case digest(SHA256.Digest)
            case text(String)
        }
        private let value: Value
        var sha256: String {
            switch value {
            case .digest(let digest): hexDigest(digest)
            case .text(let text): text
            }
        }
        init(path: String, bytes: Int64, digest: SHA256.Digest) {
            self.path = path
            self.bytes = bytes
            value = .digest(digest)
        }
        private enum CodingKeys: String, CodingKey { case path, bytes, sha256 }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            path = try fields.decode(String.self, forKey: .path)
            bytes = try fields.decode(Int64.self, forKey: .bytes)
            value = .text(try fields.decode(String.self, forKey: .sha256))
        }
        func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(path, forKey: .path)
            try fields.encode(bytes, forKey: .bytes)
            try fields.encode(sha256, forKey: .sha256)
        }
    }
    let finishedAt: Date
    let files: [File]
    let skippedFinderFiles: Int
    let totalBytes: Int64
    let reusedBytes: Int64
    let elapsed: TimeInterval
    var recoverySaved: Bool? = nil
    var skippedItems: Int? = nil

    func export(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

/// Only the plan and number of committed top-level names are persisted. The length
/// and bytes of the partial files are the checkpoint, never a trusted byte counter.
struct Journal: Sendable {
    let base: URL
    func planURL(_ id: UUID) -> URL { base.appendingPathComponent(id.uuidString + ".job") }
    private func countURL(_ id: UUID) -> URL { base.appendingPathComponent(id.uuidString + ".count") }
    func add(_ plan: TransferPlan) throws {
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        try encoded(plan).write(to: planURL(plan.id), options: .atomic)
    }

    // JSONEncoder keeps a temporary object graph until a whole array is
    // encoded. Bound that graph for large jobs. Keep the exact job schema
    // and the single atomic replacement, including for previous readers.
    private func encoded(_ plan: TransferPlan) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let batch = 1024
        guard plan.items.count > batch else { return try encoder.encode(plan) }
        let empty = TransferPlan(
            id: plan.id, target: plan.target, roots: plan.roots, items: [], bytes: plan.bytes,
            files: plan.files, ignored: plan.ignored, flagged: plan.flagged, skippedItems: plan.skippedItems,
            englishContainer: plan.englishContainer)
        let header = try encoder.encode(empty)
        guard let field = header.range(of: Data(#""items":[]"#.utf8)) else {
            return try encoder.encode(plan)
        }
        let end = field.upperBound - 1
        var data = Data(header[..<end])
        data.reserveCapacity(header.count + plan.items.count * 224)
        // Encode at most four independent slices at a time. Each encoder owns
        // its temporary graph. Only the coordinator appends, in plan order.
        let width = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))
        for start in stride(from: 0, to: plan.items.count, by: batch * width) {
            let count = min(width, (plan.items.count - start + batch - 1) / batch)
            let parts = OSAllocatedUnfairLock(initialState: [Result<Data, Error>?](repeating: nil, count: count))
            DispatchQueue.concurrentPerform(iterations: count) { index in
                let first = start + batch * index
                let rows = plan.items[first..<min(first + batch, plan.items.count)]
                let local = JSONEncoder()
                local.outputFormatting = [.withoutEscapingSlashes]
                let array = Result { try local.encode(Array(rows)) }
                parts.withLock { $0[index] = array }
            }
            for result in parts.withLock({ $0 }) {
                guard let part = try result?.get(), part.first == UInt8(ascii: "["), part.last == UInt8(ascii: "]") else {
                    return try encoder.encode(plan)
                }
                if data.count > end { data.append(UInt8(ascii: ",")) }
                data.append(part.dropFirst().dropLast())
            }
        }
        data.append(header[end...])
        return data
    }
    func pending(onDamaged: () -> Void = {}) throws -> [TransferPlan] {
        if !FileManager.default.fileExists(atPath: base.path) { return [] }
        let paths = try FileManager.default.contentsOfDirectory(
            at: base, includingPropertiesForKeys: [.creationDateKey]
        )
        .filter { $0.pathExtension == "job" }
        .sorted { lhs, rhs in
            let a = try? lhs.resourceValues(forKeys: [.creationDateKey]).creationDate
            let b = try? rhs.resourceValues(forKeys: [.creationDateKey]).creationDate
            return (a ?? .distantPast) < (b ?? .distantPast)
        }
        return paths.compactMap { file in
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                let plan = try? JSONDecoder().decode(TransferPlan.self, from: data), plan.id == id
            else {
                onDamaged()
                return nil
            }
            return plan
        }
    }
    func publication(_ plan: TransferPlan) throws -> Publication {
        try Publication(url: countURL(plan.id), limit: plan.roots.count)
    }
    func readyURL(_ id: UUID) -> URL { base.appendingPathComponent(id.uuidString + ".ready") }
    func forget(_ id: UUID) throws {
        try FileManager.default.removeItem(at: planURL(id))
        try? FileManager.default.removeItem(at: countURL(id))
        try? FileManager.default.removeItem(at: readyURL(id))
    }
}

/// One locked descriptor for the whole job. Legacy decimal checkpoints are
/// valid prefixes. New commits append one nonzero, ordered byte, then sync
/// before the next rename. The contents of every recovered copy are rechecked.
final class Publication {
    private let file: FileHandle
    private(set) var committed = 0
    private static func marker(_ index: Int) -> UInt8 { 0x80 | UInt8(index & 127) }

    init(url: URL, limit: Int) throws {
        let fd = open(
            url.path, O_RDWR | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_EXLOCK, 0o600)
        guard fd >= 0 else { throw DeliveryError.posix(String(localized: "续传记录")) }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        let invalid = DeliveryError(String(localized: "任务进度异常，已停止。"))
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
            info.st_size >= 0, info.st_size <= limit + 20
        else { throw invalid }
        if info.st_size == 0 { return }
        let data = try file.read(upToCount: Int(info.st_size)) ?? Data()
        guard data.count == info.st_size else { throw invalid }
        let digits = data.prefix { (48...57).contains($0) }
        if !digits.isEmpty {
            guard let n = Int(String(decoding: digits, as: UTF8.self)), n <= limit else { throw invalid }
            committed = n
        }
        for byte in data.dropFirst(digits.count) {
            guard committed < limit, byte == Self.marker(committed) else { throw invalid }
            committed += 1
        }
    }

    func record() throws {
        var byte = Self.marker(committed)
        let fd = file.fileDescriptor
        var n: Int
        repeat { n = write(fd, &byte, 1) } while n < 0 && errno == EINTR
        guard n == 1 else { throw DeliveryError.posix(String(localized: "续传记录"), code: n == 0 ? EIO : errno) }
        while fsync(fd) != 0 {
            if errno != EINTR { throw DeliveryError.posix(String(localized: "续传记录")) }
        }
        committed += 1
    }
}

private func hexDigest(_ digest: SHA256.Digest) -> String {
    let hex: StaticString = "0123456789abcdef"
    return String(unsafeUninitializedCapacity: 64) { out in
        digest.withUnsafeBytes { values in
            for i in values.indices {
                let byte = values[i]
                out[2*i] = hex.utf8Start[Int(byte >> 4)]
                out[2*i+1] = hex.utf8Start[Int(byte & 15)]
            }
        }
        return 64
    }
}

/// Single coordinator. Contiguous transfers use one writer. A bounded
/// number of small, independent files can run in parallel on local volumes.
final class Delivery {
    let plan: TransferPlan
    let journal: Journal
    private let progress: (TransferProgress) -> Void
    private let stop: () -> Bool
    private let saveRecovery: Bool
    private let expectedContent: Data?
    private var copied: Int64 = 0
    private var verified: Int64 = 0
    private var reused: Int64 = 0
    private var completed = 0
    private var processed = 0
    private var chunk = 1 << 20
    private var start = 0.0
    private var phaseStart = 0.0
    private var notified = 0.0
    private var targetFD: Int32 = -1
    private let cancellation = FileBatch.Cancellation()

    init(
        _ plan: TransferPlan, journal: Journal, saveRecovery: Bool = false, expectedContent: Data? = nil,
        stop: @escaping () -> Bool = { false },
        onProgress: @escaping (TransferProgress) -> Void = { _ in }
    ) {
        self.plan = plan
        self.journal = journal
        self.progress = onProgress
        self.stop = stop
        self.saveRecovery = saveRecovery
        self.expectedContent = expectedContent
    }

    private func checkpoint() throws {
        if stop() || Task.isCancelled { throw CancellationError() }
    }
    private func tick(_ phase: TransferProgress.Phase, _ name: String, force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - notified > 0.10 else { return }
        notified = now
        if force { phaseStart = now }
        progress(
            .init(
                phase: phase, file: name, bytes: copied, verified: verified,
                checkedFiles: completed, total: plan.bytes, files: plan.files, elapsed: now - start,
                phaseElapsed: now - phaseStart, reusedBytes: reused, processedFiles: processed))
    }

    private func validate() throws -> (canBatch: Bool, volume: fsid_t) {
        var format: TransferPlan.Target.Volume?
        guard !plan.isPreview, !plan.roots.isEmpty, !plan.items.isEmpty,
            try TransferPlan.Target(plan.target.url, detect: { format = $0 }) == plan.target, let format
        else {
            throw DeliveryError(String(localized: "目标位置已改变，请重新连接原磁盘。"))
        }
        var roots = Set<Int>()
        var destinations = Set<String>(minimumCapacity: plan.items.count)
        var bytes: Int64 = 0
        var fileCount = 0
        let kind = format.kind
        let exactCase = format.macNames && format.caseSensitive
        let fat = kind == "exfat" || kind == "msdos"
        var canBatch = fat || kind == "apfs" || kind == "hfs"
        for item in plan.items {
            try Task.checkCancellation()
            try TransferPlan.checkSize(item.stamp.size, on: kind, path: item.path)
            // AppleDouble files and their matching data files aren't independent.
            if fat && canBatch && item.leaf.hasPrefix("._") { canBatch = false }
            let parts = item.path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
            guard plan.roots.indices.contains(item.root), item.stamp.size >= 0,
                destinations.insert(exactCase ? item.path : Windows.key(item.path)).inserted,
                !item.path.utf8.contains(0),
                !parts.contains(where: {
                    $0.isEmpty || $0.elementsEqual(".".utf8) || $0.elementsEqual("..".utf8)
                }),
                let first = parts.first, first.elementsEqual(plan.roots[item.root].utf8)
            else {
                throw DeliveryError(String(localized: "任务路径无效，请重新选择。"))
            }
            guard item.stamp.size <= Int64.max - bytes, item.sourcePath.hasPrefix("/"),
                !item.sourcePath.utf8.contains(0)
            else {
                throw DeliveryError(String(localized: "源文件信息无效。"))
            }
            bytes += item.stamp.size
            if item.stamp.size >= 16 << 20 { chunk = 2 << 20 }
            if !item.stamp.directory { fileCount += 1 }
            if item.path == plan.roots[item.root] { roots.insert(item.root) }
        }
        guard plan.files == fileCount, plan.bytes == bytes, roots.count == plan.roots.count else {
            throw DeliveryError(String(localized: "任务信息不完整。"))
        }
        return (canBatch, format.id)
    }

    private var io: FileIO { FileIO(targetFD: targetFD, chunk: chunk) }

    // FAT-family volumes store macOS metadata in AppleDouble companions.
    // A prefix alone is not evidence. Check the real sibling name, header,
    // entry types and contiguous bounds before accepting a generated companion.
    private func isAppleDouble(_ directory: Int32, _ name: String, siblings: Set<String>) -> Bool {
        guard name.hasPrefix("._"), siblings.contains(String(name.dropFirst(2))) else { return false }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard let info = try? io.statOf(fd, name, single: true), (50...262144).contains(info.size) else {
            return false
        }
        var h = [UInt8](repeating: 0, count: 50)
        guard pread(fd, &h, 50, 0) == 50 else { return false }
        func value(_ pos: Int) -> Int {
            h[pos..<(pos + 4)].reduce(0) { ($0 << 8) | Int($1) }
        }
        return value(0) == 0x0005_1607 && value(4) == 0x0002_0000 && h[24] == 0 && h[25] == 2
            && value(26) == 9 && value(30) == 50 && value(34) >= 32 && value(38) == 2
            && value(42) == 50 + value(34) && value(42) + value(46) == info.size
    }

    /// A resumed temporary directory must contain exactly the planned files.
    /// With descriptor-relative opens a swapped symlink cannot redirect the check.
    private func checkTree(_ path: String, _ expected: Set<String>) throws {
        let fd = try io.openTarget(path, flags: O_RDONLY | O_DIRECTORY)
        guard let directory = fdopendir(fd) else {
            let error = DeliveryError.posix(path)
            close(fd)
            throw error
        }
        defer { closedir(directory) }
        var remaining = expected
        var allowCompanions: Bool?
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let ent = readdir(directory) else {
                if errno != 0 { throw DeliveryError.posix(path) }
                break
            }
            let count = Int(ent.pointee.d_namlen)
            let name = withUnsafeBytes(of: &ent.pointee.d_name) {
                String(decoding: $0.prefix(count), as: UTF8.self)
            }
            if name == "." || name == ".." { continue }
            guard remaining.remove(name) != nil else {
                if allowCompanions == nil && name.hasPrefix("._") {
                    var fs = statfs()
                    if fstatfs(fd, &fs) == 0 {
                        let kind = withUnsafeBytes(of: fs.f_fstypename) {
                            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
                        }
                        allowCompanions = kind == "exfat" || kind == "msdos"
                    }
                }
                if allowCompanions == true && isAppleDouble(fd, name, siblings: expected) { continue }
                throw DeliveryError(String(localized: "暂存目录包含非本次任务的文件，未交付 · \(name)"))
            }
        }
        if !remaining.isEmpty { throw DeliveryError(String(localized: "暂存目录缺少文件，请检查后再试。")) }
    }

    // exFAT and older providers can lack RENAME_EXCL. Reserve a brand-new folder
    // instead of risking a replacement. A visible marker remains until verification.
    private var marker: String { plan.markerName }

    /// The rename and the local .count append are on different volumes. Save
    /// the verified roots before the first rename so we can identify the one
    /// in-flight root after a crash. A name alone is never proof of ownership.
    private struct Ready: Codable {
        let id: UUID
        let roots: [FileStamp]
        let container: UInt64?
    }

    private func readyRecord() throws -> Ready? {
        let url = journal.readyURL(plan.id)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let record = try JSONDecoder().decode(Ready.self, from: Data(contentsOf: url))
        guard record.id == plan.id, record.roots.count == plan.roots.count,
              (record.container != nil) == plan.target.requiresContainer else {
            throw DeliveryError(String(localized: "任务进度异常，已停止。"))
        }
        return record
    }

    private func stamp(_ path: String) throws -> FileStamp? {
        var info = stat()
        guard fstatat(targetFD, path, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw DeliveryError.posix(path)
        }
        return try FileStamp(info, name: path)
    }

    private func reserveContainer(_ ready: Ready?) throws -> Bool {
        let made = ready == nil && mkdirat(targetFD, plan.containerName, 0o700) == 0
        if ready == nil && !made && errno != EEXIST { throw DeliveryError.posix(plan.containerName) }
        let folder = try io.openTarget(plan.containerName, flags: O_RDONLY | O_DIRECTORY)
        close(targetFD)
        targetFD = folder
        if let ready {
            guard try stamp(".")?.inode == ready.container else {
                throw DeliveryError(String(localized: "无法确认传输目录。"))
            }
            if try stamp(marker) == nil { return true }
        }
        let flags: Int32 = made ? O_CREAT | O_EXCL | O_WRONLY : O_RDONLY
        let fd = try io.openTarget(marker, flags: flags)
        defer { close(fd) }
        let expected = Data(plan.id.uuidString.utf8)
        if made {
            try expected.withUnsafeBytes { buf in try io.save(fd, buf.baseAddress!, 0, buf.count, marker) }
        } else {
            var token = Data(count: expected.count)
            guard try io.statOf(fd, marker, single: true).size == Int64(expected.count) else {
                throw DeliveryError(String(localized: "无法确认传输目录。"))
            }
            try token.withUnsafeMutableBytes { buf in try io.load(fd, buf.baseAddress!, 0, buf.count, marker)
            }
            guard expected == token else { throw DeliveryError(String(localized: "传输目录的标记已改变。")) }
        }
        return false
    }

    func runCancellable() async throws -> TransferReport {
        let signal = cancellation
        return try await withTaskCancellationHandler {
            try run()
        } onCancel: {
            signal.request()
        }
    }

    func run() throws -> TransferReport {
        start = ProcessInfo.processInfo.systemUptime
        try checkpoint()
        guard targetFD == -1 && copied == 0 && completed == 0 else { throw DeliveryError(String(localized: "请重新打开任务。")) }
        let (canBatch, volume) = try validate()
        let publication = try journal.publication(plan)
        defer { withExtendedLifetime(publication) {} }
        var done = publication.committed
        guard !plan.target.requiresContainer || done == 0 else { throw DeliveryError(String(localized: "任务进度异常。")) }
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated],
            reason: String(localized: "正在校验文件副本"))
        defer { ProcessInfo.processInfo.endActivity(activity) }
        targetFD = open(plan.target.url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard targetFD >= 0 else { throw DeliveryError.posix(plan.target.url.path) }
        defer {
            close(targetFD)
            targetFD = -1
        }
        // Different volume roots often share the same inode. Pin the mount
        // checked by validate() across the gap before opening the directory.
        var live = statfs()
        guard fstatfs(targetFD, &live) == 0, live.f_fsid.val == volume.val,
              try io.statOf(targetFD, String(localized: "目标位置")).inode == plan.target.folder else {
            throw DeliveryError(String(localized: "目标位置已改变。"))
        }
        let previous = try readyRecord()
        var containerDelivered = false
        if plan.target.requiresContainer {
            containerDelivered = try reserveContainer(previous)
            if containerDelivered { done = plan.roots.count }
        } else if let previous, done < plan.roots.count,
                  try stamp(StagingName.make(plan.id, done)) == nil {
            guard try stamp(plan.roots[done]) == previous.roots[done] else {
                throw DeliveryError(String(localized: "任务进度异常，已停止。"))
            }
            // Only read this root. Record it after full source and target verification.
            done += 1
        }
        let ferryNTFS = plan.target.identity.hasPrefix("ntfs:")
        let tuning = ferryNTFS || (canBatch && plan.files >= 8) ? MediaTuning.forMountedTarget(targetFD) : nil
        if ferryNTFS, let tuning, tuning.kind != .unknown { chunk = min(chunk, tuning.transferChunk) }
        let a = UnsafeMutableRawPointer.allocate(byteCount: chunk * 2, alignment: 16384)
        defer { a.deallocate() }
        var sums = [SHA256.Digest]()
        var stamps = [FileStamp]()
        stamps.reserveCapacity(plan.files)
        var report = [TransferReport.File]()
        sums.reserveCapacity(plan.files)
        report.reserveCapacity(plan.files)

        let items = plan.items
        let staging = plan.destinations(committed: done)
        let parallel = canBatch && plan.files >= 8 && tuning?.kind != .rotating
        // Keep NTFS writes and close barriers serial. Once closed, independent
        // files on flash can be reopened and hashed in bounded read-only batches.
        let parallelRead = parallel || (ferryNTFS && plan.files >= 8
            && (tuning?.kind == .thumbDrive || tuning?.kind == .solidState))
        let small = FileIO(targetFD: targetFD, chunk: FileBatch.chunk)
        let signal = cancellation
        tick(.copy, items.first!.path, force: true)
        for batch in FileBatch.ranges(items, parallel: parallel) {
            try checkpoint()
            let e = items[batch.lowerBound]
            if batch.count > 1 {
                let results = try FileBatch.map(batch) { [done] index, buffer in
                    try signal.check()
                    let item = items[index]
                    var saved = 0
                    let sum = try small.copyFile(
                        item, staging.path(item), buffer, published: item.root < done,
                        checkpoint: signal.check,
                        progress: { _, n in saved += n })
                    return (sum, saved)
                }
                for (i, result) in zip(batch, results) {
                    sums.append(result.0)
                    copied += items[i].stamp.size
                    reused += Int64(result.1)
                }
                processed += batch.count
                tick(.copy, items[batch.upperBound - 1].path)
                continue
            }
            let published = e.root < done
            let path = staging.path(e)
            if e.stamp.directory {
                guard try FileStamp.read(e.sourcePath) == e.stamp else {
                    throw DeliveryError(String(localized: "源目录已改变 · \(e.path)"))
                }
                if !published && mkdirat(targetFD, path, 0o700) == 0 { continue }
                if !published && errno != EEXIST { throw DeliveryError.posix(e.path) }
                let fd = try io.openTarget(path, flags: O_RDONLY | O_DIRECTORY)
                close(fd)
            } else {
                sums.append(
                    try io.copyFile(e, path, a, published: published, checkpoint: checkpoint) { n, saved in
                        copied += Int64(n)
                        reused += Int64(saved)
                        tick(.copy, e.path)
                    })
                processed += 1
                tick(.copy, e.path)
            }
        }
        try checkpoint()
        let content = (saveRecovery || expectedContent != nil) ? Journal.contentID(sums) : nil
        if let expectedContent, expectedContent != content {
            throw DeliveryError(String(localized: "原件与上次校验的内容不同，未生成恢复副本。"))
        }
        processed = 0
        tick(.verify, "", force: true)
        let expected = sums
        for batch in FileBatch.ranges(items, parallel: parallelRead) {
            let e = items[batch.lowerBound]
            if e.stamp.directory { continue }
            try checkpoint()
            if batch.count > 1 {
                let start = completed
                let results = try FileBatch.map(batch) { index, buffer in
                    try signal.check()
                    let item = items[index]
                    let sum = expected[start + (index - batch.lowerBound)]
                    let stamp = try small.verify(item, staging.path(item), sum, buffer, checkpoint: signal.check)
                    return (
                        stamp,
                        TransferReport.File(path: item.path, bytes: item.stamp.size, digest: sum)
                    )
                }
                for (stamp, file) in results {
                    stamps.append(stamp)
                    report.append(file)
                    verified += file.bytes
                }
                completed += results.count
                processed = completed
                tick(.verify, items[batch.upperBound - 1].path)
            } else {
                let sum = expected[completed]
                stamps.append(
                    try io.verify(e, staging.path(e), sum, a, checkpoint: checkpoint) { n in
                        verified += Int64(n)
                        tick(.verify, e.path)
                    })
                completed += 1
                processed = completed
                tick(.verify, e.path)
                report.append(.init(path: e.path, bytes: e.stamp.size, digest: sum))
            }
        }
        processed = 0
        tick(.validating, "", force: true)
        var position = 0
        var roots = [FileStamp]()
        var first = [Int]()
        roots.reserveCapacity(plan.roots.count)
        first.reserveCapacity(plan.roots.count + 1)
        var children = [String: Set<String>]()
        for (index, e) in items.enumerated() {
            try checkpoint()
            let path = e.path.utf8
            if e.path == plan.roots[e.root] {
                guard e.root == roots.count else {
                    throw DeliveryError(String(localized: "任务顺序异常。"))
                }
                if e.stamp.directory {
                    guard let dir = try stamp(staging.path(e)), dir.directory else {
                        throw DeliveryError(String(localized: "暂存文件已改变 · \(e.path)"))
                    }
                    roots.append(dir)
                } else {
                    // Reuse the exact identity captured during read-back. Both
                    // the preflight and the handoff compare against this stamp.
                    roots.append(stamps[position])
                }
                first.append(index)
            } else if e.root != roots.count - 1 {
                throw DeliveryError(String(localized: "任务顺序异常。"))
            }
            if e.root >= publication.committed, let slash = path.lastIndex(of: UInt8(ascii: "/")) {
                let parent = String(decoding: path[..<slash], as: UTF8.self)
                let child = String(decoding: path[path.index(after: slash)...], as: UTF8.self)
                children[parent, default: []].insert(child)
            }
            if !e.stamp.directory {
                try io.recheck(e, path: staging.path(e), expected: stamps[position])
                position += 1
            }
            guard try FileStamp.read(e.sourcePath) == e.stamp else {
                throw DeliveryError(String(localized: "源文件已改变 · \(e.path)"))
            }
            processed = position
            tick(.validating, e.path)
        }
        try checkpoint()
        guard try TransferPlan.Target(plan.target.url) == plan.target else {
            throw DeliveryError(String(localized: "磁盘身份发生变化。"))
        }
        let container = plan.target.requiresContainer ? try stamp(".")?.inode : nil
        let ready = Ready(id: plan.id, roots: roots, container: container)
        try JSONEncoder().encode(ready).write(to: journal.readyURL(plan.id), options: .atomic)
        processed = 0
        tick(.publish, "", force: true)
        first.append(items.count)
        position = 0
        // Check each tree immediately before its own handoff, including any
        // root that moved before the last checkpoint could be recorded.
        for root in roots.indices {
            if root >= publication.committed { try checkpoint() }
            let entry = items[first[root]]
            let stagedName = staging.path(entry)
            if entry.stamp.directory, try stamp(stagedName) != roots[root] {
                throw DeliveryError(String(localized: "校验后副本已改变，未交付 · \(entry.path)"))
            }
            for e in items[first[root]..<first[root + 1]] {
                try Task.checkCancellation()
                if e.stamp.directory {
                    if root >= publication.committed {
                        try checkTree(staging.path(e), children[e.path] ?? [])
                    }
                } else {
                    processed = position
                    tick(.publish, e.path)
                    try io.recheck(e, path: staging.path(e), expected: stamps[position])
                    position += 1
                }
            }
            if plan.target.requiresContainer || root < publication.committed { continue }
            guard root == publication.committed else { throw DeliveryError(String(localized: "任务顺序异常。")) }
            if root >= done {
                let rc: Int32
                if plan.target.identity.hasPrefix("ntfs:") && StagingName.recognizes(stagedName) {
                    // The signed driver enforces no-replace under the rename lock.
                    rc = renameat(targetFD, stagedName, targetFD, entry.path)
                } else {
                    rc = renameatx_np(targetFD, stagedName, targetFD, entry.path, UInt32(RENAME_EXCL))
                }
                guard rc == 0 else { throw DeliveryError.posix(entry.path) }
                guard try stamp(entry.path) == roots[root] else {
                    throw DeliveryError(String(localized: "交付时副本发生变化，请检查目标文件 · \(entry.path)"))
                }
            }
            try publication.record()
        }
        if plan.target.requiresContainer {
            try checkTree(".", Set(plan.roots + (containerDelivered ? [] : [marker])))
            guard try FileStamp.read(plan.outputDirectory).inode == container else {
                throw DeliveryError(String(localized: "无法确认传输目录。"))
            }
            if !containerDelivered && unlinkat(targetFD, marker, 0) != 0 {
                throw DeliveryError.posix(marker)
            }
        }
        var saved: Bool?
        if saveRecovery, let content {
            do { try journal.saveLatest(plan.id, content: content); saved = true }
            catch { saved = false }
        }
        try journal.forget(plan.id)
        return .init(
            finishedAt: Date(), files: report, skippedFinderFiles: plan.ignored, totalBytes: plan.bytes,
            reusedBytes: reused, elapsed: ProcessInfo.processInfo.systemUptime - start, recoverySaved: saved,
            skippedItems: plan.skippedItems)
    }
}
