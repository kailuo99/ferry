import AppKit
import SwiftUI

func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
private let ferryTint = Color(
    nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 0.35, green: 0.88, blue: 0.80, alpha: 1)
            : NSColor(srgbRed: 0.00, green: 0.39, blue: 0.36, alpha: 1)
    })

struct MainWindow: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let hub: Hub
    let updates: AppUpdates

    var body: some View {
        Dashboard(hub: hub, updates: updates, reduceTransparency: reduceTransparency)
            .containerBackground(
                reduceTransparency ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor)) : AnyShapeStyle(.thinMaterial),
                for: .window)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .disabled(hub.activity == .updating)
    }
}

struct Dashboard: View {
    @Bindable var hub: Hub
    var updates = AppUpdates()
    var reduceTransparency = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var targeted = false
    @State private var forget: TransferPlan?
    @State private var about = false
    @State private var showLicense = false

    private var actionTint: Color {
        scheme == .dark ? Color(red: 0.54, green: 0.81, blue: 0.76) : ferryTint
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            if let disk = hub.drive {
                driveHeader(disk)
                capacity(disk)
                access(disk)
                actions(disk)
            } else if hub.loadID == 0 {
                ProgressView("正在查找 NTFS 磁盘…").frame(maxWidth: .infinity, minHeight: 184)
            } else {
                empty
            }
            if let progress = hub.repairProgress {
                HStack {
                    Label(progress.step, systemImage: "externaldrive.badge.checkmark")
                    Spacer()
                    Button("取消", action: hub.pause)
                }
                ProgressView(value: progress.fraction).tint(ferryTint)
            } else {
                transfer
            }
            results
            if let error = hub.error {
                notice(error, symbol: "exclamationmark.triangle.fill", isError: true)
            } else if let message = hub.message {
                notice(message, symbol: "info.circle")
            }
            updateNotice
        }
        .padding(.horizontal, 24).padding(.top, 13).padding(.bottom, 20)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            if reduceTransparency {
                Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
            } else {
                RadialGradient(colors: [
                    Color(red: 0.06, green: 0.80, blue: 0.69).opacity(scheme == .dark ? 0.15 : 0.12),
                    .clear
                ], center: .topLeading, startRadius: 0, endRadius: 306).ignoresSafeArea()
            }
        }
        .overlay {
            if targeted && hub.canAddFiles {
                RoundedRectangle(cornerRadius: 18).strokeBorder(ferryTint, lineWidth: 2)
                    .background(ferryTint.opacity(0.10), in: .rect(cornerRadius: 18))
                    .padding(6).allowsHitTesting(false)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: targeted)
        .dropDestination(for: URL.self) { urls, _ in
            guard !urls.isEmpty, hub.canAddFiles else { return false }
            hub.prepare(urls)
            return true
        } isTargeted: { targeted = $0 }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Menu { settings } label: {
                    Label("更多工具", systemImage: "gearshape")
                }.help("更多工具")
            }
        }
        .sheet(item: $hub.preview) { review in
            Review(review: review, submit: { skip in
                Task { await hub.confirm(review, skipIssues: skip) }
            }, dismiss: { hub.preview = nil })
        }
        .sheet(isPresented: $about) { aboutView }
        .alert("移除传输记录？", isPresented: Binding(get: { forget != nil }, set: { if !$0 { forget = nil } })) {
            Button("取消", role: .cancel) {}
            Button("移除") { if let p = forget { hub.forget(p) } }
        } message: {
            Text("已写入的文件会保留在目标位置，移除后无法继续这项任务。")
        }
    }

    @ViewBuilder private var results: some View {
        if let result = hub.repairReport {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "checkmark.shield.fill").font(.title2).foregroundStyle(ferryTint)
                VStack(alignment: .leading, spacing: 4) {
                    Text(result.image == nil ? String(localized: "未发现可识别的卷错误") : String(localized: "修复副本已通过复检")).font(.headline)
                    Text(String(localized: "\(result.records) 条记录 · \(result.streams) 个数据流 · 原件保留"))
                        .font(.callout).foregroundStyle(.secondary)
                    if !result.fixes.isEmpty {
                        Text(result.fixes.joined(separator: String(localized: "、"))).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let url = result.image {
                    Button { hub.showImage(url) } label: { Image(systemName: "folder") }.help("显示镜像文件")
                    Button("只读打开") { hub.openImage(result) }.disabled(hub.opening || hub.busy)
                }
            }
        }
        if let last = hub.last {
            HStack(spacing: 10) {
                Image(systemName: last.skippedItems == nil ? "checkmark.seal.fill" : "info.circle.fill")
                    .foregroundStyle(ferryTint).font(.title2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(String(localized: "\(last.files.count) 个文件校验通过")).fontWeight(.medium)
                    if let skipped = last.skippedItems {
                        Text(String(localized: "已跳过 \(skipped) 项，未复制")).font(.callout).foregroundStyle(.secondary)
                    }
                    Text(
                        String(localized: "\(bytes(last.totalBytes)) · \(String(format:"%.1f",last.elapsed)) 秒")
                            + (last.reusedBytes > 0 ? String(localized: " · 续传节省 \(bytes(last.reusedBytes))") : "")
                    )
                    .foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                if let at = hub.resultAt, hub.message == nil {
                    Button {
                        hub.reveal(at)
                    } label: {
                        Image(systemName: "folder")
                    }.help("显示副本")
                }
                Button("导出报告", action: hub.exportReport).controlSize(.small)
            }
        }
        if !hub.paused.isEmpty {
            VStack(alignment: .leading, spacing: 9) {
                Text(hub.active == nil ? String(localized: "待继续") : String(localized: "等待中")).font(.headline)
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(hub.paused) { p in
                            HStack {
                                Text(p.roots.first ?? String(localized: "文件")).lineLimit(1).truncationMode(.middle)
                                Text(bytes(p.bytes)).foregroundStyle(.secondary)
                                Spacer()
                                if hub.active == nil {
                                    Button("继续") { hub.resume(p) }.disabled(hub.busy)
                                }
                                Button {
                                    forget = p
                                } label: {
                                    Image(systemName: "xmark.circle")
                                }
                                .buttonStyle(.plain).help("从队列移除")
                            }.controlSize(.small)
                        }
                    }
                }.frame(height: min(92, CGFloat(hub.paused.count) * 32))
            }
        }
    }

    @ViewBuilder private var settings: some View {
        if hub.loginStatus == .requiresApproval {
            Button("登录时启动，等待系统批准…") { hub.login(true) }
            Button("移除登录项") { hub.login(false) }.disabled(hub.updatingLogin)
        } else {
            Toggle("登录时启动", isOn: Binding(get: { hub.launchAtLogin }, set: hub.login))
                .disabled(hub.updatingLogin)
        }
        Button("文件系统扩展…", action: hub.settings)
        Button("刷新磁盘") { hub.refresh() }.keyboardShortcut("r")
        Divider()
        Button("检查 Windows 文件名…") { hub.choose(.checkNames) }.disabled(!hub.canCheckNames)
        Menu("检查与恢复") {
            if let d = hub.drive, d.mode == .readOnly, d.receipt?.canInspectCopy != false {
                Button(String(localized: "检查「\(d.label)」的副本…")) { hub.chooseRepair(d) }
            }
            Button("检查 NTFS 镜像…") { hub.chooseRepair(nil) }
            Divider()
            if hub.hasRecovery { Button("从原件恢复上次副本…", action: hub.chooseRebuild) }
            Toggle("保留上次传输的恢复记录", isOn: Binding(get: { hub.saveRecovery }, set: hub.remember))
        }.disabled(hub.busy || hub.opening)
        Button("检查更新…") { updates.check() }.disabled(!updates.canCheck)
        Button("关于轻渡 NTFS") { about = true }
        Divider()
        Button("退出轻渡") { NSApp.terminate(nil) }.disabled(hub.busy)
    }

    @ViewBuilder private var updateNotice: some View {
        switch updates.state {
        case .idle:
            EmptyView()
        case .checking, .installing:
            HStack {
                ProgressView().controlSize(.small)
                Text(hub.activity != .updating ? String(localized: "正在检查本地更新…") : String(localized: "正在安装更新并重新打开轻渡…"))
            }.font(.callout)
        case .notice(let text):
            VStack(alignment: .leading, spacing: 8) {
                Label("检查更新", systemImage: "arrow.triangle.2.circlepath").font(.headline)
                Text(text).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                HStack {
                    Button("选择更新包…", action: updates.choosePackage)
                    Button("关闭", action: updates.dismiss)
                }
            }
        case .ready(let update):
            VStack(alignment: .leading, spacing: 8) {
                Label(String(localized: "轻渡 \(update.next.label) 已就绪"), systemImage: "checkmark.shield")
                    .font(.headline).foregroundStyle(actionTint)
                Text(hub.updateBlocker ?? String(localized: "当前为 \(update.current.label)。安装后会重新打开轻渡，暂停的任务会保留。"))
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("安装并重启轻渡") { updates.install(on: hub) }
                        .buttonStyle(.borderedProminent).tint(ferryTint).disabled(hub.updateBlocker != nil)
                    Button("取消更新", action: updates.dismiss)
                }
            }
        }
    }

    private var empty: some View {
        let needsSetup = hub.driver == .disabled
        return VStack(spacing: 9) {
            DiskMark(connected: false).padding(.bottom, 7)
            Text(needsSetup ? String(localized: "启用 NTFS 读写") : String(localized: "请连接 NTFS 磁盘"))
                .font(.system(size: 19, weight: .semibold))
            Text(needsSetup ? String(localized: "在文件系统扩展中打开「轻渡 NTFS」。") : String(localized: "接入后自动识别，新磁盘默认使用读写模式。"))
                .font(.callout).foregroundStyle(.secondary)
            if needsSetup {
                Button("打开系统设置", action: hub.settings)
                    .buttonStyle(.glassProminent).tint(actionTint).controlSize(.large).padding(.top, 7)
            } else if hub.driver == .unknown {
                Button("重新检查扩展") { hub.refresh() }.controlSize(.small)
            }
        }.multilineTextAlignment(.center).frame(maxWidth: .infinity, minHeight: 184)
    }

    private func driveHeader(_ d: Drive) -> some View {
        HStack(spacing: 15) {
            DiskMark(connected: true)
            VStack(alignment: .leading, spacing: 5) {
                if hub.drives.count > 1 {
                    Menu {
                        ForEach(hub.drives) { drive in
                            Button {
                                hub.pickDrive(drive.id)
                            } label: {
                                if drive.id == d.id {
                                    Label("\(drive.label) · \(drive.bsd)", systemImage: "checkmark")
                                } else {
                                    Text("\(drive.label) · \(drive.bsd)")
                                }
                            }
                        }
                    } label: {
                        driveName(d.label)
                    }
                    .menuStyle(.borderlessButton)
                    .disabled(hub.busy || hub.opening)
                    .help(String(localized: "切换磁盘，共 \(hub.drives.count) 块"))
                } else {
                    driveName(d.label)
                }
                Text([d.bus, d.receipt?.storage?.title ?? d.model, "NTFS"].filter { !$0.isEmpty }
                    .joined(separator: "  ·  "))
                    .font(.callout).foregroundStyle(.primary.opacity(0.70)).lineLimit(1).truncationMode(.middle)
                    .help("\(d.model)   /dev/\(d.bsd)")
            }.frame(maxWidth: .infinity, alignment: .leading)
            if d.editable {
                Menu {
                    Picker("访问方式", selection: Binding(
                        get: { d.mode }, set: { hub.selectAccess($0, for: d) }
                    )) {
                        ForEach([AccessMode.readWrite, .addOnly, .readOnly], id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }.pickerStyle(.inline).labelsHidden()
                } label: {
                    modeLabel(d)
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                .menuOrder(.fixed).fixedSize()
                .allowsWindowActivationEvents()
                .disabled(!hub.canChangeDisk)
                .help("切换访问方式")
            } else {
                modeLabel(d)
            }
        }
    }

    private func driveName(_ name: String) -> some View {
        Text(name).font(.system(size: 22, weight: .semibold))
            .foregroundStyle(.primary).lineLimit(1).truncationMode(.middle).help(name)
    }

    private func modeLabel(_ d: Drive) -> some View {
        let color = d.mode == .readWrite ? ferryTint : Color.primary
        return HStack(spacing: 6) {
            if d.mode == .readWrite {
                Circle().fill(ferryTint).frame(width: 7, height: 7)
            } else {
                Image(systemName: d.unconfirmed ? "questionmark.circle" : d.mode.symbol).font(.callout)
            }
            Text(d.accessTitle).font(.system(size: 13, weight: .semibold))
            if d.editable { Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold)) }
        }
        .foregroundStyle(color)
        .padding(.horizontal, 12).frame(height: 30)
        .background(color.opacity(d.mode == .readWrite ? 0.105 : 0.065), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(String(localized: "访问方式，\(d.accessTitle)"))
    }

    @ViewBuilder private func capacity(_ d: Drive) -> some View {
        if d.total > 0 {
            let available = min(d.total, max(0, d.free))
            let ratio = 1 - Double(available) / Double(d.total)
            VStack(spacing: 9) {
                GeometryReader { geo in
                    Capsule().fill(.primary.opacity(0.10))
                        .overlay(alignment: .leading) {
                            Capsule().fill(LinearGradient(
                                colors: [ferryTint, Color(red: 0.07, green: 0.72, blue: 0.65)],
                                startPoint: .leading, endPoint: .trailing))
                                .frame(width: geo.size.width * ratio)
                        }
                }.frame(height: 7).accessibilityHidden(true)
                HStack {
                    Text(String(localized: "已用 \(bytes(d.total - available))")).fontWeight(.medium)
                    Spacer()
                    Text(String(localized: "可用 \(bytes(available)) / \(bytes(d.total))")).foregroundStyle(.primary.opacity(0.72))
                }.font(.callout).monospacedDigit()
            }
            .accessibilityElement(children: .combine)
            .help(String(localized: "已用 \(bytes(d.total - available))（\(Int((ratio * 100).rounded()))%）"))
        }
    }

    private func actions(_ d: Drive) -> some View {
        HStack(spacing: 12) {
            Button { hub.openDrive(d) } label: {
                Label(hub.opening ? String(localized: "打开中…") : String(localized: "在访达中打开"), systemImage: "folder")
                    .frame(maxWidth: .infinity, minHeight: 23)
            }
            .buttonStyle(.glassProminent).tint(actionTint)
            .disabled(hub.opening || hub.changingDrive != nil || hub.activity == .repairing)
            Button { hub.change(d, eject: true) } label: {
                Label("安全弹出", systemImage: "eject.fill")
                    .frame(minWidth: 95, minHeight: 23)
            }
            .buttonStyle(.glass).disabled(hub.busy || hub.opening)
        }.controlSize(.large).fontWeight(.medium)
    }

    @ViewBuilder private func access(_ d: Drive) -> some View {
        if let changing = hub.changingDrive {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                if let mode = hub.requestedMode {
                    Text(String(localized: "正在将「\(changing.label)」切换为\(mode.title)…"))
                } else {
                    Text(hub.activity == .ejecting ? String(localized: "正在弹出「\(changing.label)」…") : String(localized: "正在挂载「\(changing.label)」…"))
                }
            }.font(.callout).lineLimit(1).truncationMode(.middle)
        } else if let failure = hub.connectionErrors[d.id] {
            status(failure) {
                Button("重试") {
                    if d.handled { hub.change(d, to: .readWrite) } else { hub.change(d) }
                }.disabled(hub.busy || hub.opening)
            }
        } else if let warning = d.receipt?.warning {
            status(warning) {
                if d.receipt?.canInspectCopy == true {
                    Button("检查副本…") { hub.chooseRepair(d) }.disabled(hub.busy || hub.opening)
                }
            }
        } else if d.hardwareReadOnly {
            status(String(localized: "介质受写保护，当前只能读取。")) { EmptyView() }
        } else if d.handled && !d.editable {
            status(String(localized: "暂时无法确认磁盘身份，轻渡已暂停传输。")) { Button("刷新") { hub.refresh(settle: true) } }
        } else if d.native && d.mode == .readOnly {
            switch hub.driver {
            case .enabled:
                status(String(localized: "系统已只读挂载此盘。请先关闭正在使用的文件。")) {
                    Button("重新挂载") { hub.change(d) }.disabled(hub.busy || hub.opening)
                }
            case .checking:
                status(String(localized: "正在检查文件系统扩展…")) { ProgressView().controlSize(.small) }
            case .disabled, .unknown:
                status(String(localized: "在文件系统扩展中打开「轻渡 NTFS」以启用读写。")) {
                    Button("打开设置", action: hub.settings)
                }
            }
        } else if !d.handled && !d.native {
            status(d.omi ? String(localized: "此盘由 Omi NTFS 管理。") : String(localized: "此盘由其他 NTFS 驱动管理。")) { EmptyView() }
        } else if d.mode == .addOnly {
            status(String(localized: "保留已有文件，新文件写完关闭后锁定。")) { EmptyView() }
        } else if d.receipt?.systemReadOnly == true {
            status(String(localized: "系统要求只读挂载，请检查设备或重新接入。")) { EmptyView() }
        }
    }

    private func status<Control: View>(_ text: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
            Text(text).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            control()
        }.font(.callout)
    }

    @ViewBuilder private var transfer: some View {
        if let active = hub.active {
            VStack(spacing: 10) {
                ProgressView(value: hub.progress?.fraction ?? 0).tint(ferryTint)
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        if let p = hub.progress {
                            Text("\(phase(p))  ·  \(Int(p.fraction * 100))%").font(.headline).monospacedDigit()
                            Text(p.file.isEmpty ? active.target.url.lastPathComponent : p.file)
                                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            if p.elapsed > 0.4 {
                                Text(String(localized: "\(bytes(Int64(Double(p.bytes + p.verified) / p.elapsed)))/秒 · 已校验 \(p.checkedFiles)/\(p.files)"))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } else { Text("正在核对文件…") }
                    }
                    Spacer()
                    Button("添加") { hub.choose() }.disabled(!hub.canAddFiles)
                    Button("暂停", action: hub.pause)
                }
            }
        } else if hub.activity == .scanning || hub.activity == .checkingNames {
            HStack {
                ProgressView().controlSize(.small)
                Text(hub.activity == .checkingNames ? String(localized: "正在检查 Windows 文件名…") : String(localized: "正在检查名称和空间…"))
                Spacer()
                Button("取消", action: hub.pause)
            }
        } else if let target = hub.transferTo {
            HStack(spacing: 8) {
                Button { hub.choose() } label: {
                    Label(targeted ? String(localized: "松开以复制并校验") : String(localized: "拖入文件，或点此复制并校验"), systemImage: "square.and.arrow.down")
                        .lineLimit(1)
                }.buttonStyle(.plain).layoutPriority(1).help("选择文件或文件夹")
                Spacer(minLength: 0)
                Menu {
                    Button("选择目标文件夹…", action: hub.chooseDestination)
                    if hub.destination != nil { Button("回到磁盘根目录") { hub.destination = nil } }
                    if hub.destination == nil && hub.drive?.siblings == 0 {
                        Divider()
                        Toggle("校验通过后安全弹出", isOn: $hub.ejectAfter)
                    }
                } label: {
                    Label(hub.destination == nil ? String(localized: "根目录") : target.lastPathComponent,
                          systemImage: hub.ejectAfter ? "eject" : "folder")
                        .lineLimit(1).truncationMode(.middle)
                }.menuStyle(.borderlessButton).frame(maxWidth: 160, alignment: .trailing).help(target.path)
            }.font(.callout).foregroundStyle(.primary.opacity(0.74)).disabled(!hub.canAddFiles)
        }
    }

    private func phase(_ p: TransferProgress) -> String {
        switch p.phase {
        case .copy: return String(localized: "正在复制")
        case .verify: return String(localized: "回读校验")
        case .publish: return String(localized: "正在完成")
        }
    }
    private func notice(_ text: String, symbol: String, isError: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(isError ? Color.orange : ferryTint)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 0)
            Button {
                hub.error = nil
                hub.message = nil
            } label: {
                Image(systemName: "xmark").font(.caption)
            }.buttonStyle(.plain)
        }
    }
    private var aboutView: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 76, height: 76)
                .accessibilityHidden(true)
            Text("轻渡 NTFS").font(.title.bold())
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            {
                Text(String(localized: "版本 \(version)（\(build)）")).foregroundStyle(.secondary)
            }
            Text("NTFS 驱动基于 TT NTFS Native 0.5.0\n© 2026 TechTag GmbH 及其他贡献者\n按 GNU GPL v2 提供，不附带担保。")
                .multilineTextAlignment(.center).font(.callout)
            HStack {
                Button(showLicense ? String(localized: "收起许可证") : String(localized: "许可证")) { showLicense.toggle() }
                Button("完成") {
                    about = false
                    showLicense = false
                }.keyboardShortcut(.defaultAction)
            }
            if showLicense, let file = Bundle.main.url(forResource: "LICENSE", withExtension: nil),
                let license = try? String(contentsOf: file, encoding: .utf8)
            {
                ScrollView {
                    Text(license).textSelection(.enabled).font(.system(size: 11, design: .monospaced))
                }
                .frame(width: 460, height: 220)
            }
        }.padding(30)
    }
}

