//
//  AppNextSignView.swift
//  Host-side Apple ID login / certificate extraction / IPA install /
//  refresh, inside AppNext (LiveContainer side).
//

import SwiftUI
import UniformTypeIdentifiers

struct AppNextSignView: View {
    @StateObject private var engine = AppNextSignEngine.shared
    @State private var password = ""
    @State private var revokeOldest = false
    @State private var showIPAImporter = false

    var body: some View {
        Form {
            Section {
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
                    Text("チーム: \(engine.teamDescription)")
                        .font(.footnote)
                }
                if !engine.certificateDescription.isEmpty {
                    Text(engine.certificateDescription)
                        .font(.footnote)
                }
            } header: {
                Text("Apple IDと証明書")
            } footer: {
                Text("取り出した証明書は「証明書/Exported/AppNextSigningCertificate.p12」に書き出されます。パスワードは保存しません。")
            }

            Section {
                Text(engine.importedDescription)
                    .font(.footnote)
                Button {
                    engine.refreshImportedDescription()
                } label: {
                    Text("取り込み済み証明書を再確認")
                }
            } header: {
                Text("取り込み証明書（E-Signなど）")
            } footer: {
                Text("ファイルアプリでAppNextの「証明書」フォルダに .p12 と .mobileprovision を入れると、同梱プロファイルで署名できます。別チームの証明書でも使えます。")
            }

            Section {
                Button {
                    showIPAImporter = true
                } label: {
                    Text("IPAを選んでインストール")
                }
                .disabled(engine.busy)
            } header: {
                Text("IPAインストール")
            } footer: {
                Text("インストールにはLocalDevVPNをオンにし、ペアリングファイルが必要です。取り込みプロファイルが一致する場合は元のバンドルIDのまま、Apple ID署名（無料チーム）の場合はバンドルIDにチームIDが付きます。")
            }

            Section {
                if engine.managedApps.isEmpty {
                    Text("管理中のアプリはありません")
                        .foregroundColor(.secondary)
                }
                ForEach(engine.managedApps) { app in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(app.name)
                        Text(app.installedBundleID)
                            .font(.footnote)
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
            } header: {
                Text("リフレッシュ")
            } footer: {
                Text("元のIPAをキャッシュしているため、再署名して入れ直します。AppNext本体を更新する場合は、AppNextのIPAを選んでインストールしてください。")
            }

            Section {
                if engine.busy {
                    HStack {
                        ProgressView()
                        Text(engine.statusText)
                            .font(.footnote)
                    }
                }
                ForEach(Array(engine.logLines.suffix(40).enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.system(.footnote, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("ログ")
            } footer: {
                Text("詳細ログは Documents/AppNextSign/log.txt に保存されます。")
            }
        }
        // The host settings container can render this Form slightly
        // wider than the screen, clipping the left edge of rows and
        // section headers/footers; inset it a little to compensate.
        .padding(.horizontal, 12)
        .navigationTitle("署名・インストール")
        .fileImporter(
            isPresented: $showIPAImporter,
            allowedContentTypes: [UTType(filenameExtension: "ipa") ?? .data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task { await engine.installIPA(at: url) }
            }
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
        }
    }
}
