//
//  AppNextSignView.swift
//  Host-side AppNext store: SideStore certificate sync / certificate
//  import / IPA install / refresh, inside AppNext (LiveContainer side).
//  Apple ID login itself happens only in the builtin SideStore.
//
//  Layout note: this screen used to be a SwiftUI Form. Inside the
//  host settings NavigationView on iPad the Form rendered slightly
//  wider than its container, clipping the left edge of rows,
//  headers and footers. The ScrollView + card layout below must keep
//  padding INSIDE the maxWidth frame: frame(maxWidth: .infinity)
//  expands to the full ScrollView width, and padding applied after
//  it adds on top, overflowing both edges and cutting off text.
//

import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

enum AppNextStoreMode {
    case jit       // 「JIT有効化」メニュー: JITだけ
    case signing   // 「署名・インストール」メニュー: 従来の全項目
}

struct AppNextSignView: View {
    var mode: AppNextStoreMode = .signing
    @StateObject private var engine = AppNextSignEngine.shared
    @State private var showIPAImporter = false
    @State private var showCertImporter = false
    @State private var showPairingImporter = false
    @State private var shareItem: AppNextShareItem?

    var body: some View {
        withAlerts
    }

    private var scrollContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if mode == .jit {
                    // JIT有効化メニューはJITだけ。ログイン・署名・
                    // インストール等は「署名・インストール」側。
                    AppNextJITSection()
                } else {
                    progressBlock
                    sideStoreSection
                    certImportSection
                    pairingSection
                    installSection
                    refreshSection
                    notificationSection
                    logSection
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(mode == .jit
                         ? "JIT有効化"
                         : "署名・インストール")
        .tint(Color(red: 0, green: 122.0 / 255.0, blue: 1))
    }

