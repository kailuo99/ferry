// SPDX-License-Identifier: GPL-2.0-only
import FSKit
import Foundation

// FSKit records the route when an item is first instantiated, and can
// reuse a mapping without another callback. No mutable session is eligible.
enum KernelRead {
    static func extentType(resourceWritable: Bool) -> FSExtentType? {
        if #available(macOS 27, *) { return .readOnly }
        return resourceWritable ? nil : .data
    }

    static func map(
        _ inode: OpaquePointer, offset: off_t, length: Int, flags: FSBlockmapFlags,
        emit: (off_t, off_t, Int) -> Bool
    ) throws {
        guard !flags.contains(.write) else { throw fsError(EROFS) }
        guard offset >= 0, length >= 0, length <= Int64.max - offset else { throw fsError(EINVAL) }
        let end = UInt64(offset) + UInt64(length)
        var pos = UInt64(offset)
        while pos < end {
            var run = ntfs_read_mapping()
            let rc = ntfs_read_extent(inode, pos, &run)
            guard rc == 0 else { throw posixError(rc, "blockmap") }
            if run.length == 0 { return }
            guard run.logical <= pos, run.logical + UInt64(run.length) > pos else { throw fsError(EIO) }
            guard emit(off_t(run.logical), off_t(run.physical), Int(run.length)) else { return }
            pos = run.logical + UInt64(run.length)
        }
    }
}

final class MappedReadVolume: NTFSVolume, FSVolumeKernelOffloadedIOOperations {
    func blockmapFile(
        _ file: FSItem, offset: off_t, length: Int, flags: FSBlockmapFlags,
        operationID: FSOperationID, packer: FSExtentPacker, replyHandler reply: @escaping (Error?) -> Void
    ) {
        guard !flags.contains(.write) else {
            reply(fsError(EROFS))
            return
        }
        guard let item = file as? NTFSItem, isReadOnly, let resource = readResource,
            let type = KernelRead.extentType(resourceWritable: resource.isWritable)
        else {
            reply(fsError(ENOTSUP))
            return
        }
        do {
            var offered = false
            try KernelRead.map(item.inode, offset: offset, length: length, flags: flags) {
                logical, physical, n in
                offered = true
                return packer.packExtent(
                    resource: resource, type: type, logicalOffset: logical,
                    physicalOffset: physical, length: n)
            }
            if offered && operationID != .unspecified { noteKernelRead() }
            reply(nil)
        } catch { reply(error) }
    }

    func createFile(
        name: FSFileName, in directory: FSItem, attributes: FSItem.SetAttributesRequest,
        packer: FSExtentPacker, replyHandler reply: @escaping (FSItem?, FSFileName?, Error?) -> Void
    ) {
        createItem(
            named: name, type: .file, inDirectory: directory, attributes: attributes, replyHandler: reply)
    }

    func lookupItem(
        name: FSFileName, in directory: FSItem, packer: FSExtentPacker,
        replyHandler reply: @escaping (FSItem?, FSFileName?, Error?) -> Void
    ) {
        lookupItem(named: name, inDirectory: directory, replyHandler: reply)
    }

    func preallocateSpace(
        for file: FSItem, at offset: off_t, length: Int, flags: FSVolume.PreallocateFlags,
        packer: FSExtentPacker, replyHandler reply: @escaping (Int, Error?) -> Void
    ) {
        preallocateSpace(for: file, at: offset, length: length, flags: flags, replyHandler: reply)
    }
}
