import Darwin
import Foundation
import IOKit

/// The bus alone cannot distinguish a USB SSD, a spinning disk and flash.
enum StorageKind: String, Codable, Sendable {
    case solidState, rotating, thumbDrive, unknown

    var title: String? {
        switch self {
        case .solidState: String(localized: "固态硬盘")
        case .rotating: String(localized: "机械硬盘")
        case .thumbDrive: String(localized: "U 盘")
        case .unknown: nil
        }
    }

    static func classify(bus: String, medium: String, model: String, rpm: Int, removable: Bool) -> Self {
        let transport = bus.uppercased()
        let product = model.uppercased()
        if transport.contains("VIRTUAL") || product.contains("DISK IMAGE") { return .unknown }
        if medium == "Rotational" || (360...65534).contains(rpm) { return .rotating }
        let flash =
            product.contains("FLASH DRIVE") || product.contains("DATATRAVELER")
            || product.contains("THUMBDRIVE") || product.hasPrefix("DT ")
        if transport == "USB", flash { return .thumbDrive }
        if medium == "Solid State" || rpm == 1 || product.contains("NVME") || product.contains("SSD") {
            return .solidState
        }
        if transport == "USB", removable { return .thumbDrive }
        return .unknown
    }
}

struct MediaTuning: Sendable, Equatable {
    let kind: StorageKind
    let isExternal: Bool
    let preferredIO: Int
    let bitmapIO: Int
    let transferChunk: Int

    init(_ kind: StorageKind, maxRead: Int = 0, maxWrite: Int = 0, isExternal: Bool = false) {
        self.kind = kind
        self.isExternal = isExternal
        // Keep the hardware limits and all FSKit submissions block-aligned.
        let limit = [maxRead, maxWrite].filter { $0 >= 4096 }.min() ?? 4 << 20
        let boundary = (limit / 4096) * 4096
        let request: Int
        let scan: Int
        switch kind {
        case .solidState:
            request = 2 << 20
            scan = 256 << 10
            transferChunk = 2 << 20
        case .rotating:
            request = 1 << 20
            scan = 1 << 20
            transferChunk = 2 << 20
        case .thumbDrive:
            request = 256 << 10
            scan = 128 << 10
            transferChunk = 512 << 10
        case .unknown:
            request = 1 << 20
            scan = 256 << 10
            transferChunk = 1 << 20
        }
        preferredIO = min(request, boundary)
        bitmapIO = min(scan, boundary)
    }

    static func probe(_ bsd: String) -> Self {
        guard PolicyStore.isDeviceID(bsd), let match = IOBSDNameMatching(kIOMainPortDefault, 0, bsd) else {
            return Self(.unknown)
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, match)
        guard service != 0 else { return Self(.unknown) }
        defer { IOObjectRelease(service) }
        func value(_ key: String) -> Any? {
            IORegistryEntrySearchCFProperty(
                service, kIOServicePlane, key as CFString,
                kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents))
        }
        let model = value("Device Characteristics") as? [String: Any]
        let link = value("Protocol Characteristics") as? [String: Any]
        let kind = StorageKind.classify(
            bus: link?["Physical Interconnect"] as? String ?? "",
            medium: model?["Medium Type"] as? String ?? "", model: model?["Product Name"] as? String ?? "",
            rpm: (model?["Rotation Rate"] as? NSNumber)?.intValue ?? 0,
            removable: value("Removable") as? Bool ?? false)
        return Self(
            kind, maxRead: (value("IOMaximumByteCountRead") as? NSNumber)?.intValue ?? 0,
            maxWrite: (value("IOMaximumByteCountWrite") as? NSNumber)?.intValue ?? 0,
            isExternal: link?["Physical Interconnect Location"] as? String == "External")
    }

    static func forMountedTarget(_ descriptor: Int32) -> Self {
        var entry = statfs()
        guard fstatfs(descriptor, &entry) == 0 else { return Self(.unknown) }
        let path = withUnsafeBytes(of: entry.f_mntfromname) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        guard path.hasPrefix("/dev/") else { return Self(.unknown) }
        let bsd = String(path.dropFirst(5))
        let detected = probe(bsd)
        if detected.kind != .unknown { return detected }
        return Self(PolicyStore.shared?.receipt(bsd)?.storage ?? .unknown)
    }
}
