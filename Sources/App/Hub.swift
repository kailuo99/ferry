import AppKit
import FSKit
import DiskArbitration
import Observation
import ServiceManagement
import UniformTypeIdentifiers

/// The sheet and both copy actions use the exact snapshot prepared off the UI thread.
struct TransferReview: Identifiable, Sendable {
    let plan: TransferPlan
    let drive: Drive?
    let changes: [TransferPlan.Item]
    let remaining: TransferPlan?
    let hasRenames: Bool
    let hasLongPaths: Bool
    let macNames: Bool
    var id: UUID { plan.id }

    init?(plan: TransferPlan, drive: Drive?, macNames: Bool = false) throws {
        let changes = plan.suggestions
        guard plan.isPreview || plan.target.requiresContainer || !changes.isEmpty else { return nil }
        self.plan = plan
        self.drive = drive
        self.macNames = macNames
        self.changes = changes
        hasRenames = changes.contains(where: \.renamed)
        hasLongPaths = changes.contains(where: \.longPath)
        remaining = try plan.skippingIssues()
    }
}

@MainActor @Observable
final class Hub {
    enum ExtensionState { case checking, disabled, enabled, unknown }
    enum Activity { case idle, checkingNames, scanning, copying, remounting, ejecting, repairing, measuring }
    enum FileAction { case copy, checkNames }
    struct Services {
        var policy = PolicyStore.shared
        var inventory: () async -> [Drive] = {
            await Task.detached(priority: .userInitiated) { Drive.list() }.value
        }
        var extensionState: () async -> ExtensionState = {
            guard let list = try? await FSClient.shared.installedExtensions else { return .unknown }
            return list.contains { $0.bundleIdentifier == "org.example.ferry.driver" && $0.isEnabled }
                ? .enabled : .disabled
        }
        var change: (Drive, Bool) async throws -> Void = { try await DriveAction.change($0, eject: $1) }
        var loginStatus: () -> SMAppService.Status = { SMAppService.mainApp.status }
        var setLogin: (Bool) async throws -> Void = { enabled in
            if enabled { try SMAppService.mainApp.register() }
            else { try await SMAppService.mainApp.unregister() }
        }
        var loginSettings: () -> Void = { SMAppService.openSystemSettingsLoginItems() }
    }

    var drives: [Drive] = []
    var selection: UInt64?
    var driver: ExtensionState = .checking
    var activity: Activity = .idle { didSet { resumeDiscoveryIfIdle() } }
    var preview: TransferReview? { didSet { resumeDiscoveryIfIdle() } }
    var diagnostics: Drive? { didSet { resumeDiscoveryIfIdle() } }
    var pending: [TransferPlan] = []
    var active: TransferPlan?
    var progress: TransferProgress?
    private(set) var pausing = false
    var last: TransferReport?
    var repairReport: VolumeRepair.Report?
    var repairProgress: VolumeRepair.Progress?
    @ObservationIgnored private var repairTask: Task<VolumeRepair.Report, Error>?
    @ObservationIgnored private var rebuildTask: Task<(URL,TransferReport), Error>?
    var saveRecovery = UserDefaults.standard.object(forKey: "keepLatestVerifiedCopy") as? Bool ?? true
    var hasRecovery = false
    @ObservationIgnored private var repairID: UUID?
    var resultAt: URL?
    var message: String?
    var error: String?
    var ejectAfter = false
    private(set) var loginStatus: SMAppService.Status
    private(set) var updatingLogin = false
    var launchAtLogin: Bool { loginStatus == .enabled }
    private(set) var changingDrive: Drive?
    private(set) var requestedMode: AccessMode?
    private(set) var connectionErrors = [UInt64: String]()
    var isAdding = false { didSet { resumeDiscoveryIfIdle() } }
    var restoring = false { didSet { resumeDiscoveryIfIdle() } }
    private struct Folder {
        let url: URL
        let target: TransferPlan.Target
        let owner: Drive?
        let macNames: Bool

