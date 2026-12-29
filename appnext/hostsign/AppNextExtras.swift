import SwiftUI
import UIKit
import UserNotifications
import AVFoundation
import Photos
import CoreLocation
import Contacts
import EventKit
import CoreBluetooth
import Speech
import CoreMotion
import WidgetKit
import AppTrackingTransparency

// MARK: - 通知セットアップ（1.5.0）
// 真因: 転送トグルは既定ONなのに、通知許可のリクエストはトグルを
// 操作した時だけだったため、ホストの通知許可が一度も求められず
// 転送されたローカル通知が全部捨てられていた。起動時に許可を
// 求め、前面表示とタップでゲスト起動も付ける。
final class AppNextNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = AppNextNotificationDelegate()
    private var ready = false
    private var pending: String?

    private func record(_ event: String) {
        guard let file = LCSharedUtils.appGroupPath()?
            .appendingPathComponent("LiveContainer/AppNextNotificationLog.txt") else { return }
        let bytes = Data("\(Date()) \(event)\n".utf8)
        guard let handle = try? FileHandle(forWritingTo: file) else {
            try? bytes.write(to: file, options: .withoutOverwriting)
            return
        }
        defer { try? handle.close() }
        if let end = try? handle.seekToEnd(), end > 65536 { try? handle.truncate(atOffset: 0) }
        try? handle.write(contentsOf: bytes)
    }

    func activate() {
        ready = true
        if let id = pending { route(id) }
    }

    private func route(_ id: String) {
        guard ready else { pending = id; return }
        pending = nil
        let model = DataManager.shared.model
        var link = URLComponents(string: "livecontainer://livecontainer-launch")
        guard let app = (model.apps + model.hiddenApps).first(where: {
            $0.appInfo.bundleIdentifier() == id
        }), let path = app.appInfo.relativeBundlePath else {
            record("通知タップ：対象が見つかりません")
            return
        }
        link?.queryItems = [URLQueryItem(name: "bundle-name", value: path)]
        model.selectedTab = .apps
        model.deepLink = link?.url
        record("通知タップ：起動要求")
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        DispatchQueue.main.async { self.record("本体で前面表示を要求") }
        completionHandler([.banner, .sound, .badge, .list])
    }
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              !(response.notification.request.trigger is UNPushNotificationTrigger),
              let id = info["appnextGuestBundleId"] as? String else {
            completionHandler()
            return
        }
        DispatchQueue.main.async {
            self.route(id)
            completionHandler()
        }
    }
}

enum AppNextNotificationSetup {
    static func setup() {
        let center = UNUserNotificationCenter.current()
        AppNextNotificationDelegate.shared.activate()
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in }
            }
        }
    }
}

// MARK: - 共通ヘルパー
enum AppNextIconSource {
    struct Entry: Identifiable {
        var id: String
        var name: String
        var icon: UIImage?
        var relativeBundlePath: String?
    }
    static func entries() -> [Entry] {
        var result: [Entry] = []
        // 署名して入れたアプリ（このAppNext自身）
        result.append(Entry(id: "host", name: hostName(), icon: hostIcon(),
                            relativeBundlePath: nil))
        // AppNext2/3は右下に2/3バッジ入りのアイコン。
        if let base = hostIcon() {
            result.append(Entry(id: "host2", name: "AppNext",
                                icon: badged(base, text: "2"),
                                relativeBundlePath: nil))
            result.append(Entry(id: "host3", name: "AppNext",
                                icon: badged(base, text: "3"),
                                relativeBundlePath: nil))
        }
        let model = DataManager.shared.model
        for app in model.apps + model.hiddenApps {
            let name = app.appInfo.displayName() ?? app.appInfo.relativeBundlePath ?? "アプリ"
            result.append(Entry(id: app.appInfo.relativeBundlePath ?? name,
                                name: name,
                                icon: app.appInfo.iconIsDarkIcon(false),
                                relativeBundlePath: app.appInfo.relativeBundlePath))
        }
        return result
    }
    static func hostName() -> String {
        let info = Bundle.main.infoDictionary
        return (info?["CFBundleDisplayName"] as? String)
            ?? (info?["CFBundleName"] as? String) ?? "AppNext"
    }
    static func hostIcon() -> UIImage? {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let last = files.last else { return nil }
        return UIImage(named: last)
    }
    static func badged(_ base: UIImage, text: String) -> UIImage {
        let size = CGSize(width: 1024, height: 1024)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { _ in
            base.draw(in: CGRect(origin: .zero, size: size))
            let d: CGFloat = 360
            let rect = CGRect(x: size.width - d - 40,
                              y: size.height - d - 40, width: d, height: d)
            UIColor.white.setFill()
            UIBezierPath(ovalIn: rect.insetBy(dx: -18, dy: -18)).fill()
            UIColor(red: 0, green: 122.0 / 255.0, blue: 1, alpha: 1).setFill()
            UIBezierPath(ovalIn: rect).fill()
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 240, weight: .bold),
                .foregroundColor: UIColor.white,
            ]
            let str = text as NSString
            let ts = str.size(withAttributes: attrs)
            str.draw(at: CGPoint(x: rect.midX - ts.width / 2,
                                 y: rect.midY - ts.height / 2),
                     withAttributes: attrs)
        }
    }
    static func sanitized(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = name.components(separatedBy: bad).joined(separator: "_")
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "アプリ" : cleaned
    }
}

