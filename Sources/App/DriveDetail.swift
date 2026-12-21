import AppKit
import SwiftUI

struct DriveDetail: View {
    let hub: Hub
    let disk: Drive
    @State var health: DriveHealth?
    @State var sample: SpeedTest.Sample?
    @State private var job: Task<SpeedTest.Sample, Error>?
    @State private var stopping = false
    @State private var testingWrites = false
    @State private var token: UUID?
    @State private var error: String?

    private var current: Drive? { hub.drives.first { $0.sameMount(as: disk) } }
    private var writing: Bool { disk.mode == .readWrite && (current?.free ?? 0) >= 160 << 20 }
    private var blocked: Bool {
        current == nil || health?.status == .failing || disk.unconfirmed || disk.receipt?.warning != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "externaldrive.fill").font(.system(size: 25))
                    .foregroundStyle(ferryTint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(disk.label).font(.title2.bold()).lineLimit(1).truncationMode(.middle).help(disk.label)
                    Text([disk.format, disk.bus, health?.storage.title ?? disk.model, bytes(disk.total)]
                        .filter { !$0.isEmpty }.joined(separator: "  ·  "))
                        .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("磁盘健康").font(.headline).foregroundStyle(.primary)
                    Spacer()
                    if current == nil {
                        Label("磁盘已断开。", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    } else if let health {
                        switch health.status {
                        case .verified:
                            Label("S.M.A.R.T. 已通过", systemImage: "checkmark.circle.fill").foregroundStyle(ferryTint)
                        case .failing:
                            Label("S.M.A.R.T. 异常", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        case .unsupported:
                            Text("不支持 S.M.A.R.T.").foregroundStyle(.secondary)
                        case .unknown:
                            Text("未获取到 S.M.A.R.T.").foregroundStyle(.secondary)
                        }
                    } else { ProgressView().controlSize(.small) }
                }
                if current != nil {
                    if let warning = disk.receipt?.warning {
                        Text(warning).foregroundStyle(.orange)
                    } else if disk.unconfirmed {
                        Text("暂时无法确认磁盘身份，轻渡已暂停传输。")
                    } else if health?.status == .failing {
                        Text("请优先取回重要文件，已停用测速。").foregroundStyle(.orange)
                    } else if health?.status == .unsupported || health?.status == .unknown {
                        Text("设备或转接器未提供健康数据，无法判断磁盘健康状况。")
                    } else if health?.status == .verified {
                        Text("系统未报告硬件异常。请继续保留重要文件的独立副本。")
                    } else {
                        Text("正在读取系统报告…")
                    }
                }
            }.font(.callout).frame(minHeight: 52, alignment: .top)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if !blocked || job != nil {
                    HStack(spacing: 0) {
                        if job != nil ? testingWrites : (writing || sample?.write != nil) {
                            metric("写入", rate: sample?.write, symbol: "arrow.down")
                            Divider().frame(height: 42).padding(.horizontal, 20)
                        }
                        metric("读取", rate: sample?.read, symbol: "arrow.up")
                    }.padding(16).background(ferryTint.opacity(0.07), in: .rect(cornerRadius: 14))
                }
                if job != nil {
                    ProgressView(value: sample?.fraction ?? 0).tint(ferryTint)
                }
                Group {
                    if let error {
                        Text(error).foregroundStyle(.orange).textSelection(.enabled)
                    } else if current == nil {
                        Text("请重新连接原磁盘。")
                    } else if job != nil {
                        Text(stopping ? String(localized: "正在停止测速…") :
                            sample?.read != nil || !testingWrites ? String(localized: "正在读取…") : String(localized: "正在写入…"))
                    } else if let sample {
                        Text(sample.write == nil ? String(localized: "已读取 \(bytes(Int64(sample.bytes)))，文件未改动。") :
                             String(localized: "128 MiB 回读一致，临时文件已清理。"))
                        if !sample.uncached { Text("系统未接受无缓存请求，结果可能受缓存影响。") }
                    } else if !blocked {
                        Text(writing ? String(localized: "顺序写入并回读 128 MiB 临时文件，完成后自动清理。") :
                            String(localized: "选择此盘上至少 8 MiB 的文件，仅读取前 128 MiB。"))
                    }
                }.font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                if let job {
                    Button("停止测速") {
                        stopping = true
                        job.cancel()
                    }.keyboardShortcut(.cancelAction).disabled(stopping)
                } else {
                    Button("完成") { hub.diagnostics = nil }.keyboardShortcut(.cancelAction)
                    if !blocked {
                        Button(writing ? String(localized: "开始测速") : String(localized: "选择文件测速…"), action: start)
                            .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(ferryTint)
                            .disabled(health == nil)
                    }
                }
            }.controlSize(.large)
        }
        .padding(24).frame(width: 440)
        .interactiveDismissDisabled(job != nil)
        .task {
            guard health == nil else { return }
            let result = await DriveHealth.query(disk)
            if !Task.isCancelled { health = result }
        }
        .onChange(of: current == nil) { _, lost in if lost { job?.cancel() } }
        .onDisappear { job?.cancel() }
    }

    private func metric(_ title: LocalizedStringKey, rate: Double?, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: symbol).font(.callout.weight(.medium)).foregroundStyle(ferryTint)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(rate.map { String(format: "%.1f", $0 / 1_000_000) } ?? "—")
                    .font(.system(size: 26, weight: .semibold, design: .rounded)).monospacedDigit()
                Text(verbatim: "MB/s").font(.caption).foregroundStyle(.secondary)
            }.lineLimit(1).minimumScaleFactor(0.75)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }

    private func start() {
        guard job == nil, !blocked, health != nil, hub.activity == .idle else { return }
        #if FERRY_APP_STORE
        do { try StoreAccess.directory(disk.root, writing: writing) }
        catch is CancellationError { return }
        catch { self.error = error.localizedDescription; return }
        guard current != nil else { return }
        #endif
        var file: URL?
        if !writing {
            let panel = NSOpenPanel()
            panel.directoryURL = disk.root
            panel.message = String(localized: "请选择此磁盘上至少 8 MiB 的普通文件。")
            guard panel.runModal() == .OK, let choice = panel.url, current != nil else { return }
            file = choice
        }
        let id = UUID(), disk = self.disk
        token = id
        testingWrites = file == nil
        stopping = false
        sample = nil
        error = nil
        hub.activity = .measuring
        let operation = Task.detached(priority: .userInitiated) { [file] in
            try SpeedTest.run(on: disk, reading: file) { value in
                Task { @MainActor in if token == id { sample = value } }
            }
        }
        job = operation
        Task {
            defer {
                token = nil
                job = nil
                hub.activity = .idle
                hub.refresh()
            }
            do { sample = try await operation.value }
            catch is CancellationError { sample = nil }
            catch { sample = nil; self.error = error.localizedDescription }
        }
    }
}
