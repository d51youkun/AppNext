//
//  AppNextSignEngine.swift
//  AppNext host-side signing / install / refresh.
//
//  Fresh implementation for AppNext. Apple ID login happens only in
//  the builtin SideStore (Beta); this engine syncs the certificate
//  and session SideStore extracted (keychain signingCertificate /
//  appleIDAdsid / appleIDXcodeToken) so host-side install and
//  refresh use the same certificate. Developer-portal operations
//  and IPA re-signing use AltSign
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
import Compression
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

struct AppNextLogEntry: Identifiable {
    var id: Int
    var text: String
}

struct AppNextSourceApp: Identifiable {
    var id: String { bundleID }
    var name: String
    var bundleID: String
    var version: String
    var downloadURL: URL
    var subtitle: String
}

enum AppNextSignError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

/// AppNext 1.6.4: GrandSlam client-identity headers.
///
/// Since 2026-12-25 Apple's GrandSlam endpoint rejects the SRP
/// init request with -20970 before the password is checked,
/// unless the request carries a recognised client identity.
/// 1.6.3's minimal SideStore identity still got -20970 on
/// device, so this now sends the complete Xcode identity
/// verified upstream (SideStore/SideSign#13, isideload
/// 476ca113): app name / bundle id / X-Apple-App-Info /
/// X-Xcode-Version / serial headers plus capp/cbid and the
/// serial in the cpd payload, always overwritten. The old
/// anisette client-info label is modernised on GSA requests
/// only (the provisioning seed values are unchanged).
/// AltSign does not send these yet, so inject at the
/// URLSession layer in the host process too. Only
/// gsa.apple.com requests are touched.
enum AppNextGrandSlam {
    static func identityRequest(_ request: URLRequest) -> URLRequest {
        guard request.url?.host?.lowercased() == "gsa.apple.com"
        else { return request }
        var mutable = request
        var streamDrained = false
        if mutable.httpBody == nil, let stream = mutable.httpBodyStream,
           let drained = drain(stream) {
            mutable.httpBody = drained
            mutable.httpBodyStream = nil
            streamDrained = true
        }
        var serial = validSerial(
            mutable.value(forHTTPHeaderField: "X-Apple-I-SRL-NO"))
        var bodyRewritten = false
        if let body = mutable.httpBody, !body.isEmpty {
            var format = PropertyListSerialization.PropertyListFormat.xml
            if var plist = (try? PropertyListSerialization.propertyList(
                   from: body, options: [], format: &format))
                   as? [String: Any],
               var req = plist["Request"] as? [String: Any] {
                var cpd = req["cpd"] as? [String: Any] ?? [:]
                if let cpdSerial = validSerial(cpd["X-Apple-I-SRL-NO"]) {
                    serial = cpdSerial
                }
                let finalSerial = serial ?? "C02000000000"
                serial = finalSerial
                cpd["capp"] = "Xcode"
                cpd["cbid"] = "com.apple.dt.Xcode"
                cpd["X-Apple-I-SRL-NO"] = finalSerial
                req["cpd"] = cpd
                plist["Request"] = req
                if let rewritten = try? PropertyListSerialization.data(
                    fromPropertyList: plist, format: format, options: 0) {
                    mutable.httpBody = rewritten
                    bodyRewritten = true
                }
            }
        }
        if bodyRewritten || streamDrained {
            mutable.setValue("\(mutable.httpBody?.count ?? 0)",
                             forHTTPHeaderField: "Content-Length")
        }
        mutable.setValue("Xcode",
                         forHTTPHeaderField: "X-Apple-Client-App-Name")
        mutable.setValue("com.apple.dt.Xcode",
                         forHTTPHeaderField: "X-Apple-I-Client-Bundle-Id")
        mutable.setValue("com.apple.gs.xcode.auth",
                         forHTTPHeaderField: "X-Apple-App-Info")
        mutable.setValue("27.0 (27A5218g)",
                         forHTTPHeaderField: "X-Xcode-Version")
        mutable.setValue(serial ?? "C02000000000",
                         forHTTPHeaderField: "X-Apple-I-SRL-NO")
        mutable.setValue(
            "<MacBookPro17,1> <Mac OS X;26.2.2;25C56> "
                + "<com.apple.AuthKit/1 (com.apple.akd/1.0)>",
            forHTTPHeaderField: "X-MMe-Client-Info")
        let userAgent = mutable.value(forHTTPHeaderField: "User-Agent")
        if userAgent == nil || userAgent!.contains("akd/")
            || userAgent!.contains("CFNetwork/811") {
            mutable.setValue("akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0",
                             forHTTPHeaderField: "User-Agent")
        }
        return mutable
    }

    /// A usable serial is a non-empty string other than "0"
    /// (cpd sometimes carries an empty / zero placeholder).
    private static func validSerial(_ value: Any?) -> String? {
        let text: String?
        switch value {
        case let string as String:
            text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        case let number as NSNumber:
            text = number.stringValue
        default:
            text = nil
        }
        guard let text = text, !text.isEmpty, text != "0" else {
            return nil
        }
        return text
    }

    /// Drain an httpBodyStream into data so the cpd payload
    /// can be rewritten.
    private static func drain(_ stream: InputStream) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        if stream.streamStatus == .notOpen {
            stream.open()
        }
        defer { stream.close() }
        while true {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read > 0 {
                data.append(buffer, count: read)
            } else if read == 0 {
                break
            } else {
                return data.isEmpty ? nil : data
            }
        }
        return data
    }

    private static var installed = false

    static func installIdentityHook() {
        guard !installed else { return }
        installed = true
        let pairs: [(Selector, Selector)] = [
            (Selector("dataTaskWithRequest:completionHandler:"),
             Selector("appnext_dataTaskWithRequest:completionHandler:")),
            (Selector("dataTaskWithRequest:"),
             Selector("appnext_dataTaskWithRequest:")),
        ]
        for (original, swizzled) in pairs {
            guard let originalMethod = class_getInstanceMethod(
                    URLSession.self, original),
                  let swizzledMethod = class_getInstanceMethod(
                    URLSession.self, swizzled) else { continue }
            method_exchangeImplementations(originalMethod, swizzledMethod)
        }
    }
}

extension URLSession {
    @objc(appnext_dataTaskWithRequest:completionHandler:)
    func appnext_dataTask(
        with request: URLRequest,
        completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void
    ) -> URLSessionDataTask {
        return appnext_dataTask(
            with: AppNextGrandSlam.identityRequest(request),
            completionHandler: completionHandler)
    }

    @objc(appnext_dataTaskWithRequest:)
    func appnext_dataTask(with request: URLRequest) -> URLSessionDataTask {
        return appnext_dataTask(
            with: AppNextGrandSlam.identityRequest(request))
    }
}

@MainActor
final class AppNextSignEngine: ObservableObject {
    static let shared = AppNextSignEngine()

    @Published var busy = false
    @Published var statusText = ""
    @Published var logLines: [AppNextLogEntry] = []
    /// Install/refresh progress 0...1 with a Japanese stage label.
    @Published var progress: Double = 0
    @Published var progressLabel = ""
    @Published var showCertImportPrompt = false
    @Published var sourceApps: [AppNextSourceApp] = []
    @Published var sourceDescription = ""
    @Published var jitlessDescription = ""
    @Published var pairingDescription = ""
    @Published var appleID: String = UserDefaults.standard.string(forKey: "AppNextSignAppleID") ?? ""
    @Published var teamDescription = ""
    @Published var certificateDescription = ""
    @Published var importedDescription = ""
    @Published var managedApps: [AppNextManagedApp] = []
    @Published var showTwoFactor = false
    @Published var twoFactorCode = ""
    @Published var showImportPassword = false
    @Published var importPassword = ""

    private var account: ALTAccount?
    private var session: ALTAppleAPISession?
    /// Xcode token the cached session was built from, so a fresh
    /// AppNextStore sign-in (new token) replaces a stale session
    /// instead of the expired one being reused forever.
    private var sessionToken: String?
    private var team: ALTTeam?
    private var certificate: ALTCertificate?
    private var twoFactorContinuation: ((String?) -> Void)?
    private var minimuxerStarted = false
    /// 現在の端末接続経路（"直接接続" / "AppNextVPN"）。
    private var minimuxerRoute: String?