// 無圧縮ZIP（stored）ライター。一括書き出し用。
enum AppNextZip {
    static func make(files: [(name: String, data: Data)]) -> Data {
        var out = Data()
        var central = Data()
        for file in files {
            let nameData = Data(file.name.utf8)
            let crc = crc32(file.data)
            let offset = UInt32(out.count)
            func u16(_ v: UInt16) { var x = v.littleEndian; out.append(Data(bytes: &x, count: 2)) }
            func u32(_ v: UInt32) { var x = v.littleEndian; out.append(Data(bytes: &x, count: 4)) }
            u32(0x04034b50); u16(20); u16(0x0800); u16(0); u16(0); u16(0)
            u32(crc); u32(UInt32(file.data.count)); u32(UInt32(file.data.count))
            u16(UInt16(nameData.count)); u16(0)
            out.append(nameData); out.append(file.data)
            func c16(_ v: UInt16) { var x = v.littleEndian; central.append(Data(bytes: &x, count: 2)) }
            func c32(_ v: UInt32) { var x = v.littleEndian; central.append(Data(bytes: &x, count: 4)) }
            c32(0x02014b50); c16(20); c16(20); c16(0x0800); c16(0); c16(0); c16(0)
            c32(crc); c32(UInt32(file.data.count)); c32(UInt32(file.data.count))
            c16(UInt16(nameData.count)); c16(0); c16(0); c16(0); c16(0)
            c32(0); c32(offset)
            central.append(nameData)
        }
        let centralOffset = UInt32(out.count)
        out.append(central)
        func e16(_ v: UInt16) { var x = v.littleEndian; out.append(Data(bytes: &x, count: 2)) }
        func e32(_ v: UInt32) { var x = v.littleEndian; out.append(Data(bytes: &x, count: 4)) }
        e32(0x06054b50); e16(0); e16(0)
        e16(UInt16(files.count)); e16(UInt16(files.count))
        e32(UInt32(central.count)); e32(centralOffset); e16(0)
        return out
    }
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1
            }
        }
        return crc ^ 0xFFFFFFFF
    }
}

struct AppNextShareSheetMany: UIViewControllerRepresentable {
    var urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: - アイコンの書き出し
struct AppNextIconExportView: View {
    @State private var shareURLs: [URL] = []
    @State private var showShare = false
    @State private var message = ""

