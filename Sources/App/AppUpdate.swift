import AppKit
import Security

/// A package name is only a hint. The version and identity used for installation
/// come from the verified code inside the private staging directory.
struct AppUpdate: Sendable {
    struct Version: Equatable, Sendable {
        let number: String
        let build: Int
        var label: String { String(localized: "\(number)（\(build)）") }

        init(_ info: [String: Any]) throws {
            guard let number = info["CFBundleShortVersionString"] as? String,
                number.range(of: #"^[0-9]+(\.[0-9]+){0,2}$"#, options: .regularExpression) != nil,
                let value = info["CFBundleVersion"] as? String, let build = Int(value),
                build > 0, String(build) == value
            else { throw DeliveryError(String(localized: "无法识别轻渡的版本号。")) }
            self.number = number
            self.build = build
        }
    }

    let host: URL
    let staged: URL
    let current: Version
    let next: Version
    private let fingerprints: [Data]
    private let stagedInode: UInt64
    private static let driver = "Contents/Extensions/FerryFS.appex"
    private static let checker = "Contents/Helpers/FerryCheck"

    private static func requirement(_ expression: String) throws -> SecRequirement {
        var result: SecRequirement?
        guard SecRequirementCreateWithString(expression as CFString, [], &result) == errSecSuccess, let result
        else { throw DeliveryError(String(localized: "无法检查签名要求。")) }
        return result
    }

    static func isDistribution(_ host: URL) throws -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(host as CFURL, [], &code) == errSecSuccess, let code
        else { throw DeliveryError(String(localized: "无法识别当前应用的签名。")) }
        let developerID = try requirement("anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists")
        return SecStaticCodeCheckValidity(code, [], developerID) == errSecSuccess
    }

