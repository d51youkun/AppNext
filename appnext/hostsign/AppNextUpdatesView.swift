import SwiftUI

// AppNext: アップデートタブ。登録済みソース（＋AppNext既定ソース）の
// 最新版とインストール済みアプリを照合し、更新があるものだけを
// AppNextStore風UIで一覧表示する。引っ張って更新で再取得。
// 1.5.2: ソース取得失敗が「アップデートはありません」に化けて
// 見えなかった問題への対策として、ソースごとの取得状態
// （認識済み件数／エラー）を常時表示し、再読み込みボタンを付けた。
// 照合も強化：Bundle IDの大文字小文字、末尾「2」付きで入れた
// ゲスト（複数インストール用）とソース側IDの対応、ホスト本体の
// チームIDサフィックス付きIDを吸収する。
struct AppNextUpdatesView: View {
    @StateObject private var viewModel = AltStoreSourcesViewModel()
    @EnvironmentObject var sharedModel: SharedModel
    @State private var isRefreshing = false

    private struct UpdateItem: Identifiable {
        let id: String
        let app: AltStoreSourceApp
        let sourceName: String
        let installedVersion: String
    }

    /// This container's display name. AppNext2/3 are separate
    /// installs of the same host; archiveIPAWithBundleName:
    /// derives their bundle IDs from the name
    /// (com.kdt.AppNext2 / com.kdt.AppNext3, possibly with a team
    /// suffix), while legacy LiveContainer2/3 installs use
    /// com.kdt.livecontainer2 / 3. The source's AppNext entry
    /// (com.kdt.livecontainer) must match them too; matching
    /// only guest apps left AppNext2 unrecognized for updates.
    private static var hostSlot: String? {
        let bundleID = (Bundle.main.bundleIdentifier ?? "").lowercased()
        if bundleID.hasPrefix("com.kdt.appnext2")
            || bundleID.hasPrefix("com.kdt.livecontainer2") {
            return "2"
        }
        if bundleID.hasPrefix("com.kdt.appnext3")
            || bundleID.hasPrefix("com.kdt.livecontainer3") {
            return "3"
        }
        return nil
    }

    /// インストール済みアプリ（ゲスト＋本体）を小文字Bundle IDで引ける形に。
    private var installedVersions: [String: String] {
        var installed: [String: String] = [:]
        for app in sharedModel.apps + sharedModel.hiddenApps {
            let key = app.bundleIdentifier.lowercased()
            if installed[key] == nil {
                installed[key] = app.version
            }
        }
        // Recognize the host family (this AppNext / AppNext2 /
        // AppNext3 container) as the installed AppNext. The real
        // install ID may carry a team suffix
        // (com.kdt.livecontainer.<team>), so register the plain
        // source ID explicitly.
        if let hostVersion = Bundle.main
            .infoDictionary?["CFBundleShortVersionString"] as? String {
            if installed["com.kdt.livecontainer"] == nil {
                installed["com.kdt.livecontainer"] = hostVersion
            }
            if let hostID = Bundle.main.bundleIdentifier?.lowercased(),
               installed[hostID] == nil {
                installed[hostID] = hostVersion
            }
        }
        return installed
    }

    /// ソース側Bundle IDに対応するインストール済み版を探す。
    /// 複数インストール用に末尾「2」を付けて入れたゲスト
    /// （例: jp.co.ponos.battlecats2）と、ソース側の素のID
    /// （jp.co.ponos.battlecats）の両方向を吸収する。
    private func installedVersion(for bundleIdentifier: String,
                                  in installed: [String: String]) -> String? {
        let id = bundleIdentifier.lowercased()
        if let version = installed[id] {
            return version
        }
        if let version = installed[id + "2"] {
            return version
        }
        if id.hasSuffix("2"),
           let version = installed[String(id.dropLast())] {
            return version
        }
        return nil
    }

    private var updates: [UpdateItem] {
        let installed = installedVersions
        var seen = Set<String>()
        var result: [UpdateItem] = []
        for item in viewModel.sources {
            guard let source = item.source else { continue }
            for app in source.apps {
                let key = app.bundleIdentifier.lowercased()
                guard let latest = app.latestVersion,
                      let current = installedVersion(
                        for: app.bundleIdentifier, in: installed),
                      !seen.contains(key),
                      Self.isNewer(latest.version, than: current) else { continue }
                seen.insert(key)
                result.append(UpdateItem(id: app.bundleIdentifier, app: app,
                                         sourceName: source.name,
                                         installedVersion: current))
            }
        }
        return result
    }

    private static func isNewer(_ a: String, than b: String) -> Bool {
        func components(_ value: String) -> [Int] {
            var text = value.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("v") || text.hasPrefix("V") {
                text = String(text.dropFirst())
            }
            // Drop build/pre-release suffixes ("1.5.1+3", "1.5.1-beta").
            if let cut = text.firstIndex(where: { $0 == "+" || $0 == "-" }) {
                text = String(text[..<cut])
            }
            return text.split(separator: ".").map { part in
                Int(part.prefix(while: { $0.isNumber })) ?? 0
            }
        }
        let lhs = components(a)
        let rhs = components(b)
        if lhs.isEmpty || rhs.isEmpty {
            return a.compare(b, options: .numeric) == .orderedDescending
        }
        for index in 0..<max(lhs.count, rhs.count) {
            let l = index < lhs.count ? lhs[index] : 0
            let r = index < rhs.count ? rhs[index] : 0
            if l != r {
                return l > r
            }
        }
        return false
    }

