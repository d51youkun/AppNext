//
//  AppNextSignEngine.swift
//  AppNext host-side signing / install / refresh.
//
//  Fresh implementation for AppNext. Apple ID authentication,
//  developer-portal operations and IPA re-signing use AltSign
//  (SideStore/AltSign, SwiftPM). On-device installation uses
//  minimuxer (SideStore/minimuxer, SwiftPM) over LocalDevVPN with
//  the pairing file the host already keeps. Imported certificate
//  packages (E-Sign style .p12 + .mobileprovision) are used with
//  their bundled provisioning profile, so a different team's
//  certificate can sign here even though the builtin store cannot
//  use it (the store fetches profiles from the portal instead).
//

import Foundation
import UIKit
import AltSign
import Minimuxer
import MinimuxerCommon

struct AppNextManagedApp: Codable, Identifiable {
    var id: String { installedBundleID }
    var name: String
    var originalBundleID: String
    var installedBundleID: String
    var cachedIPAFileName: String
    var source: String            // "appleID" or "imported"
    var profileExpiration: Date?
    var lastRefresh: Date?
}

struct AppNextImportedPair {
    var certificate: ALTCertificate
    var profile: ALTProvisioningProfile
    var label: String
}

enum AppNextSignError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

@MainActor
final class AppNextSignEngine: ObservableObject {
    static let shared = AppNextSignEngine()

    @Published var busy = false
    @Published var statusText = ""
    @Published var logLines: [String] = []
    @Published var appleID: String = UserDefaults.standard.string(forKey: "AppNextSignAppleID") ?? ""
    @Published var teamDescription = ""
    @Published var certificateDescription = ""
    @Published var importedDescription = ""
    @Published var managedApps: [AppNextManagedApp] = []
    @Published var showTwoFactor = false
    @Published var twoFactorCode = ""

    private var account: ALTAccount?
    private var session: ALTAppleAPISession?
    private var team: ALTTeam?
    private var certificate: ALTCertificate?
    private var twoFactorContinuation: ((String?) -> Void)?
    private var minimuxerStarted = false

    private let keychainService = "com.kdt.livecontainer.appnextsign"
    private let anisetteServer = "https://ani.sidestore.io"
    private let xcodeVersion = "26.0 (26A242)"

    private init() {
        loadManagedApps()
        refreshImportedDescription()
        if let teamID = keychainRead("teamID"),
           let teamName = keychainRead("teamName") {
            teamDescription = "\(teamName) (\(teamID))"
        }
        if let serial = keychainRead("certificateSerial") {
            certificateDescription = "保存済み証明書: \(serial)"
        }
    }

    // MARK: - Paths