        func matches(_ inventory: [Drive]) -> Bool {
            guard let owner else { return true }
            return inventory.contains { $0.sameMount(as: owner) }
        }
    }
    private var folder: Folder?
    var destination: URL? { folder?.url }
    var loadID = 0
    var opening = false { didSet { resumeDiscoveryIfIdle() } }
    private(set) var openingDriveID: UInt64?
    private var finderSelection: Drive?
    private static let waitTip = String(localized: "正在等待系统访问磁盘。若出现可移动宗卷提示，请核对应用后允许。")
    @ObservationIgnored private var pendingOpen: (id: UUID, drive: Drive?, task: Task<Void, Error>)?
    @ObservationIgnored private var openTimer: Task<Void, Never>?
    @ObservationIgnored private var openError: String?
    @ObservationIgnored private var scanID: UUID?
    @ObservationIgnored private var waiting: Set<UUID> = []
    private func showWaiting(_ id: UUID) {
        waiting.insert(id)
        if message == nil { message = Self.waitTip }
    }
    private func endWaiting(_ id: UUID) {
        waiting.remove(id)
        if waiting.isEmpty && message == Self.waitTip { message = nil }
    }
    var drive: Drive? { drives.first { $0.id == selection } ?? drives.first }
    var busy: Bool { activity != .idle || isAdding || restoring || choosingFiles || diagnostics != nil }
    var paused: [TransferPlan] { pending.filter { $0.id != active?.id } }
    var transferTo: URL? { destination ?? (drive?.mode != .readOnly ? drive?.root : nil) }
    var canAddFiles: Bool {
        transferTo != nil && !pausing && !isAdding && !restoring && !choosingFiles && preview == nil && diagnostics == nil
            && (activity == .idle || activity == .copying)
    }
    var canCheckNames: Bool { !busy && preview == nil }

    @ObservationIgnored private let services: Services
    @ObservationIgnored private var mediaEvents: MediaEvents?
    @ObservationIgnored private var attempted = [UInt64: Drive.DefaultAction]()
    private var choosingFiles = false { didSet { resumeDiscoveryIfIdle() } }
    @ObservationIgnored private var deferredDiscovery = false
    @ObservationIgnored private let journal: Journal
    @ObservationIgnored private var notices = [(NotificationCenter, NSObjectProtocol)]()
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var transferTask: Task<TransferReport, Error>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var schedule = [UUID]()
    @ObservationIgnored private var started = false
    @ObservationIgnored private var pauseCounter: UInt64 = 0

