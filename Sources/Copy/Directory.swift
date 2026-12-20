import Darwin
import Foundation

/// One directory listing can provide the preflight stamps for regular files.
/// Directories, links and unsupported providers keep the lstat path.
struct DirectoryEntry {
    let name: String
    let stamp: FileStamp?

    private static let commonSize =
        3 * MemoryLayout<UInt32>.size + MemoryLayout<attribute_set_t>.size
        + MemoryLayout<attrreference_t>.size + MemoryLayout<timespec>.size + MemoryLayout<UInt64>.size

    static func read(_ path: String, cancelled: () -> Bool) throws -> [DirectoryEntry] {
        if let entries = try bulk(path, cancelled: cancelled) { return entries }
        return try FileManager.default.contentsOfDirectory(atPath: path).map {
            DirectoryEntry(name: $0, stamp: nil)
        }
    }

    static func bulk(_ path: String, cancelled: () -> Bool) throws -> [DirectoryEntry]? {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw DeliveryError.posix(path) }
        defer { close(fd) }
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr =
            ATTR_CMN_RETURNED_ATTRS
            | UInt32(
                ATTR_CMN_NAME | ATTR_CMN_ERROR
                    | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME | ATTR_CMN_FILEID)
        request.fileattr = UInt32(ATTR_FILE_DATALENGTH)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 << 10, alignment: 8)
        defer { buffer.deallocate() }
        var entries: [DirectoryEntry] = []
        while true {
            if cancelled() { throw CancellationError() }
            let n = getattrlistbulk(
                fd, &request, buffer.baseAddress!, buffer.count,
                UInt64(FSOPT_PACK_INVAL_ATTRS))
            if n < 0 && errno == EINTR { continue }
            if n < 0 {
                if errno == ENOTSUP || errno == EINVAL || errno == ENOSYS || errno == ERANGE { return nil }
                throw DeliveryError.posix(path)
            }
            if n == 0 { return entries }
            var start = 0
            for _ in 0..<n {
                // Darwin returns a 4-byte packed sequence in attribute bit
                // order, with error immediately after returned attributes.
                guard start <= buffer.count - commonSize else { return nil }
                var cursor = start
                func take<T>(_ type: T.Type) -> T {
                    defer { cursor += MemoryLayout<T>.size }
                    return buffer.loadUnaligned(fromByteOffset: cursor, as: type)
                }
                let length = Int(take(UInt32.self))
                guard length >= commonSize && length <= buffer.count - start else { return nil }
                let mask = take(attribute_set_t.self)
                let error = take(UInt32.self)
                if mask.commonattr & UInt32(ATTR_CMN_ERROR) != 0, error != 0 {
                    throw DeliveryError.posix(path, code: Int32(truncatingIfNeeded: error))
                }
                guard mask.commonattr & UInt32(ATTR_CMN_NAME) != 0 else { return nil }
                let base = cursor
                let ref = take(attrreference_t.self)
                let type = take(UInt32.self)
                let mtime = take(timespec.self)
                let inode = take(UInt64.self)
                let offset = base + Int(ref.attr_dataoffset)
                let end = offset + Int(ref.attr_length)
                guard
                    ref.attr_length > 1 && offset >= cursor && end <= start + length && buffer[end - 1] == 0,
                    let name = String(validating: buffer[offset..<(end - 1)], as: UTF8.self),
                    !name.utf8.contains(0), !name.utf8.contains(UInt8(ascii: "/")), name != ".", name != ".."
                else { return nil }
                var stamp: FileStamp?
                let fields = UInt32(ATTR_CMN_FILEID | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME)
                // Directories omit the file-specific group entirely, even
                // with FSOPT_PACK_INVAL_ATTRS. Never read into the name.
                if mask.commonattr & fields == fields, type == VREG.rawValue,
                    mask.fileattr & request.fileattr == request.fileattr,
                    offset >= cursor + MemoryLayout<Int64>.size
                {
                    let size = take(Int64.self)
                    guard size >= 0 else { return nil }
                    var value = stat()
                    value.st_mode = S_IFREG
                    value.st_mtimespec = mtime
                    value.st_ino = inode
                    value.st_size = size
                    stamp = try FileStamp(value, name: name)
                }
                entries.append(.init(name: name, stamp: stamp))
                start += length
            }
        }
    }
}