    private let keychainService = "com.kdt.livecontainer.appnextsign"
    // Primary first; the public anisette servers are flaky
    // (empty replies / timeouts), so fall through the list.
    // 1.6.7: live server first (2026-12-29 both
    // sidestore.io hosts answered 502, mac-ani 200).
    private let anisetteServers = [
        "https://mac-ani.jkcoxson.com",
        "https://new.ani.sidestore.io",
        "https://ani.sidestore.io",
    ]
    private let xcodeVersion = "26.0 (26A242)"

    private init() {
        AppNextGrandSlam.installIdentityHook()
        loadManagedApps()
        // Load the stored certificate first so the SideStore sync in
        // refreshImportedDescription compares against it.
        if let storedData = keychainReadData("certificateP12"),
           let stored = try? ALTCertificate(p12Data: storedData, password: "") {
            certificate = stored
        }
        refreshImportedDescription()
        if let teamID = keychainRead("teamID"),
           let teamName = keychainRead("teamName") {
            teamDescription = "\(teamName) (\(teamID))"
        }
        if let serial = keychainRead("certificateSerial") {
            certificateDescription = "保存済み証明書: \(serial)"
        }
        // SideStore login is the source of truth for the certificate.
        syncSideStoreCertificate()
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

    private var logSequence = 0
    private var lastLogText = ""
    private var lastLogAt = Date.distantPast

    func log(_ text: String) {
        // Drop exact duplicates landing back-to-back (the picker and
        // retry paths could emit the same line twice).
        let now = Date()
        if text == lastLogText, now.timeIntervalSince(lastLogAt) < 2 {
            return
        }
        lastLogText = text
        lastLogAt = now
        let line = "[\(Self.timeFormatter.string(from: now))] \(text)"
        logSequence += 1
        logLines.append(AppNextLogEntry(id: logSequence, text: line))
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

    private func keychainWrite(service: String, account: String, data: Data?) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
        ]
        SecItemDelete(query as CFDictionary)
        guard let data else { return }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        add[kSecAttrSynchronizable as String] = true
        SecItemAdd(add as CFDictionary, nil)
    }

    private func keychainWrite(_ account: String, _ data: Data?) {
        keychainWrite(service: keychainService, account: account, data: data)
    }

    private func keychainReadData(service: String, account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private func keychainReadData(_ account: String) -> Data? {
        keychainReadData(service: keychainService, account: account)
    }

    // MARK: - SideStore certificate / session sync

    /// SideStore stores its keychain items under a service name that
    /// depends on swizzle timing (host ID or its own ID); check both.
    /// The AltStore-era service is read as a migration fallback.
    private let sideStoreServices = ["com.kdt.livecontainer",
                                     "com.SideStore.SideStore"]
    private let legacyStoreService = "com.rileytestut.AltStore"

    private func sideStoreKeychainRead(_ account: String) -> Data? {
        for service in sideStoreServices + [legacyStoreService] {
            if let data = keychainReadData(service: service, account: account),
               !data.isEmpty {
                return data
            }
        }
        return nil
    }

    /// The certificate SideStore extracted on Apple ID login.
    /// SideStore encrypts the p12 with the serial number as password
    /// and stores that password in signingCertificatePassword.
    func readSideStoreCertificate() -> ALTCertificate? {
        for service in sideStoreServices + [legacyStoreService] {
            guard let data = keychainReadData(service: service,
                                              account: "signingCertificate"),
                  !data.isEmpty else { continue }
            let storedPassword = keychainReadData(
                service: service, account: "signingCertificatePassword")
                .flatMap { String(data: $0, encoding: .utf8) }
            var candidates: [String?] = []
            if let storedPassword, !storedPassword.isEmpty {
                candidates.append(storedPassword)
            }
            candidates.append("")
            candidates.append(nil)
            for password in candidates {
                if let cert = try? ALTCertificate(p12Data: data, password: password),
                   !cert.serialNumber.isEmpty {
                    return cert
                }
            }
        }
        return nil
    }

    /// Seed SideStore's slots (its own format: p12 password = serial
    /// number) so signing in there reuses this certificate instead of
    /// creating a new one. Never revokes anything.
    private func writeSideStoreCertificate(_ cert: ALTCertificate) {
        guard let stored = try? cert.encryptedP12Data(password: cert.serialNumber)
        else { return }
        for service in sideStoreServices {
            keychainWrite(service: service, account: "signingCertificate",
                          data: stored)
            keychainWrite(service: service,
                          account: "signingCertificatePassword",
                          data: cert.serialNumber.data(using: .utf8))
            keychainWrite(service: service,
                          account: "importedCert_\(cert.serialNumber)",
                          data: stored)
        }
    }

    /// Adopt the SideStore certificate when it changed; seed
    /// SideStore from the host certificate when it has none.
    func syncSideStoreCertificate() {
        if let sideStoreCert = readSideStoreCertificate() {
            if certificate?.serialNumber != sideStoreCert.serialNumber {
                do {
                    try storeCertificate(sideStoreCert)
                    certificateDescription =
                        "証明書: \(sideStoreCert.serialNumber)（AppNextStoreで取得）"
                    log("AppNextStoreの証明書を取り込みました: \(sideStoreCert.serialNumber)。JITレスにも配置しました")
                } catch {
                    log("AppNextStoreの証明書を取り込めませんでした: \(error.localizedDescription)")
                }
            }
        } else if let certificate {
            writeSideStoreCertificate(certificate)
        }
    }

    /// Map Apple's raw auth failures to guidance. An expired
    /// session answers "Your session has expired. Please log in.
    /// (-1)"; a re-login against a stuck ADI session gets a raw
    /// 503 HTML page. Neither is shown verbatim any more.
    static func friendlyAuthError(_ error: Error) -> String {
        let text = error.localizedDescription
        let lower = text.lowercased()
        if lower.contains("session has expired") {
            return "セッションが切れました。AppNextStoreでApple IDに再サインインしてください（証明書はそのまま使われます）"
        }
        if lower.contains("503 service")
            || lower.contains("unparseable format")
            || lower.contains("<html") {
            return "Appleのサインインサーバーが応答を返しませんでした（503）。少し待ってから、AppNextStoreでもう一度だけサインインを試してください"
        }
        if lower.contains("-20970") {
            return "サインインに失敗しました（-20970）。パスワードが違う場合もありますが、Apple側の確認で弾かれることもあります。少し待ってから、AppNextStoreでもう一度だけ試してください。繰り返し試さないでください（証明書はそのまま使われます）"
        }
        if lower.contains("-29004") {
            return "Apple側の環境確認で弾かれました（-29004）。少し待ってから、AppNextStoreでもう一度だけサインインを試してください。繰り返し試さないでください（証明書はそのまま使われます）"
        }
        if lower.contains("profileinstall")
            || lower.contains("install status is not an unsigned integer") {
            return "プロファイルの配置で端末の応答を読み取れませんでした（ProfileInstall）。Wi-Fiに接続するかAppNextVPNをオンにして、もう一度試してください。それでも直らない場合はペアリングファイルを配置し直してください"
        }
        if lower.contains("-1001") || lower.contains("timed out")
            || text.contains("タイムアウト") {
            return "通信がタイムアウトしました。少し待ってから、もう一度だけ試してください"
        }
        return text
    }

    /// Drop the cached portal session after an auth failure so the
    /// next attempt re-reads AppNextStore's stored credentials
    /// instead of reusing the expired session forever. Stored
    /// login info and the certificate are not touched.
    private func invalidateSessionIfAuthFailure(_ error: Error) {
        let lower = error.localizedDescription.lowercased()
        if lower.contains("session has expired")
            || lower.contains("503 service")
            || lower.contains("unparseable format") {
            session = nil
            sessionToken = nil
            team = nil
        }
    }

    /// Rebuild the developer-portal session from the credentials
    /// SideStore stored on login (adsid + Xcode token), so host-side
    /// install/refresh work after a SideStore-only login.
    private func ensureSideStoreSession() async throws {
        syncSideStoreCertificate()
        guard let emailData = sideStoreKeychainRead("appleIDEmailAddress"),
              let email = String(data: emailData, encoding: .utf8),
              let adsidData = sideStoreKeychainRead("appleIDAdsid"),
              let adsid = String(data: adsidData, encoding: .utf8),
              let tokenData = sideStoreKeychainRead("appleIDXcodeToken"),
              let token = String(data: tokenData, encoding: .utf8),
              !email.isEmpty, !adsid.isEmpty, !token.isEmpty else {
            // A host-side login session, if one exists, still works.
            if session != nil, team != nil { return }
            throw AppNextSignError.message(
                "AppNextStoreでApple IDにログインしてください。ログインすると証明書が抽出され、本体側の署名・リフレッシュにも使えます")
        }
        // Reuse the cached session only while AppNextStore still
        // holds the same token; after a re-sign-in the token
        // changes and the stale (expired) session must go.
        if session != nil, team != nil, sessionToken == token { return }
        let anisette = try await fetchAnisetteData()
        let account = ALTAccount()
        account.appleID = email
        account.identifier = adsid
        let session = ALTAppleAPISession(dsid: adsid, authToken: token,
                                         anisetteData: anisette,
                                         xcodeVersion: xcodeVersion)
        let teams: [ALTTeam]
        do {
            teams = try await withCheckedThrowingContinuation { continuation in
                ALTAppleAPI.shared.fetchTeams(for: account, session: session) { teams, error in
                    if let teams, !teams.isEmpty {
                        continuation.resume(returning: teams)
                    } else {
                        continuation.resume(throwing: error ?? AppNextSignError.message(
                            "チームを取得できませんでした。AppNextStoreで再度ログインしてください"))
                    }
                }
            }
        } catch {
            invalidateSessionIfAuthFailure(error)
            throw AppNextSignError.message(Self.friendlyAuthError(error))
        }
        let chosen = teams.first(where: { $0.type == .free }) ?? teams[0]
        self.account = account
        self.session = session
        sessionToken = token
        team = chosen
        appleID = email
        teamDescription = "\(chosen.name) (\(chosen.identifier))"
        keychainWrite("teamID", chosen.identifier.data(using: .utf8))
        keychainWrite("teamName", chosen.name.data(using: .utf8))
        log("AppNextStoreのログイン情報でセッションを引き継ぎました: \(email) / チーム \(teamDescription)")
    }

    private func keychainRead(_ account: String) -> String? {
        keychainReadData(account).flatMap { String(data: $0, encoding: .utf8) }
    }

    // MARK: - Anisette

    private func fetchAnisetteData() async throws -> ALTAnisetteData {
        var rawJSON: [String: Any]?
        var lastFailure = ""
        for server in anisetteServers {
            guard let url = URL(string: server + "/") else { continue }
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            request.timeoutInterval = 15
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse,
                      http.statusCode == 200,
                      let parsed = try JSONSerialization.jsonObject(
                          with: data) as? [String: Any] else {
                    lastFailure = "\(server): 応答が不正です"
                    continue
                }
                rawJSON = parsed
                if server != anisetteServers.first {
                    log("anisetteサーバーを切り替えました: \(server)")
                }
                break
            } catch {
                lastFailure = "\(server): \(error.localizedDescription)"
            }
        }
        guard let rawJSON else {
            throw AppNextSignError.message(
                "anisetteデータを取得できませんでした。少し待ってからもう一度試してください（\(lastFailure)）")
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
            deviceDescription: try value("X-MMe-Client-Info")
                .replacingOccurrences(of: "<macOS;",
                                      with: "<Mac OS X;"),
            date: date,
            locale: Locale(identifier: (try? value("X-Apple-Locale")) ?? "ja_JP"),
            timeZone: TimeZone(identifier: (try? value("X-Apple-I-TimeZone")) ?? "Asia/Tokyo") ?? .current
        )
    }