    private var hasSourceError: Bool {
        viewModel.sources.contains { $0.error != nil && $0.source == nil }
    }

    private var isLoadingSources: Bool {
        isRefreshing || viewModel.isRefreshingAll
            || viewModel.sources.contains { $0.isLoading }
    }

    var body: some View {
        NavigationView {
            List {
                if updates.isEmpty {
                    Section {
                        VStack(spacing: 12) {
                            Image(systemName: hasSourceError
                                  ? "exclamationmark.triangle"
                                  : "checkmark.circle")
                                .font(.system(size: 48))
                                .foregroundColor(hasSourceError ? .orange : .blue)
                            Text(isLoadingSources
                                 ? "アップデートを確認中…"
                                 : hasSourceError
                                   ? "ソースを取得できませんでした"
                                   : "アップデートはありません")
                                .foregroundStyle(.secondary)
                            if hasSourceError && !isLoadingSources {
                                Button("再読み込み") {
                                    Task { await refresh() }
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(.blue)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                } else {
                    Section("アップデート") {
                        ForEach(updates) { item in
                            HStack(spacing: 12) {
                                AsyncImage(url: item.app.iconURL) { image in
                                    image.resizable().scaledToFit()
                                } placeholder: {
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(Color.blue.opacity(0.15))
                                }
                                .frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay(alignment: .bottomTrailing) {
                                    if item.app.bundleIdentifier == "com.kdt.livecontainer",
                                       let slot = Self.hostSlot {
                                        Text(slot).font(.caption.bold()).foregroundColor(.white)
                                            .frame(width: 19, height: 19).background(Color.blue, in: Circle())
                                    }
                                }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.app.bundleIdentifier
                                         == "com.kdt.livecontainer"
                                         ? "AppNext"
                                         : item.app.name).font(.headline)
                                    Text("\(item.installedVersion) → \(item.app.latestVersion?.version ?? "")")
                                        .font(.subheadline).foregroundStyle(.secondary)
                                    Text(item.sourceName)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(item.app.bundleIdentifier
                                       == "com.kdt.livecontainer"
                                       ? "AppNextStoreで更新" : "更新") {
                                    install(item.app)
                                }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.blue)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
                // ソースの取得状態を常時表示する。取得できていれば
                // 「名前（n件）」、失敗していれば理由と再読み込み。
                Section("ソース") {
                    if viewModel.sources.isEmpty {
                        Text(isLoadingSources
                             ? "ソースを確認中…"
                             : "ソースが登録されていません")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(viewModel.sources) { item in
                        HStack(spacing: 10) {
                            if item.isLoading {
                                ProgressView()
                            } else if item.source != nil {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.blue)
                            } else {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.orange)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.source?.name ?? item.displayName)
                                if let source = item.source {
                                    Text("\(source.apps.count)件のアプリを認識")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else if let error = item.error {
                                    Text(error)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else {
                                    Text(item.url.absoluteString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                            if item.source == nil && !item.isLoading {
                                Button("再読み込み") {
                                    Task { await refresh() }
                                }
                                .font(.caption)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("アップデート")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if isLoadingSources {
                        ProgressView()
                    } else {
                        Button("再読み込み", systemImage: "arrow.clockwise") {
                            Task { await refresh() }
                        }
                    }
                }
            }
            .refreshable { await refresh() }
            .onAppear {
                Task { await refresh() }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .tint(.blue)
    }

    @MainActor
    private func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        viewModel.loadSourcesIfNeeded()
        // 既定ソース2件：AppNextStore（AppNextのみ）と
        // 洋平のアプリソース（AppNext以外全部）。
        let defaultURLs = [
            URL(string: "https://raw.githubusercontent.com/d51youkun/AppNext/main/source/apps.json")!,
            URL(string: "https://appnext-mods-source.by-youhei.workers.dev/apps.json")!,
        ]
        func normalized(_ url: URL) -> String {
            var text = url.absoluteString.lowercased()
            while text.hasSuffix("/") {
                text = String(text.dropLast())
            }
            return text
        }
        for defaultURL in defaultURLs
        where !viewModel.sources.contains(where: {
            normalized($0.url) == normalized(defaultURL)
        }) {
            _ = await viewModel.addSource(from: defaultURL.absoluteString)
        }
        await viewModel.refreshAllSources()
    }

    @MainActor
    private func install(_ app: AltStoreSourceApp) {
        // The host itself (AppNext / AppNext2 / AppNext3) is
        // updated by refreshing in the builtin AppNextStore, not
        // by installing the IPA as a guest app.
        if app.bundleIdentifier == "com.kdt.livecontainer" {
            LCUtils.openSideStore()
            return
        }
        guard let downloadURL = app.latestVersion?.downloadURL else { return }
        withAnimation { sharedModel.selectedTab = .apps }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NotificationCenter.default.post(
                name: NSNotification.InstallAppNotification,
                object: ["url": downloadURL])
        }
    }
}
