#if FERRY_APP_STORE
import AppKit

/// Grants are scoped to this run. After relaunch, reselect the exact missing
/// items, never their common ancestor. Delivery still verifies the saved plan.
@MainActor
enum StoreAccess {
    static func directory(_ url: URL, writing: Bool = true) throws {
        let flags = writing ? R_OK | W_OK : R_OK
        if access(url.path, flags) == 0 { return }
        let panel = NSOpenPanel()
        panel.directoryURL = url
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.message = String(localized: "请选择“\(url.lastPathComponent)”以允许轻渡访问此位置。")
        guard panel.runModal() == .OK else { throw CancellationError() }
        guard let chosen = panel.url, try canonical(chosen).path == canonical(url).path,
              access(url.path, flags) == 0 else {
            throw DeliveryError(String(localized: "请选中原来的位置，并确认访问权限。"))
        }
    }

    static func originals(_ plan: TransferPlan) throws {
        var missing = [URL: Set<String>]()
        for item in plan.items where !item.path.contains("/") && access(item.sourcePath, R_OK) != 0 {
            let url = URL(fileURLWithPath: item.sourcePath, isDirectory: item.stamp.directory)
            missing[url.deletingLastPathComponent(), default: []].insert(item.sourcePath)
        }
        for (parent, paths) in missing {
            let panel = NSOpenPanel()
            panel.directoryURL = parent
            panel.canChooseDirectories = true
            panel.canChooseFiles = true
            panel.canCreateDirectories = false
            panel.allowsMultipleSelection = paths.count > 1
            let list = paths.sorted().prefix(5).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
            panel.message = String(localized: "请重新选择原来的文件或文件夹（共 \(paths.count) 项）：\(list)")
            guard panel.runModal() == .OK else { throw CancellationError() }
            guard try Set(panel.urls.map { try canonical($0).path }) == paths else {
                throw DeliveryError(String(localized: "请选中原来的位置，并确认访问权限。"))
            }
        }
    }
}
#endif