    var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var signDirectory: URL {
        let dir = documentsURL.appendingPathComponent("AppNextSign", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var cacheDirectory: URL {
        let dir = signDirectory.appendingPathComponent("cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var certificateDirectory: URL {
        let dir = documentsURL.appendingPathComponent("証明書", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Logging

    func log(_ text: String) {
        let line = "[\(Self.timeFormatter.string(from: Date()))] \(text)"
        logLines.append(line)
        if logLines.count > 300 { logLines.removeFirst(logLines.count - 300) }
        statusText = text
        let logURL = signDirectory.appendingPathComponent("log.txt")
        if let data = (line + "\n").data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: logURL) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: logURL)
            }
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    // MARK: - Keychain (host's own slots)

    private func keychainWrite(_ account: String, _ data: Data?) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        guard let data else { return }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    private func keychainReadData(_ account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private func keychainRead(_ account: String) -> String? {
        keychainReadData(account).flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: - Anisette

    private func fetchAnisetteData() async throws -> ALTAnisetteData {
        guard let url = URL(string: anisetteServer + "/") else {
            throw AppNextSignError.message("anisetteサーバーURLが不正です")
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let rawJSON = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppNextSignError.message("anisetteデータを取得できませんでした")
        }
        // The anisette server spells keys like "X-MMe-Client-Info"
        // (capital MMe) while "X-Mme-Device-Id" uses Mme, so match
        // keys case-insensitively instead of guessing the casing.
        var json: [String: String] = [:]
        for (key, rawValue) in rawJSON {
            if let text = rawValue as? String {
                json[key.lowercased()] = text
            } else if let number = rawValue as? NSNumber {
                json[key.lowercased()] = number.stringValue
            }
        }
        func value(_ key: String) throws -> String {
            guard let v = json[key.lowercased()], !v.isEmpty else {
                throw AppNextSignError.message("anisetteデータに \(key) がありません")
            }
            return v
        }
        let dateText = try value("X-Apple-I-Client-Time")
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = iso.date(from: dateText) ?? ISO8601DateFormatter().date(from: dateText) ?? Date()
        return ALTAnisetteData(
            machineID: try value("X-Apple-I-MD-M"),
            oneTimePassword: try value("X-Apple-I-MD"),
            localUserID: try value("X-Apple-I-MD-LU"),
            routingInfo: UInt64(try value("X-Apple-I-MD-RINFO")) ?? 0,
            deviceUniqueIdentifier: try value("X-Mme-Device-Id"),
            deviceSerialNumber: try value("X-Apple-I-SRL-NO"),
            deviceDescription: try value("X-MMe-Client-Info"),
            date: date,
            locale: Locale(identifier: (try? value("X-Apple-Locale")) ?? "ja_JP"),
            timeZone: TimeZone(identifier: (try? value("X-Apple-I-TimeZone")) ?? "Asia/Tokyo") ?? .current
        )
    }

    // MARK: - Apple ID login + certificate extraction

    private var lastLoginFailureAt: Date?

    func loginAndExtractCertificate(password: String, revokeOldestIfNeeded: Bool) async {
        guard !busy else { return }
        // One attempt per explicit tap; ignore taps that land within
        // a few seconds of a failure so they cannot spin in a loop.
        if let failedAt = lastLoginFailureAt,
           Date().timeIntervalSince(failedAt) < 3 {
            return
        }
        busy = true
        defer { busy = false }
        do {
            try await login(password: password)
            try await ensureCertificate(revokeOldestIfNeeded: revokeOldestIfNeeded)
            lastLoginFailureAt = nil
            log("証明書の取り出しが完了しました")
        } catch {
            lastLoginFailureAt = Date()
            log("失敗: \(error.localizedDescription)")
        }
    }

    private func login(password: String) async throws {
        let trimmedID = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty, !password.isEmpty else {
            throw AppNextSignError.message("Apple IDとパスワードを入力してください")
        }
        UserDefaults.standard.set(trimmedID, forKey: "AppNextSignAppleID")
        log("anisetteデータを取得中…")
        let anisette = try await fetchAnisetteData()
        log("Apple IDでサインイン中…")
        let (account, session): (ALTAccount, ALTAppleAPISession) = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.authenticate(
                appleID: trimmedID,
                password: password,
                anisetteData: anisette,
                xcodeVersion: xcodeVersion,
                verificationHandler: { [weak self] completion in
                    Task { @MainActor in
                        guard let self else { completion(nil); return }
                        self.twoFactorContinuation = completion
                        self.twoFactorCode = ""
                        self.showTwoFactor = true
                        self.log("2ファクタ認証コードの入力待ちです")
                    }
                },
                completionHandler: { account, session, error in
                    if let account, let session {
                        continuation.resume(returning: (account, session))
                    } else {
                        continuation.resume(throwing: error ?? AppNextSignError.message("サインインに失敗しました"))
                    }
                }
            )
        }
        self.account = account
        self.session = session
        log("サインインしました: \(account.appleID)")

        let teams: [ALTTeam] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                if let teams, !teams.isEmpty {
                    continuation.resume(returning: teams)
                } else {
                    continuation.resume(throwing: error ?? AppNextSignError.message("チームが見つかりません"))
                }
            }
        }
        // Prefer a free team (the common sideloading case), else the first.
        let chosen = teams.first(where: { $0.type == .free }) ?? teams[0]
        team = chosen
        teamDescription = "\(chosen.name) (\(chosen.identifier))"
        keychainWrite("teamID", chosen.identifier.data(using: .utf8))
        keychainWrite("teamName", chosen.name.data(using: .utf8))
        log("チーム: \(teamDescription) 種別=\(chosen.type.rawValue)")
    }

    func submitTwoFactorCode() {
        let code = twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines)
        showTwoFactor = false
        twoFactorContinuation?(code.isEmpty ? nil : code)
        twoFactorContinuation = nil
    }

    func cancelTwoFactor() {
        showTwoFactor = false
        twoFactorContinuation?(nil)
        twoFactorContinuation = nil
    }

    private func ensureCertificate(revokeOldestIfNeeded: Bool) async throws {
        guard let team, let session else {
            throw AppNextSignError.message("先にApple IDでサインインしてください")
        }
        // Reuse the stored certificate when the portal still lists it.
        if let storedData = keychainReadData("certificateP12"),
           let stored = try? ALTCertificate(p12Data: storedData, password: "") {
            let portalCerts = try await fetchCertificates(team: team, session: session)
            if portalCerts.contains(where: { $0.serialNumber == stored.serialNumber }) {
                certificate = stored
                certificateDescription = "証明書: \(stored.serialNumber)"
                log("保存済み証明書を再利用します: \(stored.serialNumber)")
                try exportCertificate(stored)
                return
            }
            log("保存済み証明書はポータルに無いため、新しく作成します")
        }
        do {
            let created = try await addCertificate(team: team, session: session)
            try storeCertificate(created)
        } catch {
            let nsError = error as NSError
            let tooMany = nsError.localizedDescription.localizedCaseInsensitiveContains("too many")
                || nsError.localizedDescription.contains("証明書")
            guard revokeOldestIfNeeded, tooMany else { throw error }
            log("証明書の上限のため、最も古い証明書を失効して再試行します")
            let portalCerts = try await fetchCertificates(team: team, session: session)
            guard let oldest = portalCerts.sorted(by: { $0.creationDate < $1.creationDate }).first else {
                throw error
            }
            let revoked: Bool = try await withCheckedThrowingContinuation { continuation in
                ALTAppleAPI.shared.revoke(oldest, for: team, session: session) { success, error in
                    if success {
                        continuation.resume(returning: true)
                    } else {
                        continuation.resume(throwing: error ?? AppNextSignError.message("証明書の失効に失敗しました"))
                    }
                }
            }
            if revoked {
                log("失効しました: \(oldest.serialNumber)")
                let created = try await addCertificate(team: team, session: session)
                try storeCertificate(created)
            }
        }
    }

    private func fetchCertificates(team: ALTTeam, session: ALTAppleAPISession) async throws -> [ALTX509Certificate] {
        try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchCertificates(for: team, session: session) { certs, error in
                if let certs {
                    continuation.resume(returning: certs)
                } else {
                    continuation.resume(throwing: error ?? AppNextSignError.message("証明書一覧の取得に失敗しました"))
                }
            }
        }
    }