    init(journal: Journal? = nil, services: Services = Services()) {
        self.services = services
        loginStatus = services.loginStatus()
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.journal = journal ?? Journal(base: support.appendingPathComponent("org.example.ferry/Queue"))
        hasRecovery = FileManager.default.fileExists(atPath: self.journal.latestURL.path)
    }
    func start() {
        guard !started else { return }
        started = true
        let journal = self.journal
        restoring = true
        Task {
            defer { restoring = false }
            do {
                let (tasks, invalid) = try await Task.detached(priority: .userInitiated) {
                    var damaged = 0
                    let rows = try journal.pending { damaged += 1 }
                    return (rows, damaged)
                }.value
                pending = tasks
                if invalid > 0 { self.error = String(localized: "有 \(invalid) 条任务记录无法读取，已保留原始记录。") }
            } catch { self.error = String(localized: "无法读取上次的传输记录。\(error.localizedDescription)") }
        }
        // Subscribe before the initial snapshot. An insertion between subscribing
        // and publishing the first inventory cancels that stale snapshot.
        mediaEvents = MediaEvents { [weak self] in self?.refresh(after: 120, settle: true) }
        let ws = NSWorkspace.shared.notificationCenter
        for n in [
            NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification, NSWorkspace.didWakeNotification,
        ] {
            let token = ws.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refresh(after: 120, settle: true) }
            }
            notices.append((ws, token))
        }
        let active = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh(settle: true) }
        }
        notices.append((.default, active))
        refresh(settle: true)
    }

    deinit {
        for (center, observer) in notices { center.removeObserver(observer) }
    }

    var canChangeDisk: Bool { !busy && !opening && preview == nil }

    private func resumeDiscoveryIfIdle() {
        if deferredDiscovery && canChangeDisk {
            deferredDiscovery = false
            refresh(after: 100, settle: true)
        }
    }

    func refresh(after delay: Int = 0, settle: Bool = false) {
        if delay == 0 { loginStatus = services.loginStatus() }
        guard changingDrive == nil else { deferredDiscovery = true; return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            // Disk Arbitration, the mount table and the extension receipt are
            // published independently. Never poll while the app is idle.
            for wait in (settle ? [delay, 550, 1400] : [delay]) {
                if wait > 0 { try? await Task.sleep(for: .milliseconds(wait)) }
                guard !Task.isCancelled, let self else { return }
                let entries = await services.inventory()
                guard !Task.isCancelled, changingDrive == nil else { return }
                applyInventory(entries)
                let state = await services.extensionState()
                guard !Task.isCancelled, changingDrive == nil else { return }
                driver = state
                if startDefaultAccess() { return }
                let pendingReceipt = entries.contains { $0.handled && $0.receipt == nil }
                let waitingForExtension = state != .enabled && entries.contains { $0.native && $0.kernelReadOnly }
                if !entries.isEmpty && !pendingReceipt && !waitingForExtension { return }
            }
        }
    }

    private func applyInventory(_ entries: [Drive]) {
        let previous = drive
        drives = entries
        if let disk = finderSelection, !entries.contains(where: { $0.sameMount(as: disk) }) {
            finderSelection = nil
            if error == openError { error = nil }
        }
        if let request = pendingOpen, let disk = request.drive,
           !entries.contains(where: { $0.sameMount(as: disk) }) {
            finishOpening(request.id, failure: String(localized: "磁盘连接已改变，请重新选择。"))
        }
        if let previous, !entries.contains(where: { $0.sameMount(as: previous) }) {
            useRoot()
        }
        if !entries.contains(where: { $0.id == selection }) { selection = entries.first?.id }
        connectionErrors = connectionErrors.filter { id, _ in
            entries.contains { $0.id == id && $0.mode == .readOnly && ($0.native || $0.editable) }
        }
        loadID += 1
    }

    @discardableResult
    private func startDefaultAccess() -> Bool {
        guard started, driver == .enabled, let store = services.policy else { return false }
        for d in drives where attempted[d.id] != .requestWrite {
            guard let action = d.defaultAction(policy: store) else { continue }
            if attempted[d.id] == action { continue }
            guard canChangeDisk else { deferredDiscovery = true; return false }
            // At most one handoff and one location fallback per connection.
            // The resulting unmount/mount notifications must not loop.
            change(d, to: action == .requestWrite ? .readWrite : nil, automatic: true)
            return true
        }
        return false
    }

    func pickDrive(_ id: UInt64) {
        guard canChangeDisk, drives.contains(where: { $0.id == id }) else { return }
        selection = id
        useRoot()
        clearResult()
    }
    func clearResult() {
        error = nil
        message = nil
        last = nil
        repairReport = nil
        resultAt = nil
    }
    func needsFinderSelection(_ disk: Drive) -> Bool {
        finderSelection?.sameMount(as: disk) == true
    }

    func openDrive(_ d: Drive) {
        guard changingDrive == nil, activity != .repairing,
              !opening, !choosingFiles, diagnostics == nil, preview == nil else { return }
        if needsFinderSelection(d) {
            choosingFiles = true
            defer { choosingFiles = false }
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = false
            panel.directoryURL = URL(fileURLWithPath: "/Volumes", isDirectory: true)
            panel.prompt = String(localized: "选择并打开")
            panel.message = String(localized: "请选择磁盘「\(d.label)」的根目录。只在访达中打开，不会复制文件。")
            NSApp.activate()
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            openChosenRoot(chosen, for: d)
        } else {
            reveal(d.root, requiring: d)
        }
    }

    func openChosenRoot(_ url: URL, for d: Drive) {
        guard needsFinderSelection(d), url.isFileURL, url.path == d.root.path,
              drives.contains(where: { $0.sameMount(as: d) }) else {
            openError = String(localized: "请选择原磁盘的根目录。")
            error = openError
            return
        }
        reveal(url, requiring: d)
    }

    // Synchronous NSWorkspace.selectFile(nil, ...) also goes through
    // LaunchServices and can block a cooperative worker on removable media.
    nonisolated private static func showInFinder(_ url: URL) async throws {
        try Task.checkCancellation()
        _ = try await NSWorkspace.shared.open(url, configuration: .init())
    }
    func reveal(_ url: URL, requiring drive: Drive? = nil) {
        guard !opening else { return }
        let op = Task.detached(priority: .userInitiated) {
            if let drive, drive.root.path != url.path || !Drive.list().contains(where: { $0.sameMount(as: drive) }) {
                throw DeliveryError(String(localized: "磁盘已断开。"))
            }
            try await Hub.showInFinder(url)
        }
        trackOpening(op, drive: drive)
    }

    func trackOpening(_ op: Task<Void, Error>, drive: Drive? = nil, timeout: Duration = .seconds(8)) {
        guard !opening else { op.cancel(); return }
        if error == openError { error = nil }
        openError = nil
        let id = UUID(), start = ContinuousClock.now
        pendingOpen = (id, drive, op)
        opening = true
        // A system call may ignore cancellation. The UI deadline must not
        // wait for the worker to return, even when the volume disappears.
        openTimer = Task { [weak self] in
            do {
                try await Task.sleep(until: start + min(timeout, .milliseconds(250)), clock: .continuous)
                if self?.pendingOpen?.id == id { self?.openingDriveID = drive?.id }
                if timeout > .seconds(2) {
                    try await Task.sleep(until: start + .seconds(2), clock: .continuous)
                    if self?.pendingOpen?.id == id { self?.showWaiting(id) }
                }
                try await Task.sleep(until: start + timeout, clock: .continuous)
            } catch { return }
            let text = drive == nil
                ? String(localized: "打开超时，已停止等待。请在访达侧边栏打开磁盘，或稍后重试。")
                : String(localized: "打开超时。点「选择并打开」确认磁盘位置，或从访达侧边栏打开。")
            self?.finishOpening(id, failure: text)
        }
        Task { [weak self] in
            do {
                try await op.value
                self?.finishOpening(id)
            } catch {
                guard self?.pendingOpen?.id == id else { return }
                self?.finishOpening(id, failure: String(localized: "打开失败。") + error.localizedDescription)
                self?.refresh()
            }
        }
    }

    private func finishOpening(_ id: UUID, failure: String? = nil) {
        guard let request = pendingOpen, request.id == id else { return }
        pendingOpen = nil
        openTimer?.cancel()
        openTimer = nil
        if let d = request.drive, drives.contains(where: { $0.sameMount(as: d) }) {
            if failure != nil { finderSelection = d }
            else if needsFinderSelection(d) { finderSelection = nil }
        }
        if let failure {
            request.task.cancel()
            openError = failure
            error = failure
        }
        endWaiting(id)
        openingDriveID = nil
        opening = false
    }

    func settings() {
        if #available(macOS 27, *), FSClient.shared.openFileSystemExtensionsSettings() { return }
        if let link = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(link)
        }
    }
    func login(_ value: Bool) {
        guard !updatingLogin else { return }
        loginStatus = services.loginStatus()
        if value && loginStatus == .requiresApproval {
            services.loginSettings()
            return
        }
        guard value != launchAtLogin || loginStatus == .requiresApproval else { return }
        updatingLogin = true
        Task {
            defer { updatingLogin = false }
            do { try await services.setLogin(value) }
            catch { self.error = String(localized: "无法更新登录项。\(error.localizedDescription)") }
            loginStatus = services.loginStatus()
            if value && loginStatus == .requiresApproval { services.loginSettings() }
        }
    }

    private func mountedAgain(_ d: Drive) async throws -> Drive {
        // The callback can precede publication of the new mount and its receipt.
        for delay in [0, 80, 180, 360, 700] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            let fresh = await services.inventory()
            guard let current = fresh.first(where: { $0.id == d.id && $0.bsd == d.bsd }) else { continue }
            guard current.handled, let receipt = current.receipt,
                receipt.instance != d.receipt?.instance else { continue }
            if let previous = d.receipt, receipt.key != previous.key {
                throw DeliveryError(String(localized: "磁盘身份已改变，请重新选择。"))
            }
            applyInventory(fresh)
            return current
        }
        throw DeliveryError(String(localized: "未能确认轻渡已接管此盘。请检查扩展或重新接入。"))
    }

    func selectAccess(_ mode: AccessMode, for disk: Drive) {
        guard canChangeDisk, disk.editable, mode != disk.mode else { return }
        guard drive?.sameMount(as: disk) == true else {
            error = String(localized: "磁盘连接已改变，请重新选择。")
            return
        }
        change(disk, to: mode)
    }

    func retryAccess(_ d: Drive) {
        guard canChangeDisk, connectionErrors[d.id] != nil, drive?.sameMount(as: d) == true,
              let store = services.policy else { return }
        // A failed handoff can leave a newly managed, system-read-only mount.
        // Retry only a still-eligible automatic action, never a manual opt-in.
        guard let action = d.defaultAction(policy: store) else {
            connectionErrors[d.id] = nil
            refresh()
            return
        }
        change(d, to: action == .requestWrite ? .readWrite : nil, automatic: true)
    }

    func change(_ d: Drive, to mode: AccessMode? = nil, eject: Bool = false, automatic: Bool = false) {
        guard canChangeDisk else { return }
        guard eject || d.native || d.handled else { return }
        if eject && d.siblings != 0 {
            error = String(localized: "同一设备还有其他分区，请从访达弹出整个设备。")
            return
        }
        if !automatic { error = nil; message = nil }
        connectionErrors[d.id] = nil
        attempted[d.id] = automatic && d.native ? .remount : .requestWrite
        refreshTask?.cancel()
        changingDrive = d
        requestedMode = mode
        activity = eject ? .ejecting : .remounting
        Task {
            defer {
                changingDrive = nil
                requestedMode = nil
                deferredDiscovery = false
                activity = .idle
                refresh(after: 100, settle: true)
            }
            var previous: AccessMode?
            var saved = false
            do {
                if let mode {
                    guard d.editable, let receipt = d.receipt, let store = services.policy,
                        store.receipt(d.bsd)?.instance == receipt.instance,
                        drives.filter({ $0.receipt?.key == receipt.key }).count == 1
                    else { throw DeliveryError(String(localized: "磁盘身份不唯一或暂时不可写，未更改设置。")) }
                    previous = try store.preference(for: receipt.key)
                    if automatic && previous != nil { return }
                    try store.set(mode, for: receipt.key)
                    saved = true
                }
                try await services.change(d, eject)
                if eject {
                    if selection == d.id { useRoot() }
                    message = String(localized: "\(d.label) 已安全弹出。")
                } else {
                    let current = try await mountedAgain(d)
                    if let mode, current.mode != mode {
                        throw DeliveryError(current.receipt?.warning ?? String(localized: "未切换到\(mode.title)，请检查系统权限。"))
                    }
                    if !automatic {
                        selection = d.id
                        useRoot()
                    }
                }
            } catch {
                if saved, let mode, let key = d.receipt?.key, let store = services.policy {
                    do { try store.restore(previous, for: key, replacing: mode) }
                    catch {
                        self.error = String(localized: "无法恢复上次权限。请检查设置后再连接。")
                        return
                    }
                }
                if automatic {
                    connectionErrors[d.id] = error.localizedDescription
                    if !(await services.inventory()).contains(where: { $0.id == d.id }) {
                        self.error = "「\(d.label)」\(error.localizedDescription)"
                    }
                } else { self.error = error.localizedDescription }
            }
        }
    }

    func choose(_ action: FileAction = .copy) {
        let checking = action == .checkNames
        guard checking ? canCheckNames : canAddFiles else { return }
        let selected = drive
        let target = transferTo
        choosingFiles = true
        defer { choosingFiles = false }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = checking ? String(localized: "检查") : String(localized: "复制并校验")
        if checking {
            panel.title = String(localized: "检查 Windows 文件名")
            panel.message = String(localized: "选择文件或文件夹，仅检查名称，不会复制或改名。")
        }
        NSApp.activate()
        if panel.runModal() == .OK {
            if !checking {
                guard let selected, transferTo == target, drive?.sameMount(as: selected) == true else {
                    error = String(localized: "目标磁盘已改变，请重新选择。")
                    return
                }
            }
            prepare(panel.urls, action: action)
        }
    }
    func chooseDestination() {
        guard !busy, let selected = drive, selected.mode != .readOnly else { return }
        choosingFiles = true
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = destination ?? selected.root
        panel.prompt = String(localized: "选择目标位置")
        guard panel.runModal() == .OK, let url = panel.url else { choosingFiles = false; return }
        Task {
            defer { choosingFiles = false }
            do { try await setDestination(url, for: selected) }
            catch { self.error = error.localizedDescription }
        }
    }

    func useRoot() {
        folder = nil
        ejectAfter = false
    }

    func setDestination(_ url: URL, for selected: Drive?) async throws {
        let inventory = drives
        let choice = try await Task.detached(priority: .userInitiated) {
            var macNames = false
            let target = try TransferPlan.Target(url) { macNames = $0.macNames }
            let path = target.url.path
            let owner = inventory.filter { path == $0.root.path || path.hasPrefix($0.root.path + "/") }
                .max { $0.root.path.count < $1.root.path.count }
            return Folder(url: url, target: target, owner: owner, macNames: macNames)
        }.value
        guard selected.map({ drive?.sameMount(as: $0) == true }) ?? true, choice.matches(drives) else {
            throw DeliveryError(String(localized: "磁盘已改变，请重新选择。"))
        }
        folder = choice
        ejectAfter = false
        clearResult()
    }

    func prepare(_ sources: [URL], action: FileAction = .copy) {
        guard !restoring, !pausing, !isAdding, !sources.isEmpty, scanTask == nil, preview == nil, diagnostics == nil,
            activity == .idle || (action == .copy && activity == .copying)
        else { return }
        let target = action == .checkNames ? nil : transferTo
        guard action == .checkNames || target != nil else { return }
        let selected = action == .checkNames ? nil : drive
        let choice = action == .checkNames ? nil : folder
        let macNames = selected != nil && (choice?.macNames ?? (selected?.fs == "apfs" || selected?.fs == "hfs"))
        guard choice?.matches(drives) != false else {
            error = String(localized: "目标磁盘已改变，请重新选择。")
            return
        }
        #if FERRY_APP_STORE
        if let target {
            choosingFiles = true
            defer { choosingFiles = false }
            do { try StoreAccess.directory(target) }
            catch is CancellationError { return }
            catch { self.error = error.localizedDescription; return }
            guard target == transferTo, selected.map({ drive?.sameMount(as: $0) == true }) ?? (drive == nil) else {
                error = String(localized: "目标磁盘已改变，请重新选择。")
                return
            }
        }
        #endif
        let id = UUID()
        scanID = id
        Task {
            try? await Task.sleep(for: .seconds(3))
            if scanID == id { showWaiting(id) }
        }
        isAdding = true
        if activity == .idle {
            if action == .checkNames {
                activity = .checkingNames
                error = nil
            } else {
                activity = .scanning
                clearResult()
            }
        }
        let scan = Task.detached(priority: .userInitiated) {
            let plan = try TransferPlan.prepare(sources, to: target, preferMacNames: macNames, expectedTarget: choice?.target,
                                                cancelled: { Task.isCancelled })
            return (plan, try TransferReview(plan: plan, drive: selected, macNames: macNames))
        }
        scanTask = Task {
            defer {
                if activity == .scanning || activity == .checkingNames { activity = .idle }
                isAdding = false
                scanTask = nil
                scanID = nil
                endWaiting(id)
            }
            do {
                let (plan, review) = try await withTaskCancellationHandler {
                    try await scan.value
                } onCancel: {
                    scan.cancel()
                }
                try Task.checkCancellation()
                if let selected, target != nil {
                    let live = await services.inventory()
                    try Task.checkCancellation()
                    guard choice?.matches(live) != false, live.contains(where: { $0.sameMount(as: selected) }),
                        drive?.sameMount(as: selected) == true, target == transferTo else {
                        throw DeliveryError(String(localized: "目标磁盘已改变，未开始传输。"))
                    }
                }
                if let review {
                    preview = review
                } else {
                    await enqueue(plan)
                }
            } catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }

    func confirm(_ review: TransferReview, skipIssues: Bool = false) async {
        guard preview?.id == review.id, !review.plan.isPreview,
            let plan = skipIssues ? review.remaining : review.plan else { return }
        if let disk = review.drive, drive?.sameMount(as: disk) != true || folder?.matches(drives) == false {
            preview = nil
            error = String(localized: "目标磁盘已改变，未开始传输。")
            return
        }
        await enqueue(plan)
    }

    func enqueue(_ plan: TransferPlan) async {
        guard !restoring, !plan.isPreview, !pending.contains(where: { $0.id == plan.id })
        else { return }
        let generation = pauseCounter
        let journal = self.journal
        isAdding = true
        preview = nil
        if activity == .idle { activity = .scanning }
        defer {
            isAdding = false
            if activity == .scanning { activity = .idle }
        }
        do {
            try await Task.detached(priority: .userInitiated) { try journal.add(plan) }.value
            pending.append(plan)
            if pauseCounter == generation && !Task.isCancelled {
                resume(plan, newlyAdded: true)
            } else {
                message = String(localized: "任务已保存，可以稍后继续。")
            }
        } catch { self.error = String(localized: "无法保存续传记录。\(error.localizedDescription)") }
    }
    func resume(_ plan: TransferPlan, newlyAdded: Bool = false) {
        guard !pausing, diagnostics == nil, activity != .measuring,
              pending.contains(where: { $0.id == plan.id }), active?.id != plan.id else { return }
        #if FERRY_APP_STORE
        if !newlyAdded {
            choosingFiles = true
            defer { choosingFiles = false }
            do {
                try StoreAccess.directory(plan.target.url)
                try StoreAccess.originals(plan)
            } catch is CancellationError { return }
            catch { self.error = error.localizedDescription; return }
        }
        #endif
        if !schedule.contains(plan.id) { schedule.append(plan.id) }
        next()
    }
    func forget(_ plan: TransferPlan) {
        guard active?.id != plan.id else { return }
        do {
            try journal.forget(plan.id)
            pending.removeAll { $0.id == plan.id }
            schedule.removeAll { $0 == plan.id }
            message = String(localized: "已移除任务。磁盘上若有 .partial 文件，会保留供检查。")
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    func pause() {
        if active != nil { pausing = true }
        pauseCounter &+= 1
        schedule.removeAll()
        scanTask?.cancel()
        transferTask?.cancel()
        repairTask?.cancel()
        rebuildTask?.cancel()
    }

    private func next() {
        guard active == nil, !schedule.isEmpty else { return }
        let id = schedule.removeFirst()
        guard let plan = pending.first(where: { $0.id == id }) else { return }
        clearResult()
        active = plan
        progress = nil
        activity = .copying
        let journal = journal
        let remember = saveRecovery
        let job = Task.detached(priority: .userInitiated) { [weak self] in
            try await Delivery(
                plan, journal: journal, saveRecovery: remember,
                onProgress: { [weak self] p in
                    Task { @MainActor in
                        if self?.active?.id == id {
                            self?.endWaiting(id)
                            self?.progress = p
                        }
                    }
                }
            ).runCancellable()
        }
        transferTask = job
        Task {
            try? await Task.sleep(for: .seconds(3))
            if active?.id == id && progress == nil { showWaiting(id) }
        }
        Task {
            do {
                last = try await job.value
                if last?.recoverySaved == true { hasRecovery = true }
                if last?.recoverySaved == false {
                    message = String(localized: "已完成交付，但未能保存本次恢复记录。请保留原件。")
                }
                resultAt = plan.outputDirectory
                pending.removeAll { $0.id == id }
            } catch is CancellationError { message = String(localized: "已暂停。可以从已写入的位置继续。") } catch {
                self.error = error.localizedDescription
                schedule.removeAll()
            }
            endWaiting(id)
            active = nil
            pausing = false
            progress = nil
            transferTask = nil
            activity = .idle
            if !schedule.isEmpty {
                next()
                return
            }
            if last != nil, !isAdding, pending.isEmpty, scanTask == nil, preview == nil, ejectAfter,
                let d = drive,
                plan.target.url.path == d.root.path
            {
                ejectAfter = false
                if canChangeDisk && d.siblings == 0 {
                    change(d, eject: true)
                } else {
                    message = String(localized: "传输已完成，磁盘仍在使用。请稍后手动弹出。")
                    refresh()
                }
            } else {
                refresh()
            }
        }
    }
    func remember(_ enabled: Bool) {
        guard !busy else { return }
        if !enabled && hasRecovery {
            let alert = NSAlert()
            alert.messageText = String(localized: "关闭并清除本机恢复记录？")
            alert.informativeText = String(localized: "只移除保存在这台 Mac 上的路径与校验信息，原件和副本保留。")
            alert.addButton(withTitle: String(localized: "清除记录"))
            alert.addButton(withTitle: String(localized: "取消"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            do { try FileManager.default.removeItem(at: journal.latestURL) }
            catch { self.error = error.localizedDescription; return }
            hasRecovery = false
        }
        saveRecovery = enabled
        UserDefaults.standard.set(enabled, forKey:"keepLatestVerifiedCopy")
    }

    func chooseRebuild() {
        guard !busy, hasRecovery else { return }
        #if FERRY_APP_STORE
        choosingFiles = true
        do { try StoreAccess.originals(journal.latest().plan) }
        catch is CancellationError { choosingFiles = false; return }
        catch { choosingFiles = false; self.error = error.localizedDescription; return }
        choosingFiles = false
        #endif
        let folder = NSOpenPanel()
        folder.canChooseFiles = false
        folder.canChooseDirectories = true
        folder.canCreateDirectories = true
        folder.prompt = String(localized: "从原件恢复")
        folder.message = String(localized: "请选择内置盘上的保存位置。需要上次传输的原件，程序会核对原始校验记录，再生成新的恢复文件夹。")
        if folder.runModal() == .OK, let url = folder.url { rebuild(in: url) }
    }

    func rebuild(in directory: URL) {
        guard !busy, preview == nil else { return }
        clearResult()
        activity = .repairing
        let id = UUID(), journal = journal
        repairID = id
        repairProgress = .init(String(localized: "正在读取上次校验记录"))
        let job = Task.detached(priority:.userInitiated) { [weak self] in
            try journal.rebuild(in:directory) { [weak self] p in
                Task { @MainActor in
                    if self?.repairID == id {
                        self?.repairProgress = .init(p.phase == .copy ? String(localized: "正在从原件恢复") : String(localized: "正在回读核对恢复副本"),p.fraction)
                    }
                }
            }
        }
        rebuildTask = job
        Task {
            defer {
                rebuildTask = nil
                repairID = nil
                repairProgress = nil
                activity = .idle
            }
            do {
                let result = try await job.value
                resultAt = result.0
                last = result.1
            } catch is CancellationError { message = String(localized: "已取消恢复，现有文件保留。") }
            catch { self.error = error.localizedDescription }
        }
    }

    func chooseRepair(_ drive: Drive?) {
        guard !busy, preview == nil else { return }
        let source: VolumeRepair.Source
        let detail: String
        if let drive {
            #if FERRY_APP_STORE
            return
            #else
            guard drive.isNTFS, !drive.unconfirmed else { return }
            guard drive.mode == .readOnly else {
                error = String(localized: "请先关闭盘上文件，切换到「只读」再检查。")
                return
            }
            if let receipt = drive.receipt, !receipt.canInspectCopy {
                error = receipt.warning ?? String(localized: "无法确认只读磁盘状态。")
                return
            }
            attempted[drive.id] = .requestWrite
            source = .volume(drive)
            detail = String(localized: "将短暂卸载「\(drive.label)」，只读复制整个分区后重新只读挂载。系统可能要求授权读取。")
            #endif
        } else {
            let picker = NSOpenPanel()
            picker.canChooseDirectories = false
            picker.canChooseFiles = true
            picker.allowsMultipleSelection = false
            picker.message = String(localized: "请选择单个 NTFS 分区的原始镜像（.img、.ntfs 或 .raw）。")
            picker.allowedContentTypes = ["img", "ntfs", "raw"].compactMap { UTType(filenameExtension: $0) }
            guard picker.runModal() == .OK, let url = picker.url else { return }
            source = .image(url)
            detail = String(localized: "只读检查「\(url.lastPathComponent)」，在独立副本中修复。")
        }
        let folder = NSOpenPanel()
        folder.canChooseDirectories = true
        folder.canChooseFiles = false
        folder.canCreateDirectories = true
        folder.prompt = String(localized: "开始检查")
        folder.message = detail + String(localized: "\n原件保留。请选择内置盘上的私密文件夹，需能容纳整个分区。镜像可能包含已删除内容。")
        guard folder.runModal() == .OK, let destination = folder.url else { return }
        recover(source, in: destination)
    }

    func recover(_ source: VolumeRepair.Source, in folder: URL) {
        guard !busy, preview == nil else { return }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/FerryCheck")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            error = String(localized: "未找到内置检查器，请使用完整的轻渡应用。")
            return
        }
        clearResult()
        ejectAfter = false
        activity = .repairing
        let id = UUID()
        repairID = id
        repairProgress = .init(String(localized: "正在准备只读检查"))
        let operation = VolumeRepair(helper: helper) { [weak self] status in
            Task { @MainActor in
                if self?.repairID == id { self?.repairProgress = status }
            }
        }
        let job = Task.detached(priority: .userInitiated) {
            let activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                                  reason: String(localized: "核验 NTFS 修复副本"))
            defer { ProcessInfo.processInfo.endActivity(activity) }
            return try operation.run(source, in: folder)
        }
        repairTask = job
        Task {
            defer {
                repairTask = nil
                repairProgress = nil
                repairID = nil
                activity = .idle
                refresh()
            }
            do { repairReport = try await job.value }
            catch is CancellationError { message = String(localized: "检查已取消。原始数据未改动。") }
            catch { self.error = error.localizedDescription }
        }
    }

    func showImage(_ file: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }
    #if !FERRY_APP_STORE
    func openImage(_ result: VolumeRepair.Report) {
        guard !busy, !opening, let url=result.image, let stamp=result.imageStamp else { return }
        let op=Task.detached(priority:.userInitiated) {
            let volume=try DriveCapture.attachReadOnly(url,expected:stamp)
            try await Hub.showInFinder(volume.root)
        }
        trackOpening(op, timeout: .seconds(60))
    }

    #endif
    func exportReport() {
        guard let last else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = String(localized: "轻渡-校验报告.json")
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                do {
                    try await Task.detached(priority: .userInitiated) { try last.export(to: url) }.value
                } catch { self.error = error.localizedDescription }
            }
        }
    }
}