    var body: some View {
        List {
            Section {
                Button("すべてのアイコンをまとめて書き出し（ZIP）") { exportAll() }
            } footer: {
                Text("書き出したPNGはファイルアプリなどに保存できます。ショートカットアプリで「AppNextのアプリを起動」等のショートカットを作り、ホーム画面に追加する時にこのアイコンを選ぶと、アプリごとのアイコンで起動できます。")
            }
            Section(header: Text("アプリを選んで書き出し")) {
                ForEach(AppNextIconSource.entries()) { entry in
                    Button {
                        export(entry)
                    } label: {
                        HStack(spacing: 12) {
                            if let icon = entry.icon {
                                Image(uiImage: icon).resizable()
                                    .frame(width: 40, height: 40)
                                    .clipShape(RoundedRectangle(cornerRadius: 9))
                            } else {
                                RoundedRectangle(cornerRadius: 9)
                                    .fill(Color.secondary.opacity(0.3))
                                    .frame(width: 40, height: 40)
                            }
                            Text(entry.name).foregroundColor(.primary)
                            Spacer()
                            Image(systemName: "square.and.arrow.up")
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
            if !message.isEmpty {
                Section { Text(message).font(.footnote).foregroundColor(.secondary) }
            }
        }
        .navigationTitle("アイコンの書き出し")
        .sheet(isPresented: $showShare) {
            AppNextShareSheetMany(urls: shareURLs)
        }
    }

    private func writePNG(_ entry: AppNextIconSource.Entry, used: inout Set<String>) -> (String, Data)? {
        guard let icon = entry.icon, let data = icon.pngData() else { return nil }
        var base = AppNextIconSource.sanitized(entry.name)
        var name = base + ".png"
        var n = 2
        while used.contains(name) { name = "\(base) \(n).png"; n += 1 }
        used.insert(name)
        return (name, data)
    }

    private func export(_ entry: AppNextIconSource.Entry) {
        var used: Set<String> = []
        guard let (name, data) = writePNG(entry, used: &used) else {
            message = "「\(entry.name)」のアイコンを取得できませんでした。"
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try data.write(to: url)
            shareURLs = [url]; showShare = true
        } catch { message = "書き出しに失敗しました：\(error.localizedDescription)" }
    }

    private func exportAll() {
        var used: Set<String> = []
        var files: [(String, Data)] = []
        for entry in AppNextIconSource.entries() {
            if let f = writePNG(entry, used: &used) { files.append(f) }
        }
        guard !files.isEmpty else { message = "書き出せるアイコンがありません。"; return }
        let zip = AppNextZip.make(files: files)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppNextアイコン.zip")
        do {
            try zip.write(to: url)
            shareURLs = [url]; showShare = true
            message = "\(files.count)個のアイコンをZIPにまとめました。"
        } catch { message = "書き出しに失敗しました：\(error.localizedDescription)" }
    }
}

// MARK: - 通知
struct AppNextNotificationView: View {
    @State private var statusText = "確認中…"
    @State private var forward = AppNextNotificationForward.isEnabled
    @State private var message = ""
    @State private var logText = ""

    var body: some View {
        List {
            Section(header: Text("通知の状態")) {
                HStack { Text("AppNextの通知許可"); Spacer(); Text(statusText).foregroundColor(.secondary) }
                Button("通知を許可する") {
                    UNUserNotificationCenter.current()
                        .requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in refresh() }
                }
                Button("テスト通知を送る（5秒後）") { testNotification() }
                if !message.isEmpty { Text(message).font(.footnote).foregroundColor(.secondary) }
            }
            Section(header: Text("転送ログ（直近）")) {
                if logText.isEmpty {
                    Text("まだ記録がありません。ゲストアプリを開いて通知が来る場面を作ると、ここに転送の記録が残ります。")
                        .font(.footnote).foregroundColor(.secondary)
                } else {
                    Text(logText).font(.caption2)
                        .foregroundColor(.secondary)
                }
                Button("ログを読み直す") { loadLog() }
            }
            Section {
                Toggle("ゲストの通知を転送", isOn: $forward)
                    .onChange(of: forward) { AppNextNotificationForward.setEnabled($0) }
            } footer: {
                Text("インストール済みアプリ全部のローカル通知を、アプリ名・タイトル・本文を保持してAppNextの通知として転送します。タップするとそのアプリを開きます。署名して入れたアプリ（AppNext全部）の通知はそのまま届きます。プッシュ通知は実インストールID宛のみのため、ゲストアプリには届きません（iOSの仕様）。")
            }
        }
        .navigationTitle("通知")
        .onAppear { refresh(); loadLog() }
    }

    private func loadLog() {
        guard let folder = LCSharedUtils.appGroupPath()?
                .appendingPathComponent("LiveContainer", isDirectory: true),
              let text = try? String(
                contentsOf: folder.appendingPathComponent(
                    "AppNextNotificationLog.txt"), encoding: .utf8)
        else { logText = ""; return }
        logText = text.split(separator: "\n").suffix(12)
            .joined(separator: "\n")
    }
    private func refresh() {
        UNUserNotificationCenter.current().getNotificationSettings { s in
            DispatchQueue.main.async {
                switch s.authorizationStatus {
                case .authorized, .provisional, .ephemeral: statusText = "許可済み"
                case .denied: statusText = "拒否（設定アプリで許可してください）"
                case .notDetermined: statusText = "未確認"
                @unknown default: statusText = "不明"
                }
            }
        }
    }
    private func testNotification() {
        let content = UNMutableNotificationContent()
        content.title = "AppNext：テスト通知"
        content.body = "通知は届いています。"
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)
        let req = UNNotificationRequest(identifier: "appnext-test-\(Date().timeIntervalSince1970)",
                                        content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(req) { error in
            DispatchQueue.main.async {
                message = error == nil ? "5秒後にテスト通知が届きます。ホーム画面に戻って待ってください。"
                    : "送信に失敗しました：\(error!.localizedDescription)"
            }
        }
    }
}

// MARK: - ウィジェット
enum AppNextWidgetStore {
    static var folder: URL? {
        LCSharedUtils.appGroupPath()?
            .appendingPathComponent("LiveContainer", isDirectory: true)
            .appendingPathComponent("AppNextWidget", isDirectory: true)
    }
    static func selectedIds() -> [String] {
        guard let folder,
              let data = try? Data(contentsOf: folder.appendingPathComponent("apps.json")),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return [] }
        return list.compactMap { $0["bundle"] as? String }
    }
    static func save(entries: [AppNextIconSource.Entry]) {
        guard let folder else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var list: [[String: Any]] = []
        for (i, entry) in entries.prefix(8).enumerated() {
            var iconName = ""
            // ウィジェットのメモリ上限対策で180pxへ縮小して保存。
            if let icon = entry.icon,
               let data = AppNextWidgetStore.resizedPNG(icon) {
                iconName = "icon\(i).png"
                try? data.write(to: folder.appendingPathComponent(iconName), options: .atomic)
            }
            list.append(["name": entry.name,
                         "bundle": entry.relativeBundlePath ?? "",
                         "icon": iconName])
        }
        if let data = try? JSONSerialization.data(withJSONObject: list) {
            try? data.write(to: folder.appendingPathComponent("apps.json"), options: .atomic)
        }
        WidgetCenter.shared.reloadAllTimelines()
    }
    static func resizedPNG(_ icon: UIImage) -> Data? {
        let side: CGFloat = 180
        let size = CGSize(width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let image = renderer.image { _ in
            icon.draw(in: CGRect(origin: .zero, size: size))
        }
        return image.pngData()
    }
}

struct AppNextWidgetSettingsView: View {
    @State private var selected: Set<String> = Set(AppNextWidgetStore.selectedIds())
    @State private var message = ""

    var body: some View {
        List {
            Section {
                ForEach(AppNextIconSource.entries().filter { $0.relativeBundlePath != nil }) { entry in
                    Toggle(isOn: binding(for: entry)) {
                        HStack(spacing: 12) {
                            if let icon = entry.icon {
                                Image(uiImage: icon).resizable()
                                    .frame(width: 36, height: 36)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            Text(entry.name)
                        }
                    }
                }
            } header: {
                Text("ウィジェットに表示するアプリ（最大8個）")
            } footer: {
                Text("ホーム画面を長押し→「＋」→AppNextでウィジェットを追加できます。タップでそのアプリを起動します。ゲストアプリ自体のウィジェットはiOSの仕様（pluginkit登録必須）で出せないため、AppNextのウィジェットに並べる形です。小・中は4個、大は8個まで。更新後に表示が変わらない場合は、ウィジェットを削除して追加し直してください。")
            }
            if !message.isEmpty {
                Section { Text(message).font(.footnote).foregroundColor(.secondary) }
            }
        }
        .navigationTitle("ウィジェット")
    }

    private func binding(for entry: AppNextIconSource.Entry) -> Binding<Bool> {
        Binding(get: { selected.contains(entry.id) },
                set: { on in
                    if on {
                        if selected.count >= 8 {
                            message = "最大8個までです。先にどれかを外してください。"
                            return
                        }
                        selected.insert(entry.id)
                    } else {
                        selected.remove(entry.id)
                    }
                    message = ""
                    let entries = AppNextIconSource.entries()
                        .filter { selected.contains($0.id) && $0.relativeBundlePath != nil }
                    AppNextWidgetStore.save(entries: entries)
                })
    }
}

// MARK: - 権限
struct AppNextPermissionsView: View {
    @State private var refreshTick = 0
    @State private var busy = false
    private let locationManager = CLLocationManager()

    struct Item: Identifiable {
        var id: String
        var name: String
        var status: () -> String
        var request: (@escaping () -> Void) -> Void
    }

    var body: some View {
        List {
            Section {
                Button(busy ? "リクエスト中…" : "権限を全部許可する") { requestAll() }
                    .disabled(busy)
            } footer: {
                Text("許可はAppNext（ホスト）に紐づき、中のゲストアプリ全部で共通です。拒否済みのものはiOSの仕様でここから再表示できないため、設定アプリ→AppNextで許可してください。マルチタスク（拡張プロセス）起動のゲストはマイク／カメラ／通話が使えません。Siriは無料証明書では付けられません。")
            }
            Section(header: Text("権限の一覧")) {
                ForEach(items) { item in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(item.name)
                            Text(item.status()).font(.footnote).foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("許可") { item.request { refreshTick += 1 } }
                    }
                }
            }
        }
        .navigationTitle("権限")
        .id(refreshTick)
    }

    private func requestAll() {
        busy = true
        let list = items
        func next(_ i: Int) {
            if i >= list.count {
                busy = false; refreshTick += 1; return
            }
            list[i].request { next(i + 1) }
        }
        next(0)
    }

    private var items: [Item] {
        [
            Item(id: "notif", name: "通知",
                 status: { "設定→通知で確認（下の「通知」画面でも可）" },
                 request: { done in
                     UNUserNotificationCenter.current()
                         .requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in
                             DispatchQueue.main.async { done() }
                         }
                 }),
            Item(id: "mic", name: "マイク",
                 status: { Self.avStatus(AVCaptureDevice.authorizationStatus(for: .audio)) },
                 request: { done in
                     AVAudioSession.sharedInstance().requestRecordPermission { _ in
                         DispatchQueue.main.async { done() }
                     }
                 }),
            Item(id: "cam", name: "カメラ",
                 status: { Self.avStatus(AVCaptureDevice.authorizationStatus(for: .video)) },
                 request: { done in
                     AVCaptureDevice.requestAccess(for: .video) { _ in
                         DispatchQueue.main.async { done() }
                     }
                 }),
            Item(id: "photo", name: "写真",
                 status: { Self.photoStatus(PHPhotoLibrary.authorizationStatus(for: .readWrite)) },
                 request: { done in
                     PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
                         DispatchQueue.main.async { done() }
                     }
                 }),
            Item(id: "loc", name: "位置情報",
                 status: { Self.locStatus(locationManager.authorizationStatus) },
                 request: { [locationManager] done in
                     locationManager.requestWhenInUseAuthorization()
                     DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { done() }
                 }),
            Item(id: "contact", name: "連絡先",
                 status: { Self.contactStatus(CNContactStore.authorizationStatus(for: .contacts)) },
                 request: { done in
                     CNContactStore().requestAccess(for: .contacts) { _, _ in
                         DispatchQueue.main.async { done() }
                     }
                 }),
            Item(id: "cal", name: "カレンダー",
                 status: { Self.eventStatus(EKEventStore.authorizationStatus(for: .event)) },
                 request: { done in
                     if #available(iOS 17.0, *) {
                         EKEventStore().requestFullAccessToEvents { _, _ in
                             DispatchQueue.main.async { done() }
                         }
                     } else {
                         EKEventStore().requestAccess(to: .event) { _, _ in
                             DispatchQueue.main.async { done() }
                         }
                     }
                 }),
            Item(id: "rem", name: "リマインダー",
                 status: { Self.eventStatus(EKEventStore.authorizationStatus(for: .reminder)) },
                 request: { done in
                     if #available(iOS 17.0, *) {
                         EKEventStore().requestFullAccessToReminders { _, _ in
                             DispatchQueue.main.async { done() }
                         }
                     } else {
                         EKEventStore().requestAccess(to: .reminder) { _, _ in
                             DispatchQueue.main.async { done() }
                         }
                     }
                 }),
            Item(id: "speech", name: "音声認識",
                 status: { Self.speechStatus(SFSpeechRecognizer.authorizationStatus()) },
                 request: { done in
                     SFSpeechRecognizer.requestAuthorization { _ in
                         DispatchQueue.main.async { done() }
                     }
                 }),
            Item(id: "motion", name: "モーションとフィットネス",
                 status: { Self.motionStatus(CMMotionActivityManager.authorizationStatus()) },
                 request: { done in
                     let manager = CMMotionActivityManager()
                     manager.queryActivityStarting(from: Date(), to: Date(), to: .main) { _, _ in
                         done()
                     }
                 }),
            Item(id: "tracking", name: "トラッキング",
                 status: { Self.trackingStatus(ATTrackingManager.trackingAuthorizationStatus) },
                 request: { done in
                     ATTrackingManager.requestTrackingAuthorization { _ in
                         DispatchQueue.main.async { done() }
                     }
                 }),
            Item(id: "bluetooth", name: "Bluetooth",
                 status: { Self.bluetoothStatus(CBManager.authorization) },
                 request: { done in
                     _ = CBCentralManager(delegate: nil, queue: nil)
                     DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { done() }
                 }),
            Item(id: "localnet", name: "ローカルネットワーク",
                 status: { "接続時にiOSが確認します" },
                 request: { done in
                     // ローカルネットワーク許可は接続試行で出る。
                     let task = URLSession.shared.dataTask(
                         with: URL(string: "http://127.0.0.1:9/")!) { _, _, _ in
                         DispatchQueue.main.async { done() }
                     }
                     task.resume()
                     DispatchQueue.main.asyncAfter(deadline: .now() + 2) { task.cancel() }
                 }),
            Item(id: "faceid", name: "Face ID",
                 status: { "使う時にiOSが確認します" },
                 request: { done in done() }),
        ]
    }