    private func addCertificate(team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTCertificate {
        log("証明書を作成中…")
        return try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.addCertificate(machineName: "AppNext", to: team, session: session) { cert, error in
                if let cert {
                    continuation.resume(returning: cert)
                } else {
                    continuation.resume(throwing: error ?? AppNextSignError.message("証明書の作成に失敗しました"))
                }
            }
        }
    }

    private func storeCertificate(_ cert: ALTCertificate) throws {
        certificate = cert
        let p12 = try cert.encryptedP12Data(password: "")
        keychainWrite("certificateP12", p12)
        keychainWrite("certificateSerial", cert.serialNumber.data(using: .utf8))
        certificateDescription = "証明書: \(cert.serialNumber)"
        log("証明書を保存しました: \(cert.serialNumber)")
        try exportCertificate(cert)
        // Also feed the host's JIT-less signer slots.
        if let defaults = UserDefaults(suiteName: "group.com.rileytestut.AltStore") {
            defaults.set(p12, forKey: "LCCertificateData")
            defaults.set("", forKey: "LCCertificatePassword")
        }
    }

    private func exportCertificate(_ cert: ALTCertificate) throws {
        let exportedDir = certificateDirectory.appendingPathComponent("Exported", isDirectory: true)
        try FileManager.default.createDirectory(at: exportedDir, withIntermediateDirectories: true)
        let p12 = try cert.encryptedP12Data(password: "")
        let out = exportedDir.appendingPathComponent("AppNextSigningCertificate.p12")
        try p12.write(to: out, options: .atomic)
        log("証明書を書き出しました: 証明書/Exported/AppNextSigningCertificate.p12（パスワード無し）")
    }

