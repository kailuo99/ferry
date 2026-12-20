import FSKit
// SPDX-License-Identifier: GPL-2.0-only
import Foundation

struct NTFSMountOptions {
    let key: VolumeKey
    let requested: AccessMode
    private let defaultMode: AccessMode
    private(set) var blocked = false
    private(set) var kernelReadOnly = false
    var readOnly: Bool { blocked || kernelReadOnly || requested == .readOnly }
    var caseSensitive: Bool { false }

    init(key: VolumeKey, mode: AccessMode, defaultMode: AccessMode = .readOnly, deviceReadOnly: Bool = false) {
        self.key = key
        self.defaultMode = defaultMode
        self.requested = key.isUsable ? mode : .readOnly
        self.kernelReadOnly = deviceReadOnly
    }

    init(key: VolumeKey, store: PolicyStore?, external: Bool, writable: Bool) {
        // No implicit write access for internal Windows partitions or disk images.
        let fallback: AccessMode = external ? .readWrite : .readOnly
        let mode = store?.access(for: key, defaultMode: fallback)
        self.init(key: key, mode: mode ?? .readOnly, defaultMode: fallback, deviceReadOnly: !writable)
    }
    mutating func holdWriteAccess(in store: PolicyStore) -> WriteLease? {
        guard !readOnly else { return nil }
        guard let lease = WriteLease(store: store, key: key),
            store.access(for: key, defaultMode: defaultMode) == requested
        else {
            blocked = true
            return nil
        }
        return lease
    }
    mutating func apply(taskOptions: FSTaskOptions) { apply(arguments: taskOptions.taskOptions) }
    mutating func apply(arguments: [String]) {
        // OS read-only is sticky. No command-line flag can opt the user into writes or repair.
        for arg in arguments {
            let value = arg.hasPrefix("-o") ? String(arg.dropFirst(2)) : arg
            if value.split(separator: ",").contains(where: {
                ["ro", "rdonly", "-r", "--rdonly", "readonly"].contains($0.lowercased())
            }) {
                kernelReadOnly = true
            }
        }
    }
    var cOptions: ntfs_mount_options {
        var config = ntfs_mount_options()
        config.flags = NTFS_MOUNT_RDONLY_FALLBACK.rawValue | NTFS_MOUNT_HIDE_DOT_FILES.rawValue
        if readOnly { config.flags |= NTFS_MOUNT_RDONLY.rawValue }
        else { config.flags |= NTFS_MOUNT_DEFER_WRITES.rawValue }
        config.uid = getuid()
        config.gid = getgid()
        config.fmask = 0o022
        config.dmask = 0o022
        return config
    }
}
