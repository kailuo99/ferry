#if !FERRY_APP_STORE && !DEBUG
import SwiftUI

/// Only stable tags and exact arm64 assets from Ferry's own release pipeline.
struct ReleaseUpdate: Decodable {
    static let releases = URL(string: "https://github.com/kailuo99/ferry/releases")!
    private static let latest = URL(string: "https://api.github.com/repos/kailuo99/ferry/releases/latest")!

    struct Asset: Decodable {
        let name: String
        let state: String
        let size: Int
        let browserDownloadUrl: String
    }
    let tagName: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]

    enum Result: Equatable {
        case checking, current, unpublished, limited, failed
        case available(version: String, download: URL?)
    }

    private static func components(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var numbers = [Int]()
        for part in parts {
            guard let number = Int(part), number >= 0, String(number) == part else { return nil }
            numbers.append(number)
        }
        return numbers
    }

    static func evaluate(_ data: Data, status: Int, installed: String) -> Result {
        switch status {
        case 404: return .unpublished
        case 403, 429: return .limited
        case 200: break
        default: return .failed
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let release = try? decoder.decode(Self.self, from: data),
              !release.draft, !release.prerelease, release.tagName.hasPrefix("v"),
              let local = components(installed) else { return .failed }
        let version = String(release.tagName.dropFirst())
        guard let remote = components(version) else { return .failed }
        guard local.lexicographicallyPrecedes(remote) else { return .current }

        for suffix in ["dmg", "zip"] {
            let name = "Ferry-\(version)-arm64.\(suffix)"
            let url = releases.appending(path: "download/\(release.tagName)/\(name)")
            if release.assets.contains(where: {
                $0.name == name && $0.state == "uploaded" && $0.size > 0 && $0.browserDownloadUrl == url.absoluteString
            }) {
                return .available(version: version, download: url)
            }
        }
        return .available(version: version, download: nil)
    }

    static func check(installed: String) async -> Result {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: latest, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Ferry-Update-Check", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.url == latest else { return .failed }
            return evaluate(data, status: http.statusCode, installed: installed)
        } catch { return .failed }
    }
}

struct CheckForUpdatesButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("检查更新…") {
            openWindow(id: "updates")
            NSApp.activate()
        }
    }
}

struct ReleaseUpdateView: View {
    @State private var result: ReleaseUpdate.Result = .checking
    @State private var attempt = 0
    private let installed = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 4) {
                    Text("轻渡").font(.title2.bold())
                    Text("当前版本 \(installed)").foregroundStyle(.secondary)
                }
                Spacer()
                if result == .checking { ProgressView().controlSize(.small) }
            }
            Group {
                switch result {
                case .checking: Text("正在检查 GitHub 上的最新版本…")
                case .current: Text("没有可用的新版本。")
                case .unpublished: Text("GitHub 上暂时没有可用的正式版。")
                case .limited: Text("GitHub 暂时限制了更新请求，请稍后再试。")
                case .failed: Text("无法获取版本信息。请检查网络连接，或前往 GitHub 查看。")
                case let .available(version, download):
                    Text("发现新版本 \(version)").font(.headline)
                    if download != nil {
                        Text("安装前请先结束传输，安全弹出轻渡挂载的磁盘并退出轻渡。将新版拖入“应用程序”替换旧版。")
                    } else {
                        Text("暂未找到适用的安装包，请查看发布页。")
                    }
                }
            }.fixedSize(horizontal: false, vertical: true)
            HStack {
                Link("查看发布页", destination: ReleaseUpdate.releases.appending(path: "latest"))
                Spacer()
                if case let .available(_, download?) = result {
                    Link(destination: download) {
                        Text("下载更新 (\(download.pathExtension.uppercased()))")
                    }.buttonStyle(.borderedProminent)
                } else if result != .checking {
                    Button("重新检查") { attempt += 1 }
                }
            }
        }
        .padding(22).frame(width: 396)
        .task(id: attempt) {
            result = .checking
            let next = await ReleaseUpdate.check(installed: installed)
            if !Task.isCancelled { result = next }
        }
    }
}
#endif