    // MARK: - Imported certificate packages (E-Sign style)

    func refreshImportedDescription() {
        let pairs = importedPairs()
        if pairs.isEmpty {
            importedDescription = "取り込み済み証明書パッケージはありません（証明書フォルダに .p12 と .mobileprovision を入れてください）"
        } else {
            importedDescription = pairs.map {
                "\($0.label): \($0.profile.bundleIdentifier) / チーム \($0.profile.teamIdentifier) / 期限 \(Self.dateFormatter.string(from: $0.profile.expirationDate))"
            }.joined(separator: "\n")
        }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private func collectFiles(extensions: Set<String>) -> [URL] {
        var roots = [certificateDirectory, documentsURL]
        // Profiles kept by the certificate-folder import in the app group.
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.rileytestut.AltStore") {
            roots.append(groupURL.appendingPathComponent("ImportedCertificates", isDirectory: true))
            roots.append(groupURL.appendingPathComponent("AppGroup/group.com.rileytestut.AltStore/ImportedCertificates", isDirectory: true))
        }
        var results: [URL] = []
        for root in roots {
            guard let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in enumerator {
                if extensions.contains(url.pathExtension.lowercased()) {
                    results.append(url)
                }
            }
        }
        return results
    }

    private func passwordCandidates(near url: URL) -> [String] {
        var candidates = [""]
        let dir = url.deletingLastPathComponent()
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension.lowercased() == "txt" {
                if let text = try? String(contentsOf: file, encoding: .utf8) {
                    let firstLine = text.components(separatedBy: .newlines).first ?? ""
                    let value = firstLine.contains(":")
                        ? String(firstLine.split(separator: ":", maxSplits: 1).last ?? "")
                            .trimmingCharacters(in: .whitespaces)
                        : firstLine.trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty { candidates.append(value) }
                }
            }
        }
        return candidates
    }

    func importedPairs() -> [AppNextImportedPair] {
        var certificates: [(ALTCertificate, String)] = []
        for url in collectFiles(extensions: ["p12", "pfx"]) {
            guard let data = try? Data(contentsOf: url) else { continue }
            for password in passwordCandidates(near: url) {
                if let cert = try? ALTCertificate(p12Data: data, password: password) {
                    certificates.append((cert, url.lastPathComponent))
                    break
                }
            }
        }
        var pairs: [AppNextImportedPair] = []
        for url in collectFiles(extensions: ["mobileprovision"]) {
            guard let data = try? Data(contentsOf: url),
                  let profile = ALTProvisioningProfile(data: data),
                  profile.expirationDate > Date() else { continue }
            let profileSerials = Set(profile.certificates.map { $0.serialNumber })
            if let match = certificates.first(where: { profileSerials.contains($0.0.serialNumber) }) {
                pairs.append(AppNextImportedPair(certificate: match.0, profile: profile, label: match.1))
            } else if certificates.count == 1 {
                // Single certificate on hand: pair it even if the serial
                // list could not be matched (some profiles omit it).
                pairs.append(AppNextImportedPair(certificate: certificates[0].0, profile: profile, label: certificates[0].1))
            }
        }
        return pairs
    }

    private func profileMatches(_ profile: ALTProvisioningProfile, bundleID: String) -> Bool {
        let pattern = profile.bundleIdentifier
        if pattern == bundleID { return true }
        if pattern.hasSuffix(".*") {
            return bundleID.hasPrefix(String(pattern.dropLast(1)))
        }
        if pattern == "*" { return true }
        return false
    }

    // MARK: - minimuxer (device install)

    private func pairingFileContents() throws -> String {
        let dirs = [
            documentsURL.appendingPathComponent("ペアリングファイル", isDirectory: true),
            documentsURL.appendingPathComponent("AltContainerPairing", isDirectory: true),
            documentsURL,
        ]
        var candidates: [(URL, Date)] = []
        for dir in dirs {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for file in files {
                let ext = file.pathExtension.lowercased()
                let name = file.lastPathComponent.lowercased()
                guard ["plist", "mobiledevicepairing", "pairing"].contains(ext)
                        || name.contains("pairing") else { continue }
                let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                candidates.append((file, date))
            }
        }
        for (file, _) in candidates.sorted(by: { $0.1 > $1.1 }) {
            guard let contents = try? String(contentsOf: file, encoding: .utf8),
                  (try? PairingFileParser.parse(content: contents)) != nil else { continue }
            log("ペアリングファイル: \(file.lastPathComponent)")
            return contents
        }
        throw AppNextSignError.message("ペアリングファイルが見つかりません。Documentsの「ペアリングファイル」フォルダに入れてください")
    }

    private func ensureMinimuxer() async throws {
        if minimuxerStarted {
            let ready = await Minimuxer.shared.core.isReady(withNetworkCheck: false)
            if case .success(true) = ready { return }
        }
        let pairing = try pairingFileContents()
        Minimuxer.shared.set(MinimuxerParams(backend: .idevice))
        await Minimuxer.shared.core.bindConnectionConfig(ConnectionConfigBinding(
            setTunnelIfaceIp: { _ in },
            setTunnelPeerIp: { _ in },
            setTunnelPeerSubnetMask: { _ in },
            setTunnelPeerReachable: { _ in },
            setTunnelIfaceSubnetMask: { _ in },
            getRemoteServerIp: { "" },
            setRemoteReachable: { _ in },
            getOverrideTunnelPeerIp: { "" },
            setOverrideTunnelPeerReachable: { _ in },
            getConnectionMode: { .localVPN }
        ))
        try await Minimuxer.shared.core.start(
            pairingFile: pairing,
            mountPath: documentsURL.path
        )
        minimuxerStarted = true
        let ready = await Minimuxer.shared.core.isReady(withNetworkCheck: false)
        switch ready {
        case .success(true):
            log("端末接続OK（LocalDevVPN）")
        case .success(false), .failure:
            throw AppNextSignError.message("端末に接続できません。LocalDevVPNをオンにして、Wi-Fiに接続してください")
        }
    }

    private func deviceUDID() async throws -> String {
        try await ensureMinimuxer()
        return try await Minimuxer.shared.core.fetchUDID()
    }

    // MARK: - Sign + install

    func installIPA(at pickedURL: URL) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let scoped = pickedURL.startAccessingSecurityScopedResource()
            defer { if scoped { pickedURL.stopAccessingSecurityScopedResource() } }
            let cachedName = pickedURL.lastPathComponent
            let cachedURL = cacheDirectory.appendingPathComponent(cachedName)
            if pickedURL.standardizedFileURL != cachedURL.standardizedFileURL {
                try? FileManager.default.removeItem(at: cachedURL)
                try FileManager.default.copyItem(at: pickedURL, to: cachedURL)
            }
            try await signAndInstall(originalIPA: cachedURL, cachedName: cachedName)
        } catch {
            log("失敗: \(error.localizedDescription)")
        }
    }

    func refresh(_ app: AppNextManagedApp) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let cachedURL = cacheDirectory.appendingPathComponent(app.cachedIPAFileName)
            guard FileManager.default.fileExists(atPath: cachedURL.path) else {
                throw AppNextSignError.message("元のIPAがキャッシュにありません。再度IPAを選んでインストールしてください")
            }
            try await signAndInstall(originalIPA: cachedURL, cachedName: app.cachedIPAFileName)
        } catch {
            log("失敗: \(error.localizedDescription)")
        }
    }

    func refreshAll() async {
        for app in managedApps {
            await refresh(app)
        }
        log("すべて更新が終わりました")
    }

    private struct AppBundleInfo {
        var appURL: URL
        var name: String
        var bundleID: String
        var extensionBundleIDs: [String]
    }

    private func inspectIPA(_ ipaURL: URL) throws -> AppBundleInfo {
        let workDir = signDirectory.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let appURL = try FileManager.default.unzipAppBundle(at: ipaURL, toDirectory: workDir)
        let infoURL = appURL.appendingPathComponent("Info.plist")
        guard let info = NSDictionary(contentsOf: infoURL) as? [String: Any],
              let bundleID = info["CFBundleIdentifier"] as? String else {
            throw AppNextSignError.message("IPAのInfo.plistを読めませんでした")
        }
        let name = (info["CFBundleDisplayName"] as? String)
            ?? (info["CFBundleName"] as? String) ?? bundleID
        var extensionIDs: [String] = []
        let plugIns = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        if let appexes = try? FileManager.default.contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil) {
            for appex in appexes where appex.pathExtension == "appex" {
                if let extInfo = NSDictionary(contentsOf: appex.appendingPathComponent("Info.plist")) as? [String: Any],
                   let extID = extInfo["CFBundleIdentifier"] as? String {
                    extensionIDs.append(extID)
                }
            }
        }
        return AppBundleInfo(appURL: appURL, name: name, bundleID: bundleID,
                             extensionBundleIDs: extensionIDs)
    }

    private func signAndInstall(originalIPA: URL, cachedName: String) async throws {
        log("IPAを確認中: \(cachedName)")
        let info = try inspectIPA(originalIPA)
        defer { try? FileManager.default.removeItem(at: info.appURL.deletingLastPathComponent()) }
        log("アプリ: \(info.name) (\(info.bundleID)) 拡張\(info.extensionBundleIDs.count)件")

        // 1) Imported package whose profile matches the bundle ID wins:
        //    it keeps the original bundle ID and entitlements.
        let pairs = importedPairs()
        refreshImportedDescription()
        if let pair = pairs.first(where: { profileMatches($0.profile, bundleID: info.bundleID) }) {
            log("取り込み証明書で署名します: \(pair.label) / チーム \(pair.profile.teamIdentifier)")
            log("プロファイル: \(pair.profile.bundleIdentifier) 期限 \(Self.dateFormatter.string(from: pair.profile.expirationDate))")
            warnIfGroupMismatch(profile: pair.profile, bundleID: info.bundleID)
            var profiles = [pair.profile]
            for extID in info.extensionBundleIDs {
                if let extPair = pairs.first(where: { profileMatches($0.profile, bundleID: extID) }) {
                    profiles.append(extPair.profile)
                } else {
                    log("注意: 拡張 \(extID) 用のプロファイルがありません")
                }
            }
            let account = ALTAccount()
            let signerTeam = ALTTeam(name: pair.profile.teamName,
                                     identifier: pair.profile.teamIdentifier,
                                     type: .unknown, account: account)
            try await sign(appURL: info.appURL, team: signerTeam,
                           certificate: pair.certificate, profiles: profiles)
            try await installSignedApp(info: info, installedBundleID: info.bundleID,
                                       cachedName: cachedName, source: "imported",
                                       profileExpiration: pair.profile.expirationDate)
            return
        }

        // 2) Apple ID signing.
        guard let team, let session, let certificate else {
            throw AppNextSignError.message("署名できる証明書がありません。Apple IDでサインインして証明書を取り出すか、証明書フォルダにE-Signのパッケージを入れてください")
        }
        try await ensureDeviceRegistered(team: team, session: session)
        let suffix = team.type == .free ? ".\(team.identifier)" : ""
        var profiles: [ALTProvisioningProfile] = []
        var mainProfile: ALTProvisioningProfile?
        for targetID in [info.bundleID] + info.extensionBundleIDs {
            let registeredID = targetID + suffix
            let appID = try await ensureAppID(bundleID: registeredID, name: info.name,
                                              team: team, session: session)
            let profile = try await fetchProfile(appID: appID, team: team, session: session)
            profiles.append(profile)
            if mainProfile == nil { mainProfile = profile }
            log("プロファイル取得: \(registeredID) 期限 \(Self.dateFormatter.string(from: profile.expirationDate))")
        }
        if !suffix.isEmpty {
            log("無料チームのためバンドルIDは \(info.bundleID)\(suffix) としてインストールされます（元のアプリとは別扱いになります）")
            rewriteBundleIDs(appURL: info.appURL, suffix: suffix)
        }
        if let mainProfile { warnIfGroupMismatch(profile: mainProfile, bundleID: info.bundleID + suffix) }
        try await sign(appURL: info.appURL, team: team, certificate: certificate, profiles: profiles)
        try await installSignedApp(info: info, installedBundleID: info.bundleID + suffix,
                                   cachedName: cachedName, source: "appleID",
                                   profileExpiration: mainProfile?.expirationDate)
    }

    private func warnIfGroupMismatch(profile: ALTProvisioningProfile, bundleID: String) {
        // Surface the historic black-screen risk factors in the log:
        // application-identifier / team / app groups must line up.
        log("署名整合性: プロファイル=\(profile.bundleIdentifier) チーム=\(profile.teamIdentifier) 対象=\(bundleID)")
        log("エンタイトルメント: \(profile.entitlements)")
        if bundleID == "com.kdt.livecontainer" {
            log("AppNext本体のリフレッシュ: アプリグループに group.com.rileytestut.AltStore が無いと内蔵ストアのデータが見えなくなる場合があります")
        }
    }

    private func rewriteBundleIDs(appURL: URL, suffix: String) {
        var plists = [appURL.appendingPathComponent("Info.plist")]
        let plugIns = appURL.appendingPathComponent("PlugIns", isDirectory: true)
        if let appexes = try? FileManager.default.contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil) {
            plists += appexes.filter { $0.pathExtension == "appex" }
                .map { $0.appendingPathComponent("Info.plist") }
        }
        for plistURL in plists {
            guard var info = NSDictionary(contentsOf: plistURL) as? [String: Any],
                  let bundleID = info["CFBundleIdentifier"] as? String else { continue }
            info["CFBundleIdentifier"] = bundleID + suffix
            (info as NSDictionary).write(to: plistURL, atomically: true)
        }
    }

    private func ensureDeviceRegistered(team: ALTTeam, session: ALTAppleAPISession) async throws {
        let udid = try await deviceUDID()
        log("端末UDID: \(udid)")
        let deviceType: ALTDeviceType = UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone
        let devices: [ALTDevice] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchDevices(for: team, types: .all, session: session) { devices, error in
                if let devices {
                    continuation.resume(returning: devices)
                } else {
                    continuation.resume(throwing: error ?? AppNextSignError.message("デバイス一覧の取得に失敗しました"))
                }
            }
        }
        if devices.contains(where: { $0.identifier == udid }) { return }
        log("端末をチームに登録中…")
        _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<ALTDevice, Error>) in
            ALTAppleAPI.shared.registerDevice(name: UIDevice.current.name, identifier: udid,
                                              type: deviceType, team: team, session: session) { device, error in
                if let device {
                    continuation.resume(returning: device)
                } else if let error, (error as NSError).localizedDescription.localizedCaseInsensitiveContains("already") {
                    continuation.resume(returning: ALTDevice(name: UIDevice.current.name,
                                                            identifier: udid, type: deviceType))
                } else {
                    continuation.resume(throwing: error ?? AppNextSignError.message("デバイス登録に失敗しました"))
                }
            }
        }
    }

    private func ensureAppID(bundleID: String, name: String,
                             team: ALTTeam, session: ALTAppleAPISession) async throws -> ALTAppID {
        let existing: [ALTAppID] = try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchAppIDs(for: team, session: session) { appIDs, error in
                if let appIDs {
                    continuation.resume(returning: appIDs)
                } else {
                    continuation.resume(throwing: error ?? AppNextSignError.message("App ID一覧の取得に失敗しました"))
                }
            }
        }
        if let found = existing.first(where: { $0.bundleIdentifier == bundleID }) {
            return found
        }
        log("App IDを登録中: \(bundleID)")
        return try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.addAppID(withName: name, bundleIdentifier: bundleID,
                                        team: team, session: session) { appID, error in
                if let appID {
                    continuation.resume(returning: appID)
                } else {
                    continuation.resume(throwing: error ?? AppNextSignError.message("App IDの登録に失敗しました（無料アカウントは7日で10件まで）"))
                }
            }
        }
    }

    private func fetchProfile(appID: ALTAppID, team: ALTTeam,
                              session: ALTAppleAPISession) async throws -> ALTProvisioningProfile {
        let deviceType: ALTDeviceType = UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone
        return try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchProvisioningProfile(for: appID, deviceType: deviceType,
                                                        team: team, session: session) { profile, error in
                if let profile {
                    continuation.resume(returning: profile)
                } else {
                    continuation.resume(throwing: error ?? AppNextSignError.message("プロファイルの取得に失敗しました"))
                }
            }
        }
    }

    private func sign(appURL: URL, team: ALTTeam, certificate: ALTCertificate,
                      profiles: [ALTProvisioningProfile]) async throws {
        log("署名中…")
        let signer = ALTSigner(team: team, certificate: certificate)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            _ = signer.signApp(at: appURL, provisioningProfiles: profiles) { success, error in
                if success {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: error ?? AppNextSignError.message("署名に失敗しました"))
                }
            }
        }
        log("署名完了")
    }

    private func installSignedApp(info: AppBundleInfo, installedBundleID: String,
                                  cachedName: String, source: String,
                                  profileExpiration: Date?) async throws {
        let signedIPA = try FileManager.default.zipAppBundle(at: info.appURL)
        try await ensureMinimuxer()
        log("端末へ送信中…（LocalDevVPN）")
        let bytes = try Data(contentsOf: signedIPA, options: .mappedIfSafe)
        try await Minimuxer.shared.core.sendIpaAfc(bundleId: installedBundleID, ipaBytes: bytes)
        log("インストール中…")
        try await Minimuxer.shared.core.installIpa(bundleId: installedBundleID)
        log("インストール完了: \(info.name) (\(installedBundleID))")
        upsertManaged(AppNextManagedApp(
            name: info.name,
            originalBundleID: info.bundleID,
            installedBundleID: installedBundleID,
            cachedIPAFileName: cachedName,
            source: source,
            profileExpiration: profileExpiration,
            lastRefresh: Date()
        ))
    }

    // MARK: - Managed apps registry

    private var managedURL: URL { signDirectory.appendingPathComponent("managed.json") }

    private func loadManagedApps() {
        guard let data = try? Data(contentsOf: managedURL),
              let apps = try? JSONDecoder().decode([AppNextManagedApp].self, from: data) else { return }
        managedApps = apps
    }

    private func saveManagedApps() {
        if let data = try? JSONEncoder().encode(managedApps) {
            try? data.write(to: managedURL, options: .atomic)
        }
    }

    private func upsertManaged(_ app: AppNextManagedApp) {
        if let index = managedApps.firstIndex(where: { $0.installedBundleID == app.installedBundleID }) {
            managedApps[index] = app
        } else {
            managedApps.append(app)
        }
        saveManagedApps()
    }

    func removeManaged(_ app: AppNextManagedApp) {
        managedApps.removeAll { $0.installedBundleID == app.installedBundleID }
        saveManagedApps()
    }
}