struct Review: View {
    let review: TransferReview
    let submit: (Bool) -> Void
    let dismiss: () -> Void
    private var plan: TransferPlan { review.plan }
    private var checking: Bool { plan.isPreview }

    private var title: String {
        if review.changes.isEmpty {
            return checking ? String(localized: "未发现常见命名问题") : String(localized: "确认复制位置")
        }
        return checking ? String(localized: "发现 \(review.changes.count) 项命名问题") : String(localized: "有 \(review.changes.count) 项需要确认")
    }

    private var action: String {
        if !review.hasRenames { return String(localized: "复制并校验") }
        return review.hasLongPaths ? String(localized: "应用建议并复制") : String(localized: "全部修复并复制")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(spacing: 12) {
                Image(systemName: review.changes.isEmpty ? "checkmark.circle" : "doc.text.magnifyingglass")
                    .font(.system(size: 26)).foregroundStyle(ferryTint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.title2.bold())
                    Text(String(localized: "\(plan.files) 个文件 · \(bytes(plan.bytes))")
                         + (plan.ignored > 0 ? String(localized: " · 忽略 \(plan.ignored) 个 .DS_Store") : ""))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if !review.changes.isEmpty {
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Text("原名称").frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "arrow.right").hidden()
                        Text(checking ? String(localized: "建议名称") : String(localized: "副本名称")).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 8).background(.primary.opacity(0.04))
                    Divider()
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(review.changes.indices, id: \.self) { i in
                                if i > 0 { Divider().padding(.horizontal, 12) }
                                changeRow(review.changes[i])
                            }
                        }
                    }.frame(height: min(228, CGFloat(review.changes.count) * 56))
                }
                .background(.background.opacity(0.4), in: .rect(cornerRadius: 10))
                .clipShape(.rect(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.10)))
            }
            VStack(alignment: .leading, spacing: 6) {
                if !checking {
                    Label(String(localized: "复制到「\(plan.outputDirectory.lastPathComponent)」"), systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle).help(plan.outputDirectory.path)
                    if plan.target.requiresContainer {
                        Text("目标磁盘需要使用独立文件夹。校验通过后会移除「传输中」标记。")
                    }
                }
                if review.hasLongPaths {
                    Text("路径过长的项目在部分 Windows 应用中可能无法打开。").foregroundStyle(.orange)
                }
                if checking {
                    Text("仅检查文件名。未复制文件，也未修改原件。")
                } else {
                    Text(review.hasRenames
                         ? String(localized: "只修改副本名称，原件和已有文件不变。复制后会逐个校验。")
                         : String(localized: "保留原件和已有文件。复制后会逐个校验。"))
                    if let skipped = review.remaining?.skippedItems, skipped > review.changes.count {
                        Text(String(localized: "跳过文件夹时也会跳过其中的内容，共 \(skipped) 项。"))
                    }
                }
            }
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                if checking {
                    Spacer()
                    Button("完成", action: dismiss).keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent).tint(ferryTint)
                } else {
                    Button("取消", action: dismiss).keyboardShortcut(.cancelAction)
                    Spacer()
                    if let rest = review.remaining {
                        Button("跳过问题项并复制其余") { submit(true) }
                            .help(String(localized: "将复制并校验 \(rest.files) 个文件，共 \(bytes(rest.bytes))"))
                    }
                    Button(action) { submit(false) }.keyboardShortcut(.defaultAction)
                        .buttonStyle(.borderedProminent).tint(ferryTint)
                }
            }
        }
        .padding(22).frame(width: 490).onExitCommand(perform: dismiss)
    }

    private func changeRow(_ item: TransferPlan.Item) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(item.sourceName).frame(maxWidth: .infinity, alignment: .leading)
                    .help(item.sourcePath)
                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                Text(item.leaf).foregroundStyle(ferryTint).frame(maxWidth: .infinity, alignment: .leading)
                    .help(item.path)
            }.lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            HStack(spacing: 6) {
                Text(reason(item))
                if item.path != plan.roots[item.root] {
                    Text("·")
                    Text((item.path as NSString).deletingLastPathComponent)
                        .lineLimit(1).truncationMode(.middle).help(item.path)
                }
            }.font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12).frame(height: 55)
    }

    private func reason(_ item: TransferPlan.Item) -> String {
        if item.longPath { return String(localized: "路径过长") }
        if Windows.isReserved(item.sourceName) { return String(localized: "Windows 保留名称") }
        if item.sourceName.hasSuffix(".") || item.sourceName.hasSuffix(" ") { return String(localized: "末尾有空格或句点") }
        if Windows.legal(item.sourceName) != item.sourceName { return String(localized: "含 Windows 不支持的字符") }
        if item.leaf.utf16.count < item.sourceName.utf16.count { return String(localized: "名称或路径过长") }
        return String(localized: "名称冲突")
    }
}