    static func latest(near host: URL, after build: Int, distribution: Bool) throws -> URL? {
        let folder = host.deletingLastPathComponent().appendingPathComponent(distribution ? "release" : "packages", isDirectory: true)
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        let suffix = distribution ? "" : "-local"
        let pattern = try NSRegularExpression(pattern: #"^Ferry-NTFS-[0-9]+(?:\.[0-9]+){0,2}-([0-9]+)"# + suffix + #"\.zip$"#)
        var latest: (url: URL, build: Int)?
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let name = url.lastPathComponent
            guard let match = pattern.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)),
                let range = Range(match.range(at: 1), in: name), let candidate = Int(name[range]),
                candidate > (latest?.build ?? build) else { continue }
            latest = (url, candidate)
        }
        return latest?.url
    }

    static func prepare(host: URL, current: Version, archive: URL) throws -> AppUpdate {
        let parent = host.deletingLastPathComponent()
        let folder = parent.appendingPathComponent(".FerryUpdate-\(UUID().uuidString).noindex", isDirectory: true)
        let staged = folder.appendingPathComponent("Ferry.app", isDirectory: true)
        guard try FileStamp.read(host).directory,
            try host.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true,
            mkdir(folder.path, 0o700) == 0
        else { throw DeliveryError(String(localized: "请将轻渡移到可写的 Mac 本地文件夹后再更新。")) }
        do {
            try extract(archive, into: staged)
            let (next, fingerprints) = try validate(host: host, current: current, staged: staged)
            return AppUpdate(host: host, staged: staged, current: current, next: next,
                             fingerprints: fingerprints, stagedInode: try FileStamp.read(staged).inode)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    // Stream only the known release files to our own paths. No ZIP-supplied
    // pathname, link, permissions or executable is ever used for extraction.
    private static func extract(_ source: URL, into app: URL) throws {
        let fm = FileManager.default
        let limit = 64 * 1024 * 1024
        let stamp = try FileStamp.read(source)
        guard !stamp.directory, (1...limit).contains(Int(stamp.size))
        else { throw DeliveryError(String(localized: "请选择轻渡的应用 ZIP 包，大小不能超过 64 MB。")) }
        let archive = app.deletingLastPathComponent().appendingPathComponent("package.zip")
        try fm.copyItem(at: source, to: archive)
        defer { try? fm.removeItem(at: archive) }
        guard try FileStamp.read(source) == stamp, try FileStamp.read(archive).size == stamp.size
        else { throw DeliveryError(String(localized: "读取期间更新包已改变。")) }

        func unzip(_ arguments: [String], maximum: Int) throws -> Data {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            process.arguments = arguments
            process.environment = ["LC_ALL": "C"]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            defer {
                try? output.fileHandleForReading.close()
                process.waitUntilExit()
            }
            var data = Data()
            while let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
                guard data.count + chunk.count <= maximum else {
                    process.terminate()
                    throw DeliveryError(String(localized: "更新包解压后超过大小限制。"))
                }
                data.append(chunk)
            }
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw DeliveryError(String(localized: "无法读取轻渡更新包，请重新获取。")) }
            return data
        }

        let listing = try unzip(["-Z1", archive.path], maximum: 16384)
        let names = String(decoding: listing, as: UTF8.self).split(separator: "\n").filter { !$0.hasSuffix("/") }
        var files = ["Contents/Info.plist", "Contents/MacOS/Ferry", "Contents/PkgInfo",
            "Contents/_CodeSignature/CodeResources", checker, driver + "/Contents/Info.plist",
            driver + "/Contents/MacOS/FerryFS", driver + "/Contents/embedded.provisionprofile",
            driver + "/Contents/_CodeSignature/CodeResources"]
        files += ["AppIcon.icns", "Assets.car", "LICENSE", "THIRD_PARTY.md"].map { "Contents/Resources/" + $0 }
        for optional in ["Contents/embedded.provisionprofile", "Contents/CodeResources"] {
            if names.contains(Substring("Ferry.app/" + optional)) { files.append(optional) }
        }
        let listed = names.map(String.init).sorted()
        // The pre-localization archive has a different signed resource manifest.
        if listed == files.map({ "Ferry.app/" + $0 }).sorted() {
            throw DeliveryError(String(localized: "此应用包缺少双语资源。请选择构建 13 或更高版本的完整应用包。"))
        }
        for language in ["en", "zh-Hans"] {
            for name in ["InfoPlist.strings", "Localizable.strings"] {
                let path = "Contents/Resources/" + language + ".lproj/" + name
                files += [path, driver + "/" + path]
            }
        }
        files.append("Contents/Resources/en.lproj/Localizable.stringsdict")
        guard listed == files.map({ "Ferry.app/" + $0 }).sorted()
        else { throw DeliveryError(String(localized: "请选择轻渡应用更新包，源码包或其他 ZIP 无法安装。")) }
        var remaining = limit
        for name in files {
            let data = try unzip(["-p", archive.path, "Ferry.app/" + name], maximum: remaining)
            remaining -= data.count
            let file = app.appendingPathComponent(name)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .withoutOverwriting)
            if name == checker || name.contains("/MacOS/") {
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            }
        }
        // Preserve the download quarantine when unpacking through a pipe.
        let key = "com.apple.quarantine"
        var value = [UInt8](repeating: 0, count: 65536)
        let length = getxattr(archive.path, key, &value, value.count, 0, 0)
        if length >= 0 {
            guard setxattr(app.path, key, value, length, 0, 0) == 0 else { throw DeliveryError.posix(app.path) }
        } else if errno != ENOATTR { throw DeliveryError.posix(archive.path) }
    }

    private static func verifyDriverProfile(in app: URL, rights: NSDictionary) throws {
        let file = app.appendingPathComponent(driver + "/Contents/embedded.provisionprofile")
        let message = try Data(contentsOf: file)
        var decoder: CMSDecoder?, data: CFData?
        guard !message.isEmpty, CMSDecoderCreate(&decoder) == errSecSuccess, let decoder,
            message.withUnsafeBytes({ CMSDecoderUpdateMessage(decoder, $0.baseAddress!, $0.count) }) == errSecSuccess,
            CMSDecoderFinalizeMessage(decoder) == errSecSuccess,
            CMSDecoderCopyContent(decoder, &data) == errSecSuccess, let data,
            let profile = try PropertyListSerialization.propertyList(from: data as Data, format: nil) as? [String: Any],
            let expiry = profile["ExpirationDate"] as? Date, expiry > Date(),
            let allowed = profile["Entitlements"] as? [String: Any],
            allowed["com.apple.developer.fskit.fsmodule"] as? Bool == true,
            let id = allowed["com.apple.application-identifier"] as? String,
            id == rights["com.apple.application-identifier"] as? String
        else { throw DeliveryError(String(localized: "文件系统扩展的描述文件无效或已过期。")) }
    }

    private static func validate(host: URL, current: Version, staged: URL) throws -> (Version, [Data]) {
        let invalid = DeliveryError(String(localized: "签名、开发团队或应用权限不匹配，已停止更新。"))
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        func signed(_ url: URL, requirement: SecRequirement?) throws -> (SecStaticCode, NSDictionary) {
            var code: SecStaticCode?, info: CFDictionary?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess,
                SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
                let info else { throw invalid }
            return (code, info as NSDictionary)
        }

        var hashes = [Data]()
        var next: Version?
        var team: String?
        for component in ["", driver, checker] {
            let (old, oldInfo) = try signed(host.appendingPathComponent(component), requirement: nil)
            var requirement: SecRequirement?
            guard SecCodeCopyDesignatedRequirement(old, [], &requirement) == errSecSuccess, let requirement
            else { throw invalid }
            let (candidate, info) = try signed(staged.appendingPathComponent(component), requirement: requirement)
            if component.isEmpty {
                team = oldInfo[kSecCodeInfoTeamIdentifier] as? String
                if try isDistribution(host) {
                    let notarized = try Self.requirement("notarized")
                    guard try isDistribution(staged), SecStaticCodeCheckValidity(candidate, [], notarized) == errSecSuccess
                    else { throw DeliveryError(String(localized: "无法确认新版的 Developer ID 签名和公证，请检查更新包。")) }
                }
            }
            guard let team, !team.isEmpty, oldInfo[kSecCodeInfoTeamIdentifier] as? String == team,
                info[kSecCodeInfoTeamIdentifier] as? String == team,
                let runtime = info[kSecCodeInfoFlags] as? UInt32, SecCodeSignatureFlags(rawValue: runtime).contains(.runtime),
                let hash = info[kSecCodeInfoUnique] as? Data, let original = oldInfo[kSecCodeInfoUnique] as? Data
            else { throw invalid }
            let rights = info[kSecCodeInfoEntitlementsDict] as? NSDictionary ?? [:]
            guard rights == (oldInfo[kSecCodeInfoEntitlementsDict] as? NSDictionary ?? [:]),
                rights["com.apple.security.get-task-allow"] as? Bool != true else { throw invalid }
            if component == driver { try verifyDriverProfile(in: staged, rights: rights) }
            hashes.append(contentsOf: [original, hash])
            if component == checker { continue }
            guard let plist = info[kSecCodeInfoPList] as? [String: Any],
                let previous = oldInfo[kSecCodeInfoPList] as? [String: Any],
                try Version(previous) == current,
                let suite = previous["QDSuite"] as? String, plist["QDSuite"] as? String == suite,
                let minimum = plist["LSMinimumSystemVersion"] as? String,
                minimum == previous["LSMinimumSystemVersion"] as? String
            else { throw DeliveryError(String(localized: "应用、扩展或系统版本不匹配。")) }
            let version = try Version(plist)
            guard version.build > current.build, version.number.compare(current.number, options: .numeric) != .orderedAscending
            else { throw DeliveryError(String(localized: "当前为 \(current.label)，只能安装构建号更高的新版。")) }
            guard next == nil || next == version else { throw DeliveryError(String(localized: "应用与文件系统扩展版本不一致。")) }
            next = version
        }
        guard let next else { throw invalid }
        return (next, hashes)
    }

    static func requireUnmounted() throws {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { throw DeliveryError(String(localized: "无法确认磁盘挂载状态，请稍后再试。")) }
        defer { free(mounts) }
        for entry in UnsafeBufferPointer(start: mounts, count: Int(count)) {
            let name = withUnsafeBytes(of: entry.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if name == "qdntfs" { throw DeliveryError(String(localized: "请先安全弹出由轻渡挂载的所有磁盘。")) }
        }
    }

    /// Only discard the candidate. After a swap the same path holds the original.
    func discard() {
        guard (try? FileStamp.read(staged).inode) == stagedInode else { return }
        try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
    }

    func install(requireIdle: () throws -> Void, launch: (URL) async throws -> Void) async throws {
        let (version, hashes) = try Self.validate(host: host, current: current, staged: staged)
        guard version == next, hashes == fingerprints, try FileStamp.read(staged).inode == stagedInode
        else { throw DeliveryError(String(localized: "更新内容已改变，请重新检查。")) }
        try requireIdle()
        try Self.requireUnmounted()
        guard renamex_np(host.path, staged.path, UInt32(RENAME_SWAP)) == 0
        else { throw DeliveryError(String(localized: "无法替换应用，请检查安装目录的写入权限。原版本已保留。")) }
        do {
            try await launch(host)
        } catch {
            guard (try? Self.requireUnmounted()) != nil, (try? FileStamp.read(host).inode) == stagedInode,
                renamex_np(host.path, staged.path, UInt32(RENAME_SWAP)) == 0
            else { throw DeliveryError(String(localized: "新版未能打开，原版本保存在 \(staged.path)，请手动恢复。")) }
            throw DeliveryError(String(localized: "新版未能打开，已恢复原版本。\(error.localizedDescription)"))
        }
        // Keep a recoverable copy without another discoverable application.
        try? FileManager.default.moveItem(at: staged, to: staged.deletingLastPathComponent().appendingPathComponent("previous"))
    }
}

