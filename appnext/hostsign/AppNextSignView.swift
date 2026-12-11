//
//  AppNextSignView.swift
//  Host-side Apple ID login / certificate extraction / certificate
//  import / IPA install / refresh, inside AppNext (LiveContainer side).
//
//  Layout note: this screen used to be a SwiftUI Form. Inside the
//  host settings NavigationView on iPad the Form rendered slightly
//  wider than its container (long unbreakable rows such as
//  certificate serials and monospaced log lines stretch the list),
//  clipping the left edge of rows, headers and footers. Padding did
//  not fix it. A ScrollView + VStack of cards is constrained to the
//  container width and every text wraps, so nothing can overflow.
//

import SwiftUI
import UniformTypeIdentifiers

struct AppNextSignView: View {
    @StateObject private var engine = AppNextSignEngine.shared
    @State private var password = ""
    @State private var revokeOldest = false
    @State private var showIPAImporter = false
    @State private var showCertImporter = false
    @State private var showPairingImporter = false
    @State private var shareItem: AppNextShareItem?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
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
                section(title: "Apple IDと証明書",
                        footer: "取り出した証明書は「証明書/Exported/AppNextSigningCertificate.p12」に書き出されます。パスワードは保存しません。証明書の上限で作成できない場合は、下の「証明書をインポート」から既存の証明書をそのまま取り込んでください（失効しなくて済みます）。") {
                    TextField("Apple ID（メールアドレス）", text: $engine.appleID)
                        .textContentType(.username)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                    SecureField("パスワード", text: $password)
                        .textContentType(.password)
                    Toggle("証明書の上限時は最も古い証明書を失効する", isOn: $revokeOldest)
                    Button {
                        Task {
                            await engine.loginAndExtractCertificate(
                                password: password,
                                revokeOldestIfNeeded: revokeOldest
                            )
                        }
                    } label: {
                        Text("Apple IDでログインして証明書を取り出す")
                    }
                    .disabled(engine.busy)
                    if !engine.teamDescription.isEmpty {
                        wrappingText("チーム: \(engine.teamDescription)")
                    }
                    if !engine.certificateDescription.isEmpty {
                        wrappingText(engine.certificateDescription)
                    }
                }

                section(title: "証明書をインポート",
                        footer: "既存の証明書（.p12）をそのまま取り込んで、署名・インストール・リフレッシュに使えます。.mobileprovision や証明書パッケージ（.zip）も一緒に選べます。取り込んだ証明書は保存され、次回起動後も使えます。プロファイルが一致するアプリは元のバンドルIDのまま署名でき、一致しない場合はApple IDでログインした状態でプロファイルを取得して署名します。") {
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

                section(title: "新規インストール",
                        footer: "インストールにはLocalDevVPNをオンにし、ペアリングファイルが必要です。取り込みプロファイルが一致する場合は元のバンドルIDのまま、Apple ID署名（無料チーム）の場合はバンドルIDにチームIDが付きます。") {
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

                section(title: "リフレッシュ",
                        footer: "元のIPAをキャッシュしているため、再署名して入れ直します。インポートした証明書でもリフレッシュできます。AppNext本体を更新する場合は、AppNextのIPAを選んでインストールしてください。") {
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .navigationTitle("AppNextストア（署名・インストール）")
        .tint(Color(red: 0, green: 122.0 / 255.0, blue: 1))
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
        .sheet(item: $shareItem) { item in
            AppNextShareSheet(url: item.url)
        }
        .alert("証明書がありません", isPresented: $engine.showCertImportPrompt) {
            Button("証明書をインポート") { showCertImporter = true }
            Button("閉じる", role: .cancel) {}
        } message: {
            Text("既存の証明書（.p12）をそのままインポートすると、署名・インストール・リフレッシュに使えます")
        }
        .alert("証明書のパスワード", isPresented: $engine.showImportPassword) {
            SecureField("パスワード", text: $engine.importPassword)
            Button("インポート") { engine.submitImportPassword() }
            Button("キャンセル", role: .cancel) { engine.cancelImportPassword() }
        } message: {
            Text("取り込む証明書（.p12）のパスワードを入力してください")
        }
        .alert("2ファクタ認証", isPresented: $engine.showTwoFactor) {
            TextField("認証コード", text: $engine.twoFactorCode)
                .keyboardType(.numberPad)
            Button("送信") { engine.submitTwoFactorCode() }
            Button("キャンセル", role: .cancel) { engine.cancelTwoFactor() }
        } message: {
            Text("Apple IDの確認コードを入力してください")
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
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