    // MARK: - Apple ID login + certificate extraction

    private var lastLoginFailureAt: Date?

    func loginAndExtractCertificate(password: String) async {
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
            try await ensureCertificate()
            lastLoginFailureAt = nil
            log("証明書の取り出しが完了しました")
        } catch {
            lastLoginFailureAt = Date()
            invalidateSessionIfAuthFailure(error); log("失敗: \(Self.friendlyAuthError(error))")
            promptCertImportIfNeeded(error)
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

    private func ensureCertificate() async throws {
        guard let team, let session else {
            throw AppNextSignError.message("先にApple IDでサインインしてください")
        }
        // Reuse an existing certificate (stored or imported as-is)
        // when the portal still lists it. This is the way out of the
        // certificate limit: no new certificate is created and
        // nothing is revoked.
        let portalCerts = try await fetchCertificates(team: team, session: session)
        var candidates: [(ALTCertificate, String)] = []
        if let sideStoreCert = readSideStoreCertificate() {
            candidates.append((sideStoreCert, "AppNextStoreの証明書"))
        }
        if let storedData = keychainReadData("certificateP12"),
           let stored = try? ALTCertificate(p12Data: storedData, password: "") {
            candidates.append((stored, "保存済み証明書"))
        }
        candidates += allImportedCertificates()
        if let match = candidates.first(where: { candidate in
            portalCerts.contains(where: { $0.serialNumber == candidate.0.serialNumber })
        }) {
            certificate = match.0
            certificateDescription = "証明書: \(match.0.serialNumber)"
            log("既存の証明書をそのまま使います（\(match.1)）: \(match.0.serialNumber)")
            try storeCertificate(match.0)
            return
        }
        if !candidates.isEmpty {
            log("手元の証明書はこのチームのポータルに無いため、新しく作成します")
        }
        do {
            let created = try await addCertificate(team: team, session: session)
            let completed = try await completeCertificateData(created, team: team, session: session)
            try storeCertificate(completed)
        } catch {
            let description = (error as NSError).localizedDescription
            let tooMany = description.localizedCaseInsensitiveContains("maximum number of certificates")
                || description.localizedCaseInsensitiveContains("too many")
                || description.contains("上限")
            if tooMany {
                // Never revoke: the user keeps existing certificates.
                // The way out is importing an existing certificate.
                throw AppNextSignError.message(
                    "証明書の上限に達しているため新しく作成できません。既存の証明書をインポートしてください（下の「証明書をインポート」から .p12 をそのまま取り込めます。失効はしません）。")
            }
            throw error
        }
    }

    // The addCertificate response (certRequest) may not include the
    // certificate body (certContent), leaving x509.data nil; making a
    // PKCS12 from that fails with "Certificate PEM data is missing".
    // Fetch the certificate list from the portal and fill the body in
    // by matching the serial number, keeping the private key that was
    // generated locally for the CSR.
    private func completeCertificateData(_ created: ALTCertificate,
                                         team: ALTTeam,
                                         session: ALTAppleAPISession) async throws -> ALTCertificate {
        if let data = created.data, !data.isEmpty {
            return created
        }
        log("作成応答に証明書本体が無いため、ポータルから取得して補完します")
        func normalized(_ serial: String) -> String {
            let trimmed = serial.uppercased().drop(while: { $0 == "0" })
            return trimmed.isEmpty ? "0" : String(trimmed)
        }
        let target = normalized(created.serialNumber)
        for attempt in 1...5 {
            let portalCerts = try await fetchCertificates(team: team, session: session)
            if let match = portalCerts.first(where: {
                normalized($0.serialNumber) == target && !($0.data?.isEmpty ?? true)
            }) {
                log("証明書本体を補完しました: \(match.serialNumber)")
                return ALTCertificate(x509: match, privateKey: created.privateKey)
            }
            if attempt < 5 {
                log("ポータルに証明書本体がまだ無いため、少し待って再取得します（\(attempt)/5）")
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        throw AppNextSignError.message(
            "証明書は作成されましたが、本体をポータルから取得できませんでした（シリアル: \(created.serialNumber)）。少し待ってからもう一度ログインしてください。")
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
        guard let body = cert.data, !body.isEmpty else {
            throw AppNextSignError.message(
                "証明書本体が無いため保存できません（シリアル: \(cert.serialNumber)）。")
        }
        certificate = cert
        let p12 = try cert.encryptedP12Data(password: "")
        keychainWrite("certificateP12", p12)
        keychainWrite("certificateSerial", cert.serialNumber.data(using: .utf8))
        certificateDescription = "証明書: \(cert.serialNumber)"
        log("証明書を保存しました: \(cert.serialNumber)")
        try exportCertificate(cert)
        // Also place it where the host's JIT-less signer reads it,
        // and seed SideStore so its next login reuses this cert.
        placeCertificateForJITLess(cert)
        writeSideStoreCertificate(cert)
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
        syncSideStoreCertificate()
        restoreImportedCertificateFromKeychainIfNeeded()
        let pairs = importedPairs()
        let certs = allImportedCertificates()
        if pairs.isEmpty && certs.isEmpty {
            importedDescription = "取り込み済み証明書はありません。「証明書ファイルを選んでインポート」から既存の .p12 をそのまま取り込めます"
            return
        }
        var lines = pairs.map {
            "\($0.label): \($0.profile.bundleIdentifier) / チーム \($0.profile.teamIdentifier) / 期限 \(Self.dateFormatter.string(from: $0.profile.expirationDate))"
        }
        let pairedSerials = Set(pairs.map { $0.certificate.serialNumber })
        for (cert, label) in certs where !pairedSerials.contains(cert.serialNumber) {
            lines.append("\(label): 証明書 \(cert.serialNumber)（プロファイル無し。Apple IDログイン後にプロファイルを取得して署名・リフレッシュできます）")
        }
        importedDescription = lines.joined(separator: "\n")
    }

    /// Every imported certificate on hand (picker imports and the
    /// 証明書 folder), deduplicated by serial number.
    func allImportedCertificates() -> [(ALTCertificate, String)] {
        var seen = Set<String>()
        var results: [(ALTCertificate, String)] = []
        for url in collectFiles(extensions: ["p12", "pfx"]) {
            guard let data = try? Data(contentsOf: url) else { continue }
            for password in passwordCandidates(near: url) {
                if let cert = try? ALTCertificate(p12Data: data, password: password),
                   !seen.contains(cert.serialNumber) {
                    seen.insert(cert.serialNumber)
                    results.append((cert, url.lastPathComponent))
                    break
                }
            }
        }
        return results
    }

    private var importedDirectory: URL {
        let dir = certificateDirectory.appendingPathComponent("Imported", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func restoreImportedCertificateFromKeychainIfNeeded() {
        guard let data = keychainReadData("importedCertP12"),
              let cert = try? ALTCertificate(p12Data: data, password: "") else { return }
        let dest = importedDirectory.appendingPathComponent("imported-\(cert.serialNumber).p12")
        if !FileManager.default.fileExists(atPath: dest.path) {
            try? data.write(to: dest, options: .atomic)
        }
    }

    // MARK: - Certificate import (picker)

    private var pendingImportP12: [(data: Data, name: String)] = []

    func importCertificateFiles(at pickedURLs: [URL]) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        var imported = 0
        for pickedURL in pickedURLs {
            let scoped = pickedURL.startAccessingSecurityScopedResource()
            do {
                imported += try importOneFile(at: pickedURL, passwordHints: [""])
            } catch {
                log("インポート失敗（\(pickedURL.lastPathComponent)）: \(error.localizedDescription)")
            }
            if scoped { pickedURL.stopAccessingSecurityScopedResource() }
        }
        refreshImportedDescription()
        if imported > 0 {
            log("証明書のインポートが終わりました（\(imported)件）。署名・インストール・リフレッシュに使えます")
            await adoptImportedCertificateIfPossible()
        }
    }

    /// Returns the number of items stored. A .p12 that needs a
    /// password is queued and the password alert is shown instead.
    private func importOneFile(at url: URL, passwordHints: [String]) throws -> Int {
        switch url.pathExtension.lowercased() {
        case "p12", "pfx":
            let data = try Data(contentsOf: url)
            for password in passwordHints {
                if let cert = try? ALTCertificate(p12Data: data, password: password) {
                    try storeImportedCertificate(cert, originalName: url.lastPathComponent)
                    return 1
                }
            }
            pendingImportP12.append((data, url.lastPathComponent))
            importPassword = ""
            showImportPassword = true
            log("証明書のパスワード入力待ちです: \(url.lastPathComponent)")
            return 0
        case "mobileprovision":
            let data = try Data(contentsOf: url)
            guard let profile = ALTProvisioningProfile(data: data) else {
                throw AppNextSignError.message("プロファイルを読めませんでした")
            }
            let dest = importedDirectory.appendingPathComponent(
                "imported-\(profile.bundleIdentifier).mobileprovision")
            try data.write(to: dest, options: .atomic)
            log("プロファイルを取り込みました: \(profile.bundleIdentifier) / チーム \(profile.teamIdentifier) / 期限 \(Self.dateFormatter.string(from: profile.expirationDate))")
            return 1
        case "zip":
            let data = try Data(contentsOf: url)
            let entries = try Self.unzipEntries(data)
            var hints = [""]
            for entry in entries where entry.name.lowercased().hasSuffix(".txt") {
                if let text = String(data: entry.data, encoding: .utf8) {
                    let firstLine = text.components(separatedBy: .newlines).first ?? ""
                    let value = firstLine.contains(":")
                        ? String(firstLine.split(separator: ":", maxSplits: 1).last ?? "")
                            .trimmingCharacters(in: .whitespaces)
                        : firstLine.trimmingCharacters(in: .whitespaces)
                    if !value.isEmpty { hints.append(value) }
                }
            }
            var count = 0
            let tempDir = signDirectory.appendingPathComponent("import-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            for entry in entries {
                let name = (entry.name as NSString).lastPathComponent
                guard ["p12", "pfx", "mobileprovision"].contains(
                    (name as NSString).pathExtension.lowercased()) else { continue }
                let tempURL = tempDir.appendingPathComponent(name)
                try entry.data.write(to: tempURL)
                count += try importOneFile(at: tempURL, passwordHints: hints)
            }
            if count == 0 && pendingImportP12.isEmpty {
                throw AppNextSignError.message("zipの中に証明書（.p12）やプロファイルが見つかりませんでした")
            }
            return count
        default:
            throw AppNextSignError.message("対応していないファイルです（.p12 / .mobileprovision / .zip）")
        }
    }

    private func storeImportedCertificate(_ cert: ALTCertificate, originalName: String) throws {
        // Re-encrypt with an empty password so it can be reopened
        // after relaunch without asking again; keep a keychain copy
        // as well as the file in 証明書/Imported.
        let p12 = try cert.encryptedP12Data(password: "")
        let dest = importedDirectory.appendingPathComponent("imported-\(cert.serialNumber).p12")
        try p12.write(to: dest, options: .atomic)
        keychainWrite("importedCertP12", p12)
        keychainWrite("importedCertSerial", cert.serialNumber.data(using: .utf8))
        log("証明書を取り込みました: \(originalName) / シリアル \(cert.serialNumber)")
        // One tap: importing also places it for JIT-less mode.
        placeCertificateForJITLess(cert)
    }

    func submitImportPassword() {
        let password = importPassword
        showImportPassword = false
        importPassword = ""
        let pending = pendingImportP12
        pendingImportP12 = []
        Task { @MainActor in
            var imported = 0
            for item in pending {
                if let cert = try? ALTCertificate(p12Data: item.data, password: password) {
                    do {
                        try storeImportedCertificate(cert, originalName: item.name)
                        imported += 1
                    } catch {
                        log("インポート失敗（\(item.name)）: \(error.localizedDescription)")
                    }
                } else {
                    log("インポート失敗（\(item.name)）: パスワードが違うか、証明書を読めませんでした")
                }
            }
            refreshImportedDescription()
            if imported > 0 {
                log("証明書のインポートが終わりました（\(imported)件）。署名・インストール・リフレッシュに使えます")
                await adoptImportedCertificateIfPossible()
            }
        }
    }

    func cancelImportPassword() {
        showImportPassword = false
        importPassword = ""
        pendingImportP12 = []
        log("証明書のインポートをキャンセルしました")
    }

    /// If already signed in, adopt an imported certificate that the
    /// portal lists for the team so signing/refresh use it right away.
    private func adoptImportedCertificateIfPossible() async {
        guard let team, let session else {
            log("プロファイルが一致するアプリはそのまま署名できます。一致しないアプリはAppNextStoreでApple IDにログインすると、この証明書でプロファイルを取得して署名・リフレッシュできます")
            return
        }
        do {
            let portalCerts = try await fetchCertificates(team: team, session: session)
            if let match = allImportedCertificates().first(where: { candidate in
                portalCerts.contains(where: { $0.serialNumber == candidate.0.serialNumber })
            }) {
                certificate = match.0
                certificateDescription = "証明書: \(match.0.serialNumber)"
                try storeCertificate(match.0)
                log("インポートした証明書をこのチームの証明書として使います: \(match.0.serialNumber)")
            } else {
                log("インポートした証明書はこのチームのポータルにありませんでした。プロファイル同梱のパッケージならそのまま署名できます")
            }
        } catch {
            log("証明書の照合に失敗しました: \(error.localizedDescription)")
        }
    }

    /// Minimal ZIP reader (stored + deflate) for certificate
    /// packages; AltSign's unzipArchive is internal.
    private static func unzipEntries(_ data: Data) throws -> [(name: String, data: Data)] {
        func u16(_ offset: Int) -> Int {
            Int(data[offset]) | (Int(data[offset + 1]) << 8)
        }
        func u32(_ offset: Int) -> Int {
            Int(data[offset]) | (Int(data[offset + 1]) << 8)
                | (Int(data[offset + 2]) << 16) | (Int(data[offset + 3]) << 24)
        }
        var results: [(String, Data)] = []
        var offset = 0
        while offset + 30 <= data.count, u32(offset) == 0x04034b50 {
            let method = u16(offset + 8)
            let compressedSize = u32(offset + 18)
            let uncompressedSize = u32(offset + 22)
            let nameLength = u16(offset + 26)
            let extraLength = u16(offset + 28)
            let nameStart = offset + 30
            let dataStart = nameStart + nameLength + extraLength
            guard dataStart + compressedSize <= data.count,
                  let name = String(data: data[nameStart..<(nameStart + nameLength)],
                                    encoding: .utf8) else { break }
            let compressed = data[dataStart..<(dataStart + compressedSize)]
            if !name.hasSuffix("/"), !name.hasPrefix("__MACOSX") {
                switch method {
                case 0:
                    results.append((name, Data(compressed)))
                case 8:
                    var output = Data(count: uncompressedSize)
                    let decoded = output.withUnsafeMutableBytes { dst -> Int in
                        compressed.withUnsafeBytes { src -> Int in
                            compression_decode_buffer(
                                dst.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                uncompressedSize,
                                src.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                compressedSize, nil, COMPRESSION_ZLIB)
                        }
                    }
                    guard decoded == uncompressedSize else {
                        throw AppNextSignError.message("zipの展開に失敗しました")
                    }
                    results.append((name, output))
                default:
                    throw AppNextSignError.message("対応していないzip形式です")
                }
            }
            offset = dataStart + compressedSize
        }
        if results.isEmpty {
            throw AppNextSignError.message("zipを読めませんでした")
        }
        return results
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private func collectFiles(extensions: Set<String>) -> [URL] {
        var roots = [certificateDirectory, documentsURL]
        // Profiles kept by the certificate-folder import (SideStore
        // guest home and the real app-group container).
        roots.append(documentsURL.appendingPathComponent(
            "AppNextStore/AppGroup/group.com.SideStore.SideStore/ImportedCertificates",
            isDirectory: true))
        roots.append(documentsURL.appendingPathComponent(
            "SideStore/AppGroup/group.com.SideStore.SideStore/ImportedCertificates",
            isDirectory: true))
        if let groupURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.com.SideStore.SideStore") {
            roots.append(groupURL.appendingPathComponent(
                "ImportedCertificates", isDirectory: true))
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

    // MARK: - JIT-less certificate placement

    /// Place a certificate where the host's JIT-less mode reads it
    /// (LCUtils.certificateData / LCSharedUtils.certificatePassword,
    /// i.e. the real app-group defaults), so the JIT-less diagnose
    /// screen detects it and guest signing uses it.
    func placeCertificateForJITLess(_ cert: ALTCertificate) {
        guard let p12 = try? cert.encryptedP12Data(password: "") else { return }
        let defaults = LCUtils.appGroupUserDefault
        defaults.set(p12, forKey: "LCCertificateData")
        defaults.set("", forKey: "LCCertificatePassword")
        defaults.set(Date(), forKey: "LCCertificateUpdateDate")
        UserDefaults.standard.set("", forKey: "LCCertificatePassword")
        log("JITレスに配置しました: \(cert.serialNumber)")
        refreshJITLessDescription()
    }

    func placeCurrentCertificateForJITLess() {
        if let certificate {
            placeCertificateForJITLess(certificate)
        } else if let first = allImportedCertificates().first {
            placeCertificateForJITLess(first.0)
        } else {
            log("配置できる証明書がありません。先に証明書をインポートしてください")
            showCertImportPrompt = true
        }
    }

    func refreshJITLessDescription() {
        let dataFound = LCUtils.certificateData() != nil
        let passwordFound = LCSharedUtils.certificatePassword() != nil
        jitlessDescription = (dataFound && passwordFound)
            ? "JITレス証明書: 配置済み（診断で検出されます）"
            : "JITレス証明書: 未配置"
    }

    // MARK: - Pairing file import / export

    var pairingDirectory: URL {
        let dir = documentsURL.appendingPathComponent("ペアリングファイル", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func validPairingData(_ data: Data) -> Bool {
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) as? [String: Any] else { return false }
        return plist["UDID"] != nil || plist["private_key"] != nil
    }

    private func currentPairing() -> (data: Data, name: String)? {
        var best: (Data, String, Date)?
        if let files = try? FileManager.default.contentsOfDirectory(
            at: pairingDirectory, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for file in files where file.pathExtension.lowercased() == "plist" {
                guard let data = try? Data(contentsOf: file), validPairingData(data) else { continue }
                let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                if best == nil || date > best!.2 {
                    best = (data, file.lastPathComponent, date)
                }
            }
        }
        // The builtin store keeps its pairing file in its own
        // Documents (AppNextStore since 1.6.6; old folder as
        // fallback until migration has run).
        for folder in ["AppNextStore/Documents",
                       "SideStore/Documents"] {
        let guestDocs = documentsURL.appendingPathComponent(
            folder, isDirectory: true)
        for name in ["PairingFile_RemoteRP.plist",
                     "PairingFile_Lockdown.plist",
                     "ALTPairingFile.mobiledevicepairing"] {
            let file = guestDocs.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: file),
                  validPairingData(data) else { continue }
            let date = (try? file.resourceValues(
                forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            if best == nil || date > best!.2 {
                best = (data, name, date)
            }
        }
        }
        if let best { return (best.0, best.1) }
        // Migration fallback: the AltStore-era keychain slot.
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.rileytestut.AltStore.Local",
            kSecAttrAccount as String: "devicePairingFile",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
           let data = item as? Data, validPairingData(data) {
            return (data, "devicePairingFile")
        }
        return nil
    }

    func refreshPairingDescription() {
        _ = pairingDirectory
        _ = certificateDirectory
        if let current = currentPairing() {
            pairingDescription = "ペアリングファイル: あります（\(current.name)）"
        } else {
            pairingDescription = "ペアリングファイル: ありません。「ペアリングファイルを選んで配置」から置けます"
        }
    }

    func importPairingFile(at pickedURL: URL) {
        let scoped = pickedURL.startAccessingSecurityScopedResource()
        defer { if scoped { pickedURL.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: pickedURL)
            guard validPairingData(data) else {
                throw AppNextSignError.message("ペアリングファイルとして読めませんでした（UDID / private_key がありません）")
            }
            var name = pickedURL.lastPathComponent
            if (name as NSString).pathExtension.lowercased() != "plist" {
                name = (name as NSString).deletingPathExtension + ".plist"
            }
            let dest = pairingDirectory.appendingPathComponent(name)
            try data.write(to: dest, options: .atomic)
            // Pin it so the builtin store seeding uses exactly this
            // file, and write SideStore's own Documents copy right
            // away so both sides recognize it immediately.
            LCUtils.appGroupUserDefault.set(name, forKey: "ACPPairingFilePinnedName")
            if let plist = try? PropertyListSerialization.propertyList(
                    from: data, options: [], format: nil) as? [String: Any] {
                let guestName = plist["private_key"] != nil
                    ? "PairingFile_RemoteRP.plist"
                    : "PairingFile_Lockdown.plist"
                let guestDocs = documentsURL.appendingPathComponent(
                    "AppNextStore/Documents", isDirectory: true)
                try? FileManager.default.createDirectory(
                    at: guestDocs, withIntermediateDirectories: true)
                try? data.write(to: guestDocs.appendingPathComponent(guestName),
                                options: .atomic)
            }
            minimuxerStarted = false
            log("ペアリングファイルを配置しました: \(name)（本体・内蔵ストア共通）")
        } catch {
            invalidateSessionIfAuthFailure(error); log("失敗: \(Self.friendlyAuthError(error))")
        }
        refreshPairingDescription()
    }

    /// Write the current pairing file into the shared folder and
    /// return it for the share sheet (StikDebug-style export).
    func exportPairingFile() -> URL? {
        guard let current = currentPairing() else {
            log("取り出せるペアリングファイルがありません。先に配置するか、内蔵ストア／StikDebugでペアリングしてください")
            return nil
        }
        let dest = pairingDirectory.appendingPathComponent("AppNext-pairing.plist")
        do {
            try current.data.write(to: dest, options: .atomic)
            log("ペアリングファイルを取り出しました: ペアリングファイル/AppNext-pairing.plist")
            refreshPairingDescription()
            return dest
        } catch {
            invalidateSessionIfAuthFailure(error); log("失敗: \(Self.friendlyAuthError(error))")
            return nil
        }
    }

    // MARK: - minimuxer (device install)

    private func pairingFileContents() throws -> String {
        let dirs = [
            documentsURL.appendingPathComponent("ペアリングファイル", isDirectory: true),
            documentsURL.appendingPathComponent("AppNextStore/Documents", isDirectory: true),
            documentsURL.appendingPathComponent("SideStore/Documents", isDirectory: true),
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

    /// forceRoute: "直接接続" / "AppNextVPN" を指定すると
    /// その経路で接続し直す（ProfileInstall再試行用）。
    private func ensureMinimuxer(forceRoute: String? = nil) async throws {
        if minimuxerStarted {
            if let forceRoute, forceRoute != minimuxerRoute {
                try? await Minimuxer.shared.core.stop()
                minimuxerStarted = false
                minimuxerRoute = nil
            } else {
                let ready = await Minimuxer.shared.core.isReady(withNetworkCheck: false)
                if case .success(true) = ready { return }
            }
        }
        let pairing = try pairingFileContents()

        // VPN不要モード（直接接続）: with no tunnel up and
        // Wi-Fi/hotspot present, point minimuxer at the
        // host relay (127.0.0.1 -> device RemotePairing
        // over the direct socket) in remote-server mode.
        // A live tunnel keeps the proven VPN path below.
        if forceRoute != "AppNextVPN",
           AppNextJITCoordinator.tunnelInterfaces().isEmpty {
            let relayPort = await Task.detached(
                priority: .userInitiated) {
                AppNextDirect.shared.ensureRelay()
            }.value
            if let relayPort {
                do {
                    Minimuxer.shared.set(MinimuxerParams(
                        backend: .idevice,
                        remotePairingPort: relayPort))
                    await Minimuxer.shared.core
                        .bindConnectionConfig(
                            ConnectionConfigBinding(
                                setTunnelIfaceIp: { _ in },
                                setTunnelPeerIp: { _ in },
                                setTunnelPeerSubnetMask: { _ in },
                                setTunnelPeerReachable: { _ in },
                                setTunnelIfaceSubnetMask: { _ in },
                                getRemoteServerIp: { "127.0.0.1" },
                                setRemoteReachable: { _ in },
                                getOverrideTunnelPeerIp: { "" },
                                setOverrideTunnelPeerReachable: { _ in },
                                getConnectionMode: { .remoteServer },
                                resolveServicePort: { servicePort in
                                    ServicePort(
                                        protocolType:
                                            servicePort.protocolType,
                                        port: relayPort)
                                }))
                    try await Minimuxer.shared.core.start(
                        pairingFile: pairing,
                        mountPath: documentsURL.path)
                    minimuxerStarted = true
                    minimuxerRoute = "直接接続"
                    let ready = await Minimuxer.shared.core
                        .isReady(withNetworkCheck: false)
                    if case .success(true) = ready {
                        log("端末接続OK（VPN不要モード・直接接続、"
                            + "中継127.0.0.1:\(relayPort)）")
                        return
                    }
                    log("VPN不要モードで端末接続できませんでした。"
                        + "AppNextVPN経路へ切り替えます")
                    try? await Minimuxer.shared.core.stop()
                    minimuxerStarted = false
                    minimuxerRoute = nil
                    if forceRoute == "直接接続" {
                        throw AppNextSignError.message(
                            "直接接続で端末に接続できませんでした。Wi-Fiかテザリングに接続してください")
                    }
                } catch {
                    log("VPN不要モード開始失敗: "
                        + "\(error.localizedDescription)。"
                        + "AppNextVPN経路へ切り替えます")
                    try? await Minimuxer.shared.core.stop()
                    minimuxerStarted = false
                    minimuxerRoute = nil
                    if forceRoute == "直接接続" { throw error }
                }
            } else if forceRoute == "直接接続" {
                throw AppNextSignError.message(
                    "直接接続できませんでした。Wi-Fiかテザリングに接続してください")
            }
        } else if forceRoute == "直接接続" {
            throw AppNextSignError.message(
                "VPNトンネルが上がっているため直接接続は使えません")
        }

        // AppNextVPN (WireGuard loopback) answering server, so
        // install/refresh also works without LocalDevVPN.
        AppNextJITCoordinator.shared.startAppNextVPNServerIfNeeded()
        Minimuxer.shared.set(MinimuxerParams(
            backend: .idevice, remotePairingPort: 49152))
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
        minimuxerRoute = "AppNextVPN"
        let ready = await Minimuxer.shared.core.isReady(withNetworkCheck: false)
        switch ready {
        case .success(true):
            log("端末接続OK（AppNextVPN／LocalDevVPN）")
        case .success(false), .failure:
            throw AppNextSignError.message("端末に接続できません。Wi-Fiに接続してVPN不要モードを使うか、WireGuardでAppNextVPNをオンにするかLocalDevVPNをオンにしてください")
        }
    }

    private func deviceUDID() async throws -> String {
        try await ensureMinimuxer()
        return try await Minimuxer.shared.core.fetchUDID()
    }

    // MARK: - Progress

    func setProgress(_ value: Double, _ label: String) {
        progress = min(max(value, 0), 1)
        progressLabel = label
    }

    // MARK: - Source (store) apps

    private let sourceURL = "https://appnext-mods-source.by-youhei.workers.dev/apps.json"

    func loadSourceApps() async {
        guard let url = URL(string: sourceURL) else { return }
        do {
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let (data, _) = try await URLSession.shared.data(for: request)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let apps = root["apps"] as? [[String: Any]] else {
                throw AppNextSignError.message("ソースを読めませんでした")
            }
            var seen = Set<String>()
            var results: [AppNextSourceApp] = []
            for app in apps {
                guard let name = app["name"] as? String,
                      let bundleID = app["bundleIdentifier"] as? String,
                      let download = app["downloadURL"] as? String,
                      let downloadURL = URL(string: download),
                      !seen.contains(download) else { continue }
                seen.insert(download)
                results.append(AppNextSourceApp(
                    name: name, bundleID: bundleID,
                    version: app["version"] as? String ?? "",
                    downloadURL: downloadURL,
                    subtitle: app["subtitle"] as? String ?? ""))
            }
            sourceApps = results
            sourceDescription = ""
        } catch {
            sourceDescription = "ソースの取得に失敗しました: \(error.localizedDescription)"
        }
    }

    func installFromSource(_ app: AppNextSourceApp) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            setProgress(0.05, "ダウンロード中: \(app.name)")
            log("ダウンロード中: \(app.name) \(app.version)")
            let (tempURL, _) = try await URLSession.shared.download(from: app.downloadURL)
            let cachedName = "\(app.name)-\(app.version).ipa"
            let cachedURL = cacheDirectory.appendingPathComponent(cachedName)
            try? FileManager.default.removeItem(at: cachedURL)
            try FileManager.default.moveItem(at: tempURL, to: cachedURL)
            setProgress(0.15, "ダウンロード完了")
            try await signAndInstall(originalIPA: cachedURL, cachedName: cachedName)
        } catch {
            setProgress(0, "")
            invalidateSessionIfAuthFailure(error); log("失敗: \(Self.friendlyAuthError(error))")
            promptCertImportIfNeeded(error)
        }
    }

    private func promptCertImportIfNeeded(_ error: Error) {
        let text = error.localizedDescription
        if text.contains("証明書がありません") || text.contains("インポートしてください")
            || text.contains("一致するプロファイルがありません") {
            showCertImportPrompt = true
        }
    }

    // MARK: - Sign + install

    private var lastInstallPick: (name: String, at: Date)?

    func installIPA(at pickedURL: URL) async {
        guard !busy else { return }
        // The file picker can deliver the same pick twice; ignore a
        // repeat of the same file within a few seconds.
        if let last = lastInstallPick, last.name == pickedURL.lastPathComponent,
           Date().timeIntervalSince(last.at) < 3 {
            return
        }
        lastInstallPick = (pickedURL.lastPathComponent, Date())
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
            setProgress(0, "")
            invalidateSessionIfAuthFailure(error); log("失敗: \(Self.friendlyAuthError(error))")
            promptCertImportIfNeeded(error)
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
            setProgress(0.05, "リフレッシュ中: \(app.name)")
            try await signAndInstall(originalIPA: cachedURL, cachedName: app.cachedIPAFileName)
        } catch {
            setProgress(0, "")
            invalidateSessionIfAuthFailure(error); log("失敗: \(Self.friendlyAuthError(error))")
            promptCertImportIfNeeded(error)
        }
    }

    func refreshAll() async {
        for app in managedApps {
            await refresh(app)
        }
        log("すべて更新が終わりました")
    }

    // MARK: - ProfileInstall repair (1.6.2)
    //
    // The builtin store refresh fails with
    //   ProfileInstall: Failed to install profile, error:
    //   (UnexpectedResponse("install Status is not an unsigned
    //   integer"))
    // That string comes from the idevice misagent client: the
    // device answered with a *negative* Status integer, i.e.
    // misagent rejected the provisioning profile itself (the
    // parser only accepts unsigned). Upstream reports of the
    // same error (SideStore #1739/#1774, Impactor #311) are
    // fixed by signing out and back in, which drops the cached
    // profile/certificate and fetches fresh ones. This repair
    // does the equivalent from the host without a sign-out:
    // fetch a fresh profile for every registered App ID from
    // the portal and install it (remove + retry on rejection,
    // route switch direct <-> AppNextVPN, and as a last resort
    // create a new certificate -- never revoke -- seed it to
    // the store, and retry). The store's own refresh then has
    // fresh profiles to work with, and the expiry extends as
    // soon as a profile lands.

    static func isProfileInstallError(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("profileinstall")
            || lower.contains(
                "install status is not an unsigned integer")
            || lower.contains("unexpectedresponse")
    }

    /// UUID inside a .mobileprovision (CMS-wrapped plist), read
    /// from the raw bytes so no AltSign API shape is assumed.
    private func profileUUID(from data: Data) -> String? {
        guard let text = String(data: data, encoding: .isoLatin1),
              let keyRange = text.range(of: "<key>UUID</key>")
        else { return nil }
        let rest = text[keyRange.upperBound...]
        guard let open = rest.range(of: "<string>"),
              let close = rest.range(of: "</string>",
                                     range: open.upperBound..<rest.endIndex)
        else { return nil }
        let uuid = String(rest[open.upperBound..<close.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return uuid.isEmpty ? nil : uuid
    }

    /// Install one profile; on rejection remove the same-UUID
    /// profile first and retry once (stale duplicate profile is
    /// one of the rejection causes). Returns true on success.
    private func installProfileWithRepair(
        _ profile: ALTProvisioningProfile, label: String
    ) async -> Bool {
        let route = minimuxerRoute ?? "不明"
        do {
            try await Minimuxer.shared.core
                .installProvisioningProfile(profile: profile.data)
            log("プロファイル配置OK: \(label)（\(route)）期限 "
                + Self.dateFormatter.string(
                    from: profile.expirationDate))
            return true
        } catch {
            let text = error.localizedDescription
            log("プロファイル配置失敗: \(label)（\(route)）: \(text)")
            guard Self.isProfileInstallError(text),
                  let uuid = profileUUID(from: profile.data)
            else { return false }
            log("古いプロファイルを削除して再配置します: \(label)")
            try? await Minimuxer.shared.core
                .removeProvisioningProfile(id: uuid)
            do {
                try await Minimuxer.shared.core
                    .installProvisioningProfile(profile: profile.data)
                log("プロファイル再配置OK: \(label)（\(route)）期限 "
                    + Self.dateFormatter.string(
                        from: profile.expirationDate))
                return true
            } catch {
                log("プロファイル再配置も失敗: \(label): "
                    + error.localizedDescription)
                return false
            }
        }
    }

    private func fetchAllAppIDs(team: ALTTeam,
                                session: ALTAppleAPISession)
        async throws -> [ALTAppID] {
        try await withCheckedThrowingContinuation { continuation in
            ALTAppleAPI.shared.fetchAppIDs(for: team, session: session) {
                appIDs, error in
                if let appIDs {
                    continuation.resume(returning: appIDs)
                } else {
                    continuation.resume(throwing: error
                        ?? AppNextSignError.message(
                            "App ID一覧の取得に失敗しました"))
                }
            }
        }
    }

    func repairRefreshProfiles() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            setProgress(0.05, "リフレッシュ修復中")
            log("リフレッシュ修復を開始します（ProfileInstall対策）")
            syncSideStoreCertificate()
            try await ensureSideStoreSession()
            guard let team, let session else {
                throw AppNextSignError.message(
                    "AppNextStoreでApple IDにログインしてください")
            }
            // Same as a fresh sign-in for the certificate: reuse
            // it while the portal lists it, create one only when
            // it is gone. Nothing is revoked.
            try await ensureCertificate()
            try await ensureDeviceRegistered(team: team,
                                             session: session)
            let appIDs = try await fetchAllAppIDs(team: team,
                                                  session: session)
            log("登録済みApp ID \(appIDs.count)件のプロファイルを"
                + "新しく取得して配置します")
            guard !appIDs.isEmpty else {
                throw AppNextSignError.message(
                    "登録済みApp IDがありません")
            }

            var failed: [ALTAppID] = []
            try await ensureMinimuxer()
            for (index, appID) in appIDs.enumerated() {
                setProgress(0.1 + 0.6 * Double(index)
                                / Double(appIDs.count),
                            "プロファイル配置中: "
                                + appID.bundleIdentifier)
                let profile = try await fetchProfile(
                    appID: appID, team: team, session: session)
                if !(await installProfileWithRepair(
                        profile, label: appID.bundleIdentifier)) {
                    failed.append(appID)
                }
            }

            if !failed.isEmpty {
                // Switch route (direct <-> AppNextVPN) and retry
                // only the ones that were rejected.
                let route = minimuxerRoute ?? "不明"
                let other = route == "直接接続"
                    ? "AppNextVPN" : "直接接続"
                log("経路を切り替えて再試行します（\(other)）")
                try? await Minimuxer.shared.core.stop()
                minimuxerStarted = false
                minimuxerRoute = nil
                do {
                    try await ensureMinimuxer(forceRoute: other)
                    var stillFailed: [ALTAppID] = []
                    for appID in failed {
                        let profile = try await fetchProfile(
                            appID: appID, team: team, session: session)
                        if !(await installProfileWithRepair(
                                profile,
                                label: appID.bundleIdentifier)) {
                            stillFailed.append(appID)
                        }
                    }
                    failed = stillFailed
                } catch {
                    log("経路切替に失敗しました: "
                        + error.localizedDescription)
                }
            }

            if !failed.isEmpty {
                // Last resort, mirroring the upstream sign-out /
                // sign-in fix: create a new certificate (never
                // revoke the old one), seed it to the store, and
                // retry with profiles fetched after that.
                log("証明書を作り直して再試行します"
                    + "（古い証明書は失効しません）")
                do {
                    let created = try await addCertificate(
                        team: team, session: session)
                    let completed = try await completeCertificateData(
                        created, team: team, session: session)
                    try storeCertificate(completed)
                    var stillFailed: [ALTAppID] = []
                    for appID in failed {
                        let profile = try await fetchProfile(
                            appID: appID, team: team, session: session)
                        if !(await installProfileWithRepair(
                                profile,
                                label: appID.bundleIdentifier)) {
                            stillFailed.append(appID)
                        }
                    }
                    failed = stillFailed
                } catch {
                    log("証明書の作り直しに失敗しました: "
                        + error.localizedDescription)
                }
            }

            setProgress(1.0, "リフレッシュ修復完了")
            if failed.isEmpty {
                log("リフレッシュ修復完了: 全\(appIDs.count)件の"
                    + "プロファイルを配置しました。"
                    + "AppNextStoreのマイアプリで有効期限が"
                    + "延びているか確認してください")
            } else {
                log("リフレッシュ修復: \(appIDs.count - failed.count)"
                    + "/\(appIDs.count)件配置、"
                    + "\(failed.count)件失敗（"
                    + failed.map(\.bundleIdentifier)
                        .joined(separator: ", ")
                    + "）。直らない場合はAppNextStoreで一度"
                    + "サインアウトして、もう一度ログインして"
                    + "からすべて更新を試してください")
            }
        } catch {
            setProgress(0, "")
            invalidateSessionIfAuthFailure(error)
            log("リフレッシュ修復に失敗: "
                + Self.friendlyAuthError(error))
            promptCertImportIfNeeded(error)
        }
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
        setProgress(0.2, "IPAを確認中")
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
                                       profileExpiration: pair.profile.expirationDate,
                                       profiles: profiles)
            return
        }

        // 2) Apple ID signing via the SideStore login: sync the
        //    certificate SideStore extracted and rebuild the portal
        //    session from its stored credentials.
        syncSideStoreCertificate()
        // Always re-check: ensureSideStoreSession reuses the cache
        // only while the stored token is unchanged, so a fresh
        // AppNextStore sign-in replaces an expired session.
        try await ensureSideStoreSession()
        if certificate == nil {
            await adoptImportedCertificateIfPossible()
        }
        guard let team, let session, let certificate else {
            if !allImportedCertificates().isEmpty {
                throw AppNextSignError.message("インポートした証明書はありますが、このアプリに一致するプロファイルがありません。AppNextStoreでApple IDにログインすると、その証明書でプロファイルを取得して署名・リフレッシュできます")
            }
            throw AppNextSignError.message("署名できる証明書がありません。AppNextStoreでApple IDにログインするか、既存の証明書をインポートしてください")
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
                                   profileExpiration: mainProfile?.expirationDate,
                                   profiles: profiles)
    }

    private func warnIfGroupMismatch(profile: ALTProvisioningProfile, bundleID: String) {
        // Surface the historic black-screen risk factors in the log:
        // application-identifier / team / app groups must line up.
        log("署名整合性: プロファイル=\(profile.bundleIdentifier) チーム=\(profile.teamIdentifier) 対象=\(bundleID)")
        log("エンタイトルメント: \(profile.entitlements)")
        if bundleID == "com.kdt.livecontainer" {
            log("AppNext本体のリフレッシュ: アプリグループに group.com.AppNextStore.AppNextStore が無いとAppNextStoreのデータが見えなくなる場合があります")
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
        setProgress(0.45, "署名中")
        log("署名中…")
        // Signing entitlements come from the provisioning profile
        // (AltSigner keeps get-task-allow from the profile), so a
        // development profile (free Apple ID included) carries it
        // and an imported distribution profile does not. Surface
        // that before signing instead of failing later at JIT time.
        for profile in profiles {
            let value = profile.entitlements.first {
                $0.key.description == "get-task-allow"
            }?.value as? Bool
            if value == true {
                log("get-task-allow: あり（\(profile.bundleIdentifier)）")
            } else {
                log("注意: get-task-allow がありません"
                    + "（\(profile.bundleIdentifier)）。"
                    + "この署名では内蔵JITを付けられません。"
                    + "Apple IDログイン状態でリフレッシュ／"
                    + "再インストールすると開発プロファイルで付きます")
            }
        }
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
                                  profileExpiration: Date?,
                                  profiles: [ALTProvisioningProfile] = [])
        async throws {
        setProgress(0.65, "インストール用に梱包中")
        let signedIPA = try FileManager.default.zipAppBundle(at: info.appURL)
        let bytes = try Data(contentsOf: signedIPA, options: .mappedIfSafe)
        // 1.6.1: ProfileInstall系エラー（プロファイル配置の
        // 応答パース失敗）は、同経路で1回、次に経路を切り替えて
        // （直接接続⇔AppNextVPN）再試行する。
        var attempt = 0
        var forceRoute: String? = nil
        while true {
            attempt += 1
            do {
                try await ensureMinimuxer(forceRoute: forceRoute)
                let route = minimuxerRoute ?? "不明"
                // 1.6.2: install the fresh profiles first (with
                // remove + retry on rejection) so a stale
                // duplicate profile cannot fail installIpa with
                // ProfileInstall. Failure here is logged and the
                // install still proceeds; installd embeds the
                // profile from the IPA either way.
                if attempt == 1 {
                    for profile in profiles {
                        _ = await installProfileWithRepair(
                            profile, label: profile.bundleIdentifier)
                    }
                }
                setProgress(0.8, "端末へ送信中（\(route)）")
                log("端末へ送信中…（\(route)）")
                try await Minimuxer.shared.core.sendIpaAfc(
                    bundleId: installedBundleID, ipaBytes: bytes)
                setProgress(0.92, "インストール中")
                log("インストール中…（\(route)）")
                try await Minimuxer.shared.core.installIpa(
                    bundleId: installedBundleID)
                break
            } catch {
                let route = minimuxerRoute ?? forceRoute ?? "不明"
                let text = error.localizedDescription
                log("インストール失敗（\(route)・\(attempt)回目）: \(text)")
                let isProfileInstall =
                    Self.isProfileInstallError(text)
                guard isProfileInstall, attempt < 3 else {
                    if isProfileInstall {
                        throw AppNextSignError.message(
                            "プロファイルの配置で失敗しました（ProfileInstall）。下の「リフレッシュ修復」を実行するか、AppNextStoreで一度サインアウトして、もう一度ログインしてから試してください（原文: \(text)）")
                    }
                    throw error
                }
                try? await Minimuxer.shared.core.stop()
                minimuxerStarted = false
                minimuxerRoute = nil
                if attempt == 1 {
                    // まず同経路でもう1回。
                    forceRoute = route == "不明" ? nil : route
                    log("同じ経路（\(route)）で再試行します")
                } else {
                    forceRoute = route == "直接接続"
                        ? "AppNextVPN" : "直接接続"
                    log("経路を切り替えて再試行します（\(forceRoute!)）")
                }
            }
        }
        setProgress(1.0, "インストール完了")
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
