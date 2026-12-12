import SwiftUI

// AppNext: アップデートタブ。登録済みソース（＋AppNext既定ソース）の
// 最新版とインストール済みアプリを照合し、更新があるものだけを
// AppNextStore風UIで一覧表示する。引っ張って更新で再取得。
struct AppNextUpdatesView: View {
    @StateObject private var viewModel = AltStoreSourcesViewModel()
    @EnvironmentObject var sharedModel: SharedModel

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
    private static var hostContainerName: String {
        let bundleID = (Bundle.main.bundleIdentifier ?? "").lowercased()
        if bundleID.hasPrefix("com.kdt.appnext2")
            || bundleID.hasPrefix("com.kdt.livecontainer2") {
            return "AppNext2"
        }
        if bundleID.hasPrefix("com.kdt.appnext3")
            || bundleID.hasPrefix("com.kdt.livecontainer3") {
            return "AppNext3"
        }
        return "AppNext"
    }

    private var updates: [UpdateItem] {
        var installed = Dictionary(
            DataManager.shared.model.apps.map { ($0.bundleIdentifier, $0.version) },
            uniquingKeysWith: { first, _ in first })
        // Recognize the host family (this AppNext / AppNext2 /
        // AppNext3 container) as the installed AppNext.
        if installed["com.kdt.livecontainer"] == nil,
           let hostVersion = Bundle.main
               .infoDictionary?["CFBundleShortVersionString"] as? String {
            installed["com.kdt.livecontainer"] = hostVersion
        }
        var seen = Set<String>()
        var result: [UpdateItem] = []
        for item in viewModel.sources {
            guard let source = item.source else { continue }
            for app in source.apps {
                guard let latest = app.latestVersion,
                      let current = installed[app.bundleIdentifier],
                      !seen.contains(app.bundleIdentifier),
                      Self.isNewer(latest.version, than: current) else { continue }
                seen.insert(app.bundleIdentifier)
                result.append(UpdateItem(id: app.bundleIdentifier, app: app,
                                         sourceName: source.name,
                                         installedVersion: current))
            }
        }
        return result
    }

    private static func isNewer(_ a: String, than b: String) -> Bool {
        a.compare(b, options: .numeric) == .orderedDescending
    }

    var body: some View {
        NavigationView {
            Group {
                if updates.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "checkmark.circle")
                            .font(.system(size: 48))
                            .foregroundColor(.blue)
                        Text(viewModel.isRefreshingAll
                             ? "アップデートを確認中…"
                             : "アップデートはありません")
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(updates) { item in
                        HStack(spacing: 12) {
                            AsyncImage(url: item.app.iconURL) { image in
                                image.resizable().scaledToFit()
                            } placeholder: {
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(Color.blue.opacity(0.15))
                            }
                            .frame(width: 52, height: 52)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.app.bundleIdentifier
                                     == "com.kdt.livecontainer"
                                     ? Self.hostContainerName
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
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("アップデート")
            .refreshable { await refresh() }
            .task { await refresh() }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .tint(.blue)
    }

    @MainActor
    private func refresh() async {
        viewModel.loadSourcesIfNeeded()
        // 既定ソース2件：AppNextStore（AppNextのみ）と
        // 洋平のアプリソース（AppNext以外全部）。
        let defaultURLs = [
            URL(string: "https://raw.githubusercontent.com/d51youkun/AppNext/main/source/apps.json")!,
            URL(string: "https://appnext-mods-source.by-youhei.workers.dev/apps.json")!,
        ]
        for defaultURL in defaultURLs
        where !viewModel.sources.contains(where: { $0.url == defaultURL }) {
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