/// Disk Arbitration covers mount-point changes even if Finder does not issue
/// workspace notifications. The callbacks and session teardown run on main.
@MainActor private final class MediaEvents {
    private let session: DASession
    private let changed: () -> Void

    init?(_ changed: @escaping () -> Void) {
        guard let session = DASessionCreate(nil) else { return nil }
        self.session = session
        self.changed = changed
        let context = Unmanaged.passUnretained(self).toOpaque()
        let keys = [kDADiskDescriptionVolumePathKey, kDADiskDescriptionVolumeNameKey] as CFArray
        DARegisterDiskDescriptionChangedCallback(session, nil, keys, { _, _, ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { Unmanaged<MediaEvents>.fromOpaque(ctx).takeUnretainedValue().changed() }
        }, context)
        DARegisterDiskAppearedCallback(session, nil, { _, ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { Unmanaged<MediaEvents>.fromOpaque(ctx).takeUnretainedValue().changed() }
        }, context)
        DARegisterDiskDisappearedCallback(session, nil, { _, ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { Unmanaged<MediaEvents>.fromOpaque(ctx).takeUnretainedValue().changed() }
        }, context)
        DASessionSetDispatchQueue(session, .main)
    }

    deinit { DASessionSetDispatchQueue(session, nil) }
}
