import WidgetKit
import SwiftUI
import Foundation

// AppNextウィジェット。表示するアプリはAppNextの設定
// 「ウィジェット」で選び、アプリグループに保存される。タップで
// 深リンク起動。ゲスト自体のウィジェットはpluginkit登録必須で
// 出せないため、AppNextのウィジェットに並べる形。
//
// 1.5.1修正:
// - containerBackground API採用（iOS 17+）。未採用だと
//   「Please adopt containerBackground API」と表示され、
//   背景も付かない。
// - アプリグループ名の真因修正: 実際のグループは
//   group.com.SideStore.SideStore.<チームID> のように
//   チームIDサフィックス付きで、本体はそちらへ書くのに
//   ウィジェットはサフィックスなし名だけを探していたため
//   選んだアプリが一切読めていなかった。自分のentitlement
//   からグループ一覧を取得して全部探す。
struct AppNextWidgetApp: Identifiable {
    var id: String { bundle }
    var name: String
    var bundle: String
    var icon: UIImage?
}

enum AppNextWidgetData {
    static func appGroups() -> [String] {
        var groups: [String] = []
        // 自分のentitlementに書かれた実グループ（サフィックス付き）。
        // SecTask系はiOSのSwift SDKに無いため動的解決する。
        typealias CreateFn = @convention(c) (UnsafeRawPointer?)
            -> UnsafeMutableRawPointer?
        typealias CopyFn = @convention(c) (UnsafeMutableRawPointer, CFString,
            UnsafeMutablePointer<UnsafeMutableRawPointer?>?)
            -> UnsafeMutableRawPointer?
        if let handle = dlopen(nil, RTLD_NOW),
           let createSym = dlsym(handle, "SecTaskCreateFromSelf"),
           let copySym = dlsym(handle, "SecTaskCopyValueForEntitlement") {
            let create = unsafeBitCast(createSym, to: CreateFn.self)
            let copy = unsafeBitCast(copySym, to: CopyFn.self)
            if let task = create(nil),
               let raw = copy(task,
                   "com.apple.security.application-groups" as CFString, nil) {
                let value = Unmanaged<CFTypeRef>.fromOpaque(raw)
                    .takeRetainedValue()
                if let list = value as? [String] {
                    groups.append(contentsOf: list)
                }
            }
        }
        // フォールバック（旧形式・念のため）。
        for group in ["group.com.SideStore.SideStore",
                      "group.com.rileytestut.AltStore"]
        where !groups.contains(group) {
            groups.append(group)
        }
        return groups
    }

    static func load() -> [AppNextWidgetApp] {
        for group in appGroups() {
            guard let base = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: group)
            else { continue }
            let folder = base.appendingPathComponent("LiveContainer/AppNextWidget",
                                                     isDirectory: true)
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("apps.json")),
                  let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else { continue }
            let apps = list.compactMap { item -> AppNextWidgetApp? in
                guard let name = item["name"] as? String,
                      let bundle = item["bundle"] as? String, !bundle.isEmpty
                else { return nil }
                var icon: UIImage? = nil
                if let iconName = item["icon"] as? String, !iconName.isEmpty {
                    icon = UIImage(contentsOfFile:
                        folder.appendingPathComponent(iconName).path)
                }
                return AppNextWidgetApp(name: name, bundle: bundle, icon: icon)
            }
            if !apps.isEmpty { return apps }
        }
        return []
    }
}

struct AppNextWidgetEntry: TimelineEntry {
    var date: Date
    var apps: [AppNextWidgetApp]
}

struct AppNextWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> AppNextWidgetEntry {
        AppNextWidgetEntry(date: Date(), apps: AppNextWidgetData.load())
    }
    func getSnapshot(in context: Context,
                     completion: @escaping (AppNextWidgetEntry) -> Void) {
        completion(AppNextWidgetEntry(date: Date(), apps: AppNextWidgetData.load()))
    }
    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<AppNextWidgetEntry>) -> Void) {
        let entry = AppNextWidgetEntry(date: Date(), apps: AppNextWidgetData.load())
        // 設定変更を取りこぼさないよう定期的に読み直す。
        let next = Calendar.current.date(byAdding: .minute, value: 15, to: Date())
            ?? Date().addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

struct AppNextWidgetView: View {
    var entry: AppNextWidgetEntry
    @Environment(\.widgetFamily) var family

    var columns: Int {
        switch family {
        case .systemSmall: return 2
        case .systemMedium: return 4
        default: return 4
        }
    }
    var maxCount: Int {
        switch family {
        case .systemSmall: return 4
        case .systemMedium: return 4
        default: return 8
        }
    }

    var body: some View {
        if #available(iOS 17.0, *) {
            content.containerBackground(for: .widget) {
                Color(.systemBackground)
            }
        } else {
            content
        }
    }

    private var content: some View {
        Group {
            if entry.apps.isEmpty {
                VStack(spacing: 6) {
                    Text("AppNext").font(.headline)
                    Text("設定→ウィジェットでアプリを選んでください")
                        .font(.caption).foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()),
                                         count: columns), spacing: 10) {
                    ForEach(Array(entry.apps.prefix(maxCount))) { app in
                        Link(destination: launchURL(app)) {
                            VStack(spacing: 4) {
                                if let icon = app.icon {
                                    Image(uiImage: icon).resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 44, height: 44)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                } else {
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(Color.blue.opacity(0.25))
                                        .frame(width: 44, height: 44)
                                        .overlay(
                                            Text(String(app.name.prefix(1)))
                                                .font(.headline)
                                                .foregroundColor(.blue))
                                }
                                Text(app.name).font(.caption2)
                                    .lineLimit(1).foregroundColor(.primary)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(8)
    }

    private func launchURL(_ app: AppNextWidgetApp) -> URL {
        let encoded = app.bundle.addingPercentEncoding(
            withAllowedCharacters: .urlQueryAllowed) ?? app.bundle
        return URL(string:
            "livecontainer://livecontainer-launch?bundle-name=\(encoded)")
            ?? URL(string: "livecontainer://")!
    }
}

struct AppNextWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "AppNextWidget",
                            provider: AppNextWidgetProvider()) { entry in
            AppNextWidgetView(entry: entry)
        }
        .configurationDisplayName("AppNext")
        .description("選んだアプリをタップで起動します。表示するアプリはAppNextの設定→ウィジェットで選べます。")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

@main
struct AppNextWidgetBundle: WidgetBundle {
    var body: some Widget { AppNextWidget() }
}
