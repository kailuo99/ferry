import CryptoKit
import Darwin
import Foundation

extension Journal {
    // A local receipt holds the ordered plan and a digest of all file
    // digests, never a second copy of the user's bytes. Only the latest
    // successful delivery is retained. The exported report remains separate.
    var latestURL: URL { base.appendingPathComponent("Latest.verified") }

    static func contentID(_ sums: [SHA256.Digest]) -> Data {
        var code = SHA256()
        for hash in sums { hash.withUnsafeBytes { code.update(bufferPointer: $0) } }
        return Data(code.finalize())
    }

    func saveLatest(_ id: UUID, content: Data) throws {
        let folder = open(base.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard folder >= 0 else { throw DeliveryError.posix(String(localized: "恢复记录")) }
        defer { close(folder) }
        let io = FileIO(targetFD: folder, chunk: 256 << 10)
        let source = try io.openTarget(planURL(id).lastPathComponent, flags: O_RDONLY)
        defer { close(source) }
        let stamp = try io.statOf(source, String(localized: "任务"), single: true)
        let temp = "." + UUID().uuidString + ".new"
        let output = try io.openTarget(temp, flags: O_CREAT | O_WRONLY | O_EXCL)
        defer {
            close(output)
            _ = unlinkat(folder, temp, 0)
        }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: io.chunk, alignment: 16384)
        defer { buffer.deallocate() }
        var seal = SHA256()
        var offset: Int64 = 0
        while offset < stamp.size {
            let amount = min(io.chunk, Int(stamp.size - offset))
            try io.load(source, buffer, offset, amount, String(localized: "任务"))
            seal.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: amount))
            try io.save(output, buffer, offset, amount, String(localized: "恢复记录"))
            offset += Int64(amount)
        }
        seal.update(data: content)
        var trailer = content
        trailer.append(contentsOf: seal.finalize())
        try trailer.withUnsafeBytes { try io.save(output, $0.baseAddress!, offset, $0.count, String(localized: "恢复记录")) }
        guard try io.statOf(source, String(localized: "任务"), single: true) == stamp else { throw DeliveryError(String(localized: "任务记录已变动。")) }
        guard fsync(output) == 0, renameat(folder, temp, folder, latestURL.lastPathComponent) == 0 else {
            throw DeliveryError.posix(String(localized: "恢复记录"))
        }
    }

    func latest() throws -> (plan: TransferPlan, content: Data) {
        guard let data = try? Data(contentsOf: latestURL, options: .mappedIfSafe) else {
            throw DeliveryError(String(localized: "还没有可用的校验记录。请先完成一次校验传输。"))
        }
        guard data.count > 64,
            SHA256.hash(data: data.dropLast(32)).elementsEqual(data.suffix(32)),
            let plan = try? JSONDecoder().decode(TransferPlan.self, from: data.dropLast(64))
        else {
            throw DeliveryError(String(localized: "恢复记录损坏，已停止。"))
        }
        return (plan, Data(data.dropLast(32).suffix(32)))
    }

    func rebuild(in directory: URL, progress: @escaping (TransferProgress) -> Void) throws -> (
        URL, TransferReport
    ) {
        let (original, expected) = try latest()
        let destination = try canonical(directory)
        guard try destination.resourceValues(forKeys: [.volumeIsInternalKey]).volumeIsInternal == true else {
            throw DeliveryError(String(localized: "请选择内置盘上的新位置，原盘和现有副本将保留。"))
        }
        for item in original.items where item.stamp.directory && item.root >= 0 {
            if destination.path == item.sourcePath || destination.path.hasPrefix(item.sourcePath + "/") {
                throw DeliveryError(String(localized: "请选择原始目录之外的位置。"))
            }
        }
        let root = open(destination.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard root >= 0 else { throw DeliveryError.posix(destination.path) }
        defer { close(root) }
        let uuid = UUID()
        let pending = ".ferry-restore-" + uuid.uuidString
        let final = String(localized: "轻渡恢复-") + uuid.uuidString.prefix(12)
        guard mkdirat(root, pending, 0o700) == 0 else { throw DeliveryError.posix(destination.path) }
        let dir = destination.appendingPathComponent(pending, isDirectory: true)
        let target = try TransferPlan.Target(dir)
        var committed = false
        defer {
            if !committed, let current = try? TransferPlan.Target(dir), current == target {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        let recovered = TransferPlan(
            id: uuid, target: target, roots: original.roots, items: original.items,
            bytes: original.bytes, files: original.files, ignored: original.ignored,
            flagged: original.flagged, skippedItems: original.skippedItems)
        let privateQueue = Journal(base: base.appendingPathComponent("rebuild-" + uuid.uuidString))
        try privateQueue.add(recovered)
        defer { try? FileManager.default.removeItem(at: privateQueue.base) }
        let report = try Delivery(
            recovered, journal: privateQueue, expectedContent: expected, onProgress: progress
        ).run()
        try Task.checkCancellation()
        guard try TransferPlan.Target(dir) == target else { throw DeliveryError(String(localized: "恢复目录已发生变化。")) }
        guard renameatx_np(root, pending, root, String(final), UInt32(RENAME_EXCL)) == 0 else {
            throw DeliveryError.posix(String(final))
        }
        committed = true
        return (destination.appendingPathComponent(String(final), isDirectory: true), report)
    }
}
