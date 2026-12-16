import WidgetKit
import SwiftUI

// AppNextウィジェット（1.5.0）。表示するアプリはAppNextの設定
// 「ウィジェット」で選び、アプリグループに保存される。タップで
// 深リンク起動。ゲスト自体のウィジェットはpluginkit登録必須で
// 出せないため、AppNextのウィジェットに並べる形。
struct AppNextWidgetApp: Identifiable {
    var id: String { bundle }
    var name: String
    var bundle: String
    var icon: UIImage?
}

enum AppNextWidgetData {
    static func load() -> [AppNextWidgetApp] {
        let groups = ["group.com.SideStore.SideStore",
                      "group.com.rileytestut.AltStore"]
        for group in groups {
            guard let base = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: group)
            else { continue }
            let folder = base.appendingPathComponent("LiveContainer/AppNextWidget",
                                                     isDirectory: true)
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("apps.json")),
                  let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
            else { continue }
            return list.compactMap { item in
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
        AppNextWidgetEntry(date: Date(), apps: [])
    }
    func getSnapshot(in context: Context,
                     completion: @escaping (AppNextWidgetEntry) -> Void) {
        completion(AppNextWidgetEntry(date: Date(), apps: AppNextWidgetData.load()))
    }
    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<AppNextWidgetEntry>) -> Void) {
        let entry = AppNextWidgetEntry(date: Date(), apps: AppNextWidgetData.load())
        completion(Timeline(entries: [entry], policy: .never))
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
        Group {
            if entry.apps.isEmpty {
                VStack(spacing: 6) {
                    Text("AppNext").font(.headline)
                    Text("設定→ウィジェットでアプリを選んでください")
                        .font(.caption).foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()),
                                         count: columns), spacing: 10) {
                    ForEach(Array(entry.apps.prefix(maxCount))) { app in
                        Link(destination: URL(string:
                            "livecontainer://livecontainer-launch?bundle-name=\(app.bundle)")!) {
                            VStack(spacing: 4) {
                                if let icon = app.icon {
                                    Image(uiImage: icon).resizable()
                                        .frame(width: 44, height: 44)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                } else {
                                    RoundedRectangle(cornerRadius: 10)
                                        .fill(Color.blue.opacity(0.25))
                                        .frame(width: 44, height: 44)
                                }
                                Text(app.name).font(.caption2)
                                    .lineLimit(1).foregroundColor(.primary)
                            }
                        }
                    }
                }
            }
        }
        .containerBackground(.background, for: .widget)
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