@MainActor @Observable
final class AppUpdates {
    enum State {
        case idle, checking, notice(String), ready(AppUpdate), installing
    }
    private(set) var state: State = .idle
    var canCheck: Bool {
        switch state {
        case .idle, .notice: true
        default: false
        }
    }

    func dismiss() {
        if case .ready(let update) = state { update.discard() }
        state = .idle
    }

    func choosePackage() {
        guard canCheck else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.zip]
        panel.prompt = String(localized: "检查更新包")
        panel.message = String(localized: "选择轻渡的应用 ZIP 包，无需解压。")
        if panel.runModal() == .OK, let file = panel.url { check(file) }
    }

    func check(_ file: URL? = nil) {
        guard canCheck else { return }
        state = .checking
        let host = Bundle.main.bundleURL
        Task {
            do {
                let current = try AppUpdate.Version(Bundle.main.infoDictionary ?? [:])
                state = try await Task.detached(priority: .userInitiated) { () -> State in
                    let distribution = try AppUpdate.isDistribution(host)
                    guard let archive = try file ?? AppUpdate.latest(near: host, after: current.build, distribution: distribution)
                    else {
                        let folder = distribution ? "release" : "packages"
                        return .notice(String(localized: "当前为 \(current.label)，本地 \(folder) 文件夹中没有更新的应用包。"))
                    }
                    return .ready(try AppUpdate.prepare(host: host, current: current, archive: archive))
                }.value
            } catch { state = .notice(error.localizedDescription) }
        }
    }

    func install(on hub: Hub) {
        guard case .ready(let update) = state, hub.updateBlocker == nil else { return }
        state = .installing
        hub.activity = .updating
        Task {
            do {
                try await update.install(requireIdle: Self.requireSingleInstance, launch: Self.launch)
                state = .idle
                NSApp.terminate(nil)
            } catch {
                update.discard()
                state = .notice(error.localizedDescription)
                hub.activity = .idle
            }
        }
    }

    nonisolated private static func requireSingleInstance() throws {
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: "org.example.ferry")
        guard !others.contains(where: { $0.processIdentifier != getpid() && !$0.isTerminated })
        else { throw DeliveryError(String(localized: "请退出其他正在运行的轻渡，再检查更新。")) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "FerryCheck"]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 1 else { throw DeliveryError(String(localized: "请等待磁盘检查结束后再更新。")) }
    }

    nonisolated static func launch(_ app: URL) async throws {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        let running = try await NSWorkspace.shared.openApplication(at: app, configuration: config)
        let deadline = ContinuousClock.now + .seconds(5)
        while !running.isFinishedLaunching && !running.isTerminated && .now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard running.processIdentifier != getpid(), !running.isTerminated else {
            throw DeliveryError(String(localized: "未能启动新的轻渡进程。"))
        }
    }
}
