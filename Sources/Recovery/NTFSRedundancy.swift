import Darwin
import Foundation

/// The caller supplies only a private working copy. Reject contradictory
/// healthy replicas, unrecognized geometry and out-of-bounds record offsets.
struct NTFSRedundancy {
    struct Layout: Equatable {
        let sector: Int
        let cluster: Int64
        let record: Int
        let mft: Int64
        let mirror: Int64
        let serial: UInt64
    }

    private let fd: Int32
    private let length: Int64
    static let conflict = DeliveryError(String(localized: "两份 NTFS 元数据无法相互验证。已保留原始数据，请使用 Windows 检查。"))

    init(workingCopy: Int32) throws {
        var st = stat()
        guard fstat(workingCopy, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1,
            st.st_size >= 1 << 20, st.st_size % 512 == 0
        else { throw Self.conflict }
        fd = workingCopy
        length = st.st_size
    }
    private func read(_ offset: Int64, _ n: Int) throws -> Data {
        guard offset >= 0, n <= length - offset else { throw Self.conflict }
        var result = Data(count: n)
        guard result.withUnsafeMutableBytes({ pread(fd, $0.baseAddress!, n, offset) }) == n else {
            throw DeliveryError(String(localized: "读取镜像时发生错误。"))
        }
        return result
    }
    private func replace(_ offset: Int64, with data: Data, enabled: Bool) throws {
        guard enabled, offset >= 0, data.count <= length - offset else { throw Self.conflict }
        guard data.withUnsafeBytes({ pwrite(fd, $0.baseAddress!, data.count, offset) }) == data.count,
            fsync(fd) == 0, try read(offset, data.count) == data
        else {
            throw DeliveryError(String(localized: "冗余元数据的写后校验失败，已停止。"))
        }
    }

    private func parse(_ b: Data) -> Layout? {
        guard b.count >= 512, b[3..<11].elementsEqual("NTFS    ".utf8), b[510] == 85, b[511] == 170,
            b[14] == 0, b[15] == 0, b[16] == 0
        else { return nil }
        let sector = Int(b.u16(11))
        guard [512, 1024, 2048, 4096].contains(sector), length % Int64(sector) == 0,
            b.u64(40) == UInt64(length / Int64(sector) - 1)
        else { return nil }
        let code = Int(b[13])
        guard code != 0 && (code <= 128 || code >= 244) else { return nil }
        let spc = code <= 128 ? code : 1 << (256 - code)
        let cluster = Int64(sector * spc)
        let rec = Int(Int8(bitPattern: b[64]))
        guard spc.nonzeroBitCount == 1, cluster <= 2 << 20, rec >= -16, rec != 0 else { return nil }
        let record = rec < 0 ? 1 << -rec : rec * Int(cluster)
        let ranges = [b.u64(48), b.u64(56)]
        guard (512...65536).contains(record), record.nonzeroBitCount == 1,
            ranges.allSatisfy({ $0 > 0 && $0 <= UInt64((length - Int64(4 * record + sector)) / cluster) })
        else { return nil }
        let mft = Int64(ranges[0]) * cluster
        let mirror = Int64(ranges[1]) * cluster
        guard abs(mft - mirror) >= 4 * record, b.u64(72) != 0, b.u64(72) != UInt64.max else { return nil }
        return Layout(
            sector: sector, cluster: cluster, record: record, mft: mft, mirror: mirror, serial: b.u64(72))
    }

    private func valid(_ record: Data, number: Int) -> Bool {
        guard record.starts(with: "FILE".utf8), record.u16(22) & 1 == 1,
            record.u32(28) == record.count, record.u32(24) <= record.count,
            record.u32(44) == number
        else { return false }
        let usa = Int(record.u16(4))
        let count = Int(record.u16(6))
        guard usa >= 42, count == record.count / 512 + 1, usa + count * 2 <= 510 else { return false }
        for i in 1..<count where record.u16(i * 512 - 2) != record.u16(usa) { return false }
        return true
    }

    func check(repair: Bool, expectedSerial: UInt64? = nil) throws -> (layout: Layout, fixes: Int) {
        let first = try read(0, 4096)
        let primary = parse(first)
        var candidates: [(Layout, Data)] = []
        for n in [512, 1024, 2048, 4096] {
            let bytes = try read(length - Int64(n), n)
            if let b = parse(bytes), b.sector == n { candidates.append((b, bytes)) }
        }
        guard candidates.count <= 1, let layout = primary ?? candidates.first?.0,
            expectedSerial == nil || expectedSerial == layout.serial
        else { throw Self.conflict }
        var changes = 0
        if primary == nil, let backup = candidates.first {
            // A valid backup must still agree with the surviving geometry or
            // the primary sector must be completely blank.
            let current = first.prefix(layout.sector)
            guard current.allSatisfy({ $0 == 0 }) || current[11..<84] == backup.1[11..<84] else {
                throw Self.conflict
            }
            try replace(0, with: backup.1, enabled: repair)
            changes += 1
        } else if let backup = candidates.first {
            guard backup.0 == layout && first[3..<84] == backup.1[3..<84] else { throw Self.conflict }
        } else {
            try replace(length - Int64(layout.sector), with: first.prefix(layout.sector), enabled: repair)
            changes += 1
        }
        for number in 0..<4 {
            let d = Int64(number * layout.record)
            let a = try read(layout.mft + d, layout.record)
            let b = try read(layout.mirror + d, layout.record)
            let va = valid(a, number: number)
            let vb = valid(b, number: number)
            guard va || vb else { throw Self.conflict }
            if va && vb {
                // A valid but divergent mirror is ambiguous. Do not arbitrate
                // it from the dirty bit or a single timestamp.
                guard a == b else { throw Self.conflict }
            } else {
                try replace((va ? layout.mirror : layout.mft) + d, with: va ? a : b, enabled: repair)
                changes += 1
            }
        }
        return (layout, changes)
    }
}

extension Data {
    fileprivate func u16(_ n: Int) -> UInt16 {
        withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: n, as: UInt16.self)) }
    }
    fileprivate func u32(_ n: Int) -> UInt32 {
        withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: n, as: UInt32.self)) }
    }
    fileprivate func u64(_ n: Int) -> UInt64 {
        withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: n, as: UInt64.self)) }
    }
}