/// A small drive with the two transfer arrows from the app icon.
private struct DiskPlate: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var path = Path()
        path.move(to: CGPoint(x: 13, y: 0))
        path.addLine(to: CGPoint(x: w - 13, y: 0))
        path.addQuadCurve(to: CGPoint(x: w - 5, y: 7), control: CGPoint(x: w - 6, y: 0))
        path.addLine(to: CGPoint(x: w - 0.5, y: h - 10))
        path.addQuadCurve(to: CGPoint(x: w - 9, y: h), control: CGPoint(x: w + 1, y: h))
        path.addLine(to: CGPoint(x: 9, y: h))
        path.addQuadCurve(to: CGPoint(x: 0.5, y: h - 10), control: CGPoint(x: -1, y: h))
        path.addLine(to: CGPoint(x: 5, y: 7))
        path.addQuadCurve(to: CGPoint(x: 13, y: 0), control: CGPoint(x: 6, y: 0))
        return path
    }
}

private struct DiskMark: View {
    let connected: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 10)
                .fill(LinearGradient(colors: [Color(white: 0.40), Color(white: 0.16), Color(white: 0.18), Color(white: 0.45)],
                                     startPoint: .leading, endPoint: .trailing))
                .frame(width: 60, height: 27)
                .overlay(alignment: .bottom) {
                    HStack {
                        Capsule().fill(.black.opacity(0.54)).frame(width: 21, height: 2.5)
                        Spacer()
                        Circle().fill(connected ? Color(red: 0.28, green: 1, blue: 0.84) : Color(white: 0.55))
                            .frame(width: 4, height: 4)
                            .shadow(color: connected ? .mint : .clear, radius: 2)
                    }.padding(.horizontal, 9).padding(.bottom, 5)
                }
            DiskPlate()
                .fill(LinearGradient(colors: dark
                    ? [Color(white: 0.56), Color(white: 0.36), Color(white: 0.24)]
                    : [.white, Color(red: 0.87, green: 0.91, blue: 0.92), Color(white: 0.70)],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
                .overlay {
                    DiskPlate().stroke(.white.opacity(dark ? 0.32 : 0.85), lineWidth: 0.8)
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 21, weight: .bold, design: .rounded))
                        .foregroundStyle(connected ? ferryTint : Color.secondary)
                }
                .frame(width: 60, height: 40).padding(.bottom, 13)
        }
        .compositingGroup().shadow(color: .black.opacity(dark ? 0.35 : 0.19), radius: 4, y: 3)
        .frame(width: 64, height: 58).accessibilityHidden(true)
    }
}