    static func avStatus(_ s: AVAuthorizationStatus) -> String {
        switch s {
        case .authorized: return "許可済み"
        case .denied, .restricted: return "拒否（設定アプリで許可）"
        case .notDetermined: return "未確認"
        @unknown default: return "不明"
        }
    }
    static func photoStatus(_ s: PHAuthorizationStatus) -> String {
        switch s {
        case .authorized, .limited: return "許可済み"
        case .denied, .restricted: return "拒否（設定アプリで許可）"
        case .notDetermined: return "未確認"
        @unknown default: return "不明"
        }
    }
    static func locStatus(_ s: CLAuthorizationStatus) -> String {
        switch s {
        case .authorizedAlways, .authorizedWhenInUse: return "許可済み"
        case .denied, .restricted: return "拒否（設定アプリで許可）"
        case .notDetermined: return "未確認"
        @unknown default: return "不明"
        }
    }
    static func contactStatus(_ s: CNAuthorizationStatus) -> String {
        switch s {
        case .authorized, .limited: return "許可済み"
        case .denied, .restricted: return "拒否（設定アプリで許可）"
        case .notDetermined: return "未確認"
        @unknown default: return "不明"
        }
    }
    static func eventStatus(_ s: EKAuthorizationStatus) -> String {
        switch s {
        case .fullAccess, .writeOnly: return "許可済み"
        case .denied, .restricted: return "拒否（設定アプリで許可）"
        case .notDetermined: return "未確認"
        @unknown default: return "不明"
        }
    }
    static func speechStatus(_ s: SFSpeechRecognizerAuthorizationStatus) -> String {
        switch s {
        case .authorized: return "許可済み"
        case .denied, .restricted: return "拒否（設定アプリで許可）"
        case .notDetermined: return "未確認"
        @unknown default: return "不明"
        }
    }
    static func motionStatus(_ s: CMAuthorizationStatus) -> String {
        switch s {
        case .authorized: return "許可済み"
        case .denied, .restricted: return "拒否（設定アプリで許可）"
        case .notDetermined: return "未確認"
        @unknown default: return "不明"
        }
    }
    static func trackingStatus(_ s: ATTrackingManager.AuthorizationStatus) -> String {
        switch s {
        case .authorized: return "許可済み"
        case .denied, .restricted: return "拒否（設定アプリで許可）"
        case .notDetermined: return "未確認"
        @unknown default: return "不明"
        }
    }
    static func bluetoothStatus(_ s: CBManagerAuthorization) -> String {
        switch s {
        case .allowedAlways: return "許可済み"
        case .denied, .restricted: return "拒否（設定アプリで許可）"
        case .notDetermined: return "未確認"
        @unknown default: return "不明"
        }
    }
}