    private var withImporters: some View {
        scrollContent
        .fileImporter(
            isPresented: $showIPAImporter,
            allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task { await engine.installIPA(at: url) }
            }
        }
        .fileImporter(
            isPresented: $showCertImporter,
            allowedContentTypes: [
                UTType(filenameExtension: "p12") ?? .data,
                UTType(filenameExtension: "pfx") ?? .data,
                UTType(filenameExtension: "mobileprovision") ?? .data,
                .zip,
            ],
            allowsMultipleSelection: true
        ) { result in
            if case .success(let urls) = result, !urls.isEmpty {
                Task { await engine.importCertificateFiles(at: urls) }
            }
        }
        .fileImporter(
            isPresented: $showPairingImporter,
            allowedContentTypes: [
                UTType(filenameExtension: "plist") ?? .data,
                UTType(filenameExtension: "mobiledevicepairing") ?? .data,
                .data,
            ],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                engine.importPairingFile(at: url)
            }
        }
    }

    private var withAlerts: some View {
        withImporters
        .sheet(item: $shareItem) { item in
            AppNextShareSheet(url: item.url)
        }
        .alert("証明書がありません", isPresented: $engine.showCertImportPrompt) {
            Button("AppNextStoreを開く") { LCUtils.openSideStore() }
            Button("証明書をインポート") { showCertImporter = true }
            Button("閉じる", role: .cancel) {}
        } message: {
            Text("AppNextStoreでApple IDにログインすると証明書が抽出され、自動で配置されます。既存の証明書（.p12）をそのままインポートしても使えます")
        }
        .alert("証明書のパスワード", isPresented: $engine.showImportPassword) {
            SecureField("パスワード", text: $engine.importPassword)
            Button("インポート") { engine.submitImportPassword() }
            Button("キャンセル", role: .cancel) { engine.cancelImportPassword() }
        } message: {
            Text("取り込む証明書（.p12）のパスワードを入力してください")
        }
        .onAppear {
            engine.refreshImportedDescription()
            engine.refreshJITLessDescription()
            engine.refreshPairingDescription()
            if engine.sourceApps.isEmpty {
                Task { await engine.loadSourceApps() }
            }
        }
    }

    @ViewBuilder
    private var progressBlock: some View {
        if engine.busy || engine.progress > 0 {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: engine.progress)
                    .progressViewStyle(.linear)
                HStack {
                    Text(engine.progressLabel.isEmpty ? engine.statusText : engine.progressLabel)
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Text("\(Int(engine.progress * 100))%")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var sideStoreSection: some View {
        section(title: "Apple IDと証明書（AppNextStore）",
                footer: "Apple IDログインはAppNextStoreで行います。ログインすると証明書が抽出され、JITレス配置と本体側の署名・リフレッシュに自動で使われます。証明書は「証明書/Exported/AppNextSigningCertificate.p12」にも書き出されます。証明書の上限で作成できない場合は、下の「証明書をインポート」から既存の証明書をそのまま取り込んでください（失効しなくて済みます）。") {
            Button {
                LCUtils.openSideStore()
            } label: {
                Text("AppNextStoreを開いてApple IDにログイン")
            }
            .disabled(engine.busy)
            Button {
                engine.syncSideStoreCertificate()
                engine.refreshJITLessDescription()
            } label: {
                Text("AppNextStoreの証明書を取り込む")
            }
            .disabled(engine.busy)
            if !engine.appleID.isEmpty {
                wrappingText("Apple ID: \(engine.appleID)")
            }
            if !engine.teamDescription.isEmpty {
                wrappingText("チーム: \(engine.teamDescription)")
            }
            if !engine.certificateDescription.isEmpty {
                wrappingText(engine.certificateDescription)
            }
        }
    }

    @ViewBuilder
    private var certImportSection: some View {
        section(title: "証明書をインポート",
                footer: "既存の証明書（.p12）をそのまま取り込んで、署名・インストール・リフレッシュに使えます。.mobileprovision や証明書パッケージ（.zip）も一緒に選べます。取り込んだ証明書は保存され、次回起動後も使えます。プロファイルが一致するアプリは元のバンドルIDのまま署名でき、一致しない場合はAppNextStoreでApple IDにログインした状態でプロファイルを取得して署名します。") {
            wrappingText(engine.importedDescription)
            Button {
                showCertImporter = true
            } label: {
                Text("証明書ファイルを選んでインポート")
            }
            .disabled(engine.busy)
            Button {
                engine.refreshImportedDescription()
            } label: {
                Text("取り込み済み証明書を再確認")
            }
            wrappingText(engine.jitlessDescription)
            Button {
                engine.placeCurrentCertificateForJITLess()
            } label: {
                Text("JITレスに1タップで配置")
            }
            .disabled(engine.busy)
        }
    }

    @ViewBuilder
    private var pairingSection: some View {
        section(title: "ペアリングファイル",
                footer: "配置したペアリングファイルは本体と内蔵ストアの両方で使われます。ファイルアプリのAppNext「ペアリングファイル」フォルダに直接入れても認識します（PCのファイル共有からも置けます）。取り出しは今使われているペアリングファイルを共有シートで書き出します。") {
            wrappingText(engine.pairingDescription)
            Button {
                showPairingImporter = true
            } label: {
                Text("ペアリングファイルを選んで配置")
            }
            .disabled(engine.busy)
            Button {
                shareItem = engine.exportPairingFile().map { AppNextShareItem(url: $0) }
            } label: {
                Text("ペアリングファイルを取り出す")
            }
            .disabled(engine.busy)
        }
    }

    @ViewBuilder
    private var installSection: some View {
        section(title: "新規インストール",
                footer: "インストールにはLocalDevVPNをオンにし、ペアリングファイルが必要です。取り込みプロファイルが一致する場合は元のバンドルIDのまま、AppNextStoreのApple ID署名（無料チーム）の場合はバンドルIDにチームIDが付きます。") {
            Button {
                showIPAImporter = true
            } label: {
                Text("IPAを選んでインストール")
            }
            .disabled(engine.busy)
            if !engine.sourceDescription.isEmpty {
                wrappingText(engine.sourceDescription)
            }
            ForEach(engine.sourceApps) { app in
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        wrappingText(app.name)
                        wrappingText("バージョン \(app.version)")
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("インストール") {
                        Task { await engine.installFromSource(app) }
                    }
                    .disabled(engine.busy)
                    .font(.footnote)
                }
            }
            Button {
                Task { await engine.loadSourceApps() }
            } label: {
                Text("ソースを再読み込み")
            }
            .font(.footnote)
        }
    }

    @ViewBuilder
    private var refreshSection: some View {
        section(title: "リフレッシュ",
                footer: "元のIPAをキャッシュしているため、再署名して入れ直します。インポートした証明書でもリフレッシュできます。AppNext本体を更新する場合は、AppNextのIPAを選んでインストールしてください。AppNextStoreの更新で「ProfileInstall」エラーが出る場合は「リフレッシュ修復」を実行してください。新しいプロファイルを取得して配置し直します（証明書は失効しません）。") {
            Button {
                Task { await engine.repairRefreshProfiles() }
            } label: {
                Text("リフレッシュ修復（ProfileInstall対策）")
            }
            .disabled(engine.busy)
            if engine.managedApps.isEmpty {
                Text("管理中のアプリはありません")
                    .foregroundColor(.secondary)
            }
            ForEach(engine.managedApps) { app in
                VStack(alignment: .leading, spacing: 4) {
                    wrappingText(app.name)
                    wrappingText(app.installedBundleID)
                        .foregroundColor(.secondary)
                    if let expiry = app.profileExpiration {
                        Text("期限: \(expiry, style: .date)")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Button("更新（リフレッシュ）") {
                            Task { await engine.refresh(app) }
                        }
                        .disabled(engine.busy)
                        Spacer()
                        Button("一覧から外す", role: .destructive) {
                            engine.removeManaged(app)
                        }
                    }
                    .font(.footnote)
                }
            }
            if !engine.managedApps.isEmpty {
                Button {
                    Task { await engine.refreshAll() }
                } label: {
                    Text("すべて更新")
                }
                .disabled(engine.busy)
            }
        }
    }

    // ゲストアプリのローカル通知をAppNextの通知として即転送する設定。
    // 既定ON。状態はアプリグループ内のファイルでゲスト側フックと共有。
    // プッシュ通知は実インストールID宛のみのためゲストには届かない。
    @State private var notificationForward = AppNextNotificationForward.isEnabled

    @ViewBuilder
    private var notificationSection: some View {
        section(title: "通知",
                footer: "ゲストアプリのローカル通知を、アプリ名・タイトル・本文を保持してAppNextの通知として即転送します。プッシュ通知は実インストールID宛のみのため、ゲストアプリには届きません。") {
            Toggle("ゲストの通知を転送", isOn: $notificationForward)
                .tint(Color(red: 0, green: 122.0 / 255.0, blue: 1))
                .onChange(of: notificationForward) { enabled in
                    AppNextNotificationForward.setEnabled(enabled)
                    if enabled {
                        UNUserNotificationCenter.current()
                            .requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in }
                    }
                }
        }
    }

    @ViewBuilder
    private var logSection: some View {
        section(title: "ログ",
                footer: "詳細ログは Documents/AppNextSign/log.txt に保存されます。") {
            if engine.busy {
                HStack {
                    ProgressView()
                    wrappingText(engine.statusText)
                }
            }
            ForEach(Array(engine.logLines.suffix(40))) { entry in
                Text(entry.text)
                    .font(.system(.footnote, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func wrappingText(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func section<Content: View>(title: String, footer: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground))
            .cornerRadius(10)
            Text(footer)
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}


struct AppNextShareItem: Identifiable {
    var url: URL
    var id: String { url.absoluteString }
}

struct AppNextShareSheet: UIViewControllerRepresentable {
    var url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// Shared with the guest-side hook in TweakLoader/Notification.m via
// a file in the app group container. Absent file = ON (default).
enum AppNextNotificationForward {
    private static var fileURL: URL? {
        LCSharedUtils.appGroupPath()?
            .appendingPathComponent("LiveContainer", isDirectory: true)
            .appendingPathComponent("AppNextNotificationForward.txt")
    }

    static var isEnabled: Bool {
        guard let url = fileURL,
              let value = try? String(contentsOf: url, encoding: .utf8)
        else { return true }
        return !value.hasPrefix("0")
    }

    static func setEnabled(_ enabled: Bool) {
        guard let url = fileURL else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try? (enabled ? "1" : "0").write(to: url, atomically: true,
                                         encoding: .utf8)
    }
}
