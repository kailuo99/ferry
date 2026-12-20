import FSKit
// SPDX-License-Identifier: GPL-2.0-only
import Foundation

final class NTFSFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations,
    FSManageableResourceMaintenanceOperations
{
    static let shared = NTFSFileSystem()
    private let lock = NSLock()
    private var current: NTFSVolume?

    override init() {
        super.init()
        installCoreLogger()
    }

    private func identify(_ device: OpaquePointer) throws -> (String, VolumeKey) {
        var info = ntfs_volume_info()
        let rc = ntfs_probe_light(device, &info)
        guard rc == 0 else { throw posixError(rc) }
        let name = withUnsafeBytes(of: info.label) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return (
            name.isEmpty ? "NTFS" : name,
            VolumeKey(serial: info.serial, capacity: ntfs_bdev_fskit_size_bytes(device))
        )
    }

    func probeResource(resource: FSResource, replyHandler reply: @escaping (FSProbeResult?, Error?) -> Void) {
        guard let block = resource as? FSBlockDeviceResource,
            let device = ntfs_bdev_fskit_create(block)
        else {
            reply(.notRecognized, nil)
            return
        }
        defer { ntfs_bdev_fskit_close(device) }
        do {
            let (name, key) = try identify(device)
            reply(.usable(name: name, containerID: FSContainerIdentifier(uuid: key.uuid)), nil)
        } catch  where (error as NSError).code == ENXIO || (error as NSError).code == EINVAL {
            reply(.notRecognized, nil)
        } catch { reply(nil, error) }
    }

    func loadResource(
        resource: FSResource, options: FSTaskOptions,
        replyHandler reply: @escaping (FSVolume?, Error?) -> Void
    ) {
        guard let block = resource as? FSBlockDeviceResource,
            let device = ntfs_bdev_fskit_create(block)
        else {
            reply(nil, fsError(ENOTSUP))
            return
        }
        do {
            let (name, key) = try identify(device)
            let tuning = MediaTuning.probe(block.bsdName)
            var opts = NTFSMountOptions(key: key, store: .shared, external: tuning.isExternal,
                                        writable: block.isWritable)
            opts.apply(taskOptions: options)
            if opts.readOnly { _ = ntfs_bdev_fskit_set_read_only(device, true) }
            let volume = NTFSVolume.volumeType(for: opts).init(
                volumeID: FSVolume.Identifier(uuid: key.uuid), volumeName: FSFileName(string: name),
                device: device, bsdName: block.bsdName, label: name, options: opts, tuning: tuning)
            let accepted = lock.withLock {
                guard current == nil else { return false }
                current = volume
                return true
            }
            guard accepted else { throw fsError(EBUSY) }
            containerStatus = .ready
            reply(volume, nil)
        } catch {
            ntfs_bdev_fskit_close(device)
            reply(nil, error)
        }
    }

    func unloadResource(
        resource: FSResource, options: FSTaskOptions, replyHandler reply: @escaping (Error?) -> Void
    ) {
        let previous = lock.withLock { () -> NTFSVolume? in
            guard let block = resource as? FSBlockDeviceResource, current?.bsdName == block.bsdName else {
                return nil
            }
            defer { current = nil }
            return current
        }
        previous?.releaseDevice()
        containerStatus = .notReady(status: fsError(ENXIO))
        reply(nil)
    }
    func didFinishLoading() {}

    func startCheck(task: FSTask, options: FSTaskOptions) throws -> Progress {
        let result = Progress(totalUnitCount: 1)
        let quick = options.taskOptions.contains("-q")
        DispatchQueue.global(qos: .userInitiated).async {
            let rc: Int32 = self.lock.withLock {
                guard let volume = self.current else { return -ENOENT }
                var info = ntfs_volume_info()
                if quick { return ntfs_probe_light(volume.device, &info) }
                let code = ntfs_probe(volume.device, &info)
                if code == 0 && (info.dirty || info.hibernated || !info.logfile_clean) {
                    task.logMessage(String(localized: "NTFS 卷异常，未改动原盘。请先备份，在轻渡中检查副本或使用 Windows 检查。"))
                    return -EROFS
                }
                if code == 0 { task.logMessage(String(localized: "基础卷状态检查通过，未执行原盘修复。完整检查请在轻渡中选择检查与修复。")) }
                return code
            }
            result.completedUnitCount = 1
            task.didComplete(error: rc == 0 ? nil : posixError(rc))
        }
        return result
    }

    func startFormat(task: FSTask, options: FSTaskOptions) throws -> Progress {
        throw fsError(ENOTSUP)
    }
}
