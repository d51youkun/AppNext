//
//  AppNextJIT.swift
//  Built-in StikJIT (one-tap JIT) host side.
//
//  The helper is the existing LiveProcess app extension with
//  StikJIT.xcframework weak-linked into it (see
//  appnext/jithelper/AppNextJITHelper.swift); no new appex and no
//  new App ID. This file is copied into LiveContainerSwiftUI by
//  transform.py's hostsign step like the other hostsign sources.
//
//  Two transports, chosen at launch time, because LiveProcess has
//  two entry paths (see appnext/jit/README.md for the full design):
//
//  1. Classic: NSExtension beginRequest with the request in
//     inputItems userInfo; the helper reports progress/result back
//     over an anonymous NSXPCListener endpoint passed in userInfo
//     (same pattern as the builtin store's RefreshServer).
//  2. LivePlugIn envelope: if this host process already runs the
//     LivePlugIn bootstrap server (a guest extension was launched
//     from it), LiveProcess's NSExtensionMain diverts every new
//     instance into LivePlugInMain and classic userInfo would never
//     be delivered. In that case the request rides the existing
//     LivePlugIn launch-configuration XPC instead, and events come
//     back as LCLivePlugInCommandJITEvent messages.
//
//  We never start the LivePlugIn server ourselves: once registered
//  in the host UI process it would divert later classic LiveProcess
//  launches (multitask guests, builtin-store refresh) into the
//  guest-extension path and hang them.
//
//  Target process: the host itself (getpid) for in-process guests,
//  or the multitask guest's LiveProcess PID. Guest apps running
//  in-process inherit the debugger attachment.
//
//  TXM timing (2026-12-13 device video): on TXM hardware the
//  universal script only completes when the *guest's* JIT allocator
//  answers the brk #0xf00d protocol (prepare-region calls, then the
//  detach call). Running the script standalone against the idle
//  host therefore never finishes: no allocator ever calls in, the
//  debug connection eventually drops ("send_command:
//  NotConnected"), and the script spins on signal handling with
//  null registers. The standalone button below only attaches and
//  waits; the real completion path is the guest launch flow
//  (JITEnablerType.AppNextBuiltIn in askForJIT / jitLaunch(withPID:)),
//  which starts this helper right before the guest starts, with
//  the guest's own JIT launch script when one is configured
//  (scriptBase64), exactly like the StikDebug flow it replaces.
//  CS_DEBUGGED also stays set for the process lifetime once a
//  debugger has attached, so it alone never proves the script
//  completed; statusText keeps those states apart.
//

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import Minimuxer
#if canImport(Darwin)
import Darwin
#endif

@_silgen_name("csops")
private func appNextCSOps(_ pid: pid_t, _ ops: UInt32,
                          _ addr: UnsafeMutableRawPointer?,
                          _ size: Int) -> Int32

enum AppNextJITCommand: String {
    case prepare
    case enable
    case reset
}

@MainActor
final class AppNextJITCoordinator: NSObject, ObservableObject {
    static let shared = AppNextJITCoordinator()

    @Published var running = false
    @Published var stageText = ""
    @Published var fraction: Double?
    @Published var logLines: [String] = []
    @Published var resultText = ""
    /// Persisted so the user's choice sticks; default off (TXM
    /// detection on). Force only bypasses TXM detection; on a TXM
    /// device the script runs either way, and forcing it on a
    /// non-TXM device would run a script nobody answers.
    @Published var forceScript: Bool =
        UserDefaults.standard.bool(forKey: "AppNextJITForceScript") {
        didSet {
            UserDefaults.standard.set(forceScript,
                                      forKey: "AppNextJITForceScript")
        }
    }
    /// Last enable failure, kept so the status line can say
    /// "failed, retryable" instead of contradicting the warning
    /// with a stale CS_DEBUGGED-based "JIT有効" (2026-12-13 video).
    @Published var lastFailure = ""
    /// 直近のJIT試行結果（成功／失敗理由／時間切れ）。設定画面に
    /// 表示し、アプリグループのログファイルにも残す
    /// （2026-12-17: 失敗理由が見えず切り分けできなかった）。
    @Published var diagnosticText = ""
    /// What the running enable is for: standalone attach, an
    /// in-process guest launch, or a multitask guest PID.
    private var enablePurpose = ""
    @Published var preflightText = ""
    @Published var vpnProbeText = ""
    /// AppNextVPN (WireGuard loopback) server state, shown in
    /// the JIT section. The server is minimuxer's EMProxy,
    /// already linked into the host for signing/installing.
    @Published var vpnServerText = ""
    private var vpnServerAttempted = false
    private var vpnServerRunning = false
    /// Live CS_DEBUGGED state, refreshed by polling. The view must
    /// read this published value, not the static check directly:
    /// a static read never re-renders, so the status stayed
    /// 「JIT未接続」 while the debugger was attached (1.3.8 video).
    @Published var debugged = false
    /// Latched once enable succeeds in this process. CS_DEBUGGED
    /// can flicker as the helper detaches after the script runs;
    /// the session stays JIT-enabled, so the display must not
    /// fall back to 未接続.
    @Published var sessionEnabled = false
    /// 「1度有効化したら次から自動に」(2026-12-12 user direction).
    /// Persisted after the first successful manual enable; the
    /// toggle in the JIT section can turn it back off.
    @Published var autoEnable: Bool =
        UserDefaults.standard.bool(forKey: "AppNextJITAutoEnable")
            || LCUtils.appGroupUserDefault.bool(
                forKey: "AppNextJITAutoEnable") {
        didSet {
            // Shared through the app group so enabling once in
            // AppNext2 also arms automatic JIT in the primary
            // container (and the other way round).
            UserDefaults.standard.set(autoEnable,
                                      forKey: "AppNextJITAutoEnable")
            LCUtils.appGroupUserDefault.set(
                autoEnable, forKey: "AppNextJITAutoEnable")
            LCUtils.appGroupUserDefault.set(
                autoEnable, forKey: "AppNextJITAutoGuestLaunch")
        }
    }

    /// AppNext2 container (the one carrying built-in StikDebug).
    nonisolated static var isAppNext2Container: Bool {
        let scheme = LCUtils.appUrlScheme()?.lowercased()
        return scheme == "appnext2" || scheme == "livecontainer2"
    }

    /// Legacy global flag, kept for compatibility only. It no
    /// longer decides guest launches: since 1.5.7 only guests
    /// whose per-app 「JITで起動」 is ON (isJITNeeded) launch
    /// with JIT, and a freshly installed guest with the option
    /// untouched launches normally with no JIT menu
    /// (2026-12-19). Explicit OFF (AppNextJITExplicitOff)
    /// still wins over everything in LCAppModel.runApp.
    nonisolated static var autoGuestJITEnabled: Bool {
        LCUtils.appGroupUserDefault.bool(
            forKey: "AppNextJITAutoGuestLaunch")
            || LCUtils.appGroupUserDefault.bool(
                forKey: "AppNextJITAutoEnable")
    }
    private var probing = false
    private var lastProbeAt = Date.distantPast
    private var currentCommand: AppNextJITCommand?
    private var autoAttempted = false
    private var statusTimer: Timer?

    // MARK: - Settings-menu target / script assignment
    // StikDebug (AGPL-3.0) is not copied; this is an original
    // settings UI over the existing StikJIT (MPL-2.0) helper.
    // No guest-app embedding and no launch-path change: targets
    // other than this host are handed to that container's own
    // StikDebug (AppNext2) or to the Mac companion, so the host
    // never self-attaches through a second UI process.
    @Published var selectedTarget: String =
        UserDefaults.standard.string(forKey: "AppNextJITTarget")
            ?? "host" {
        didSet { UserDefaults.standard.set(
            selectedTarget, forKey: "AppNextJITTarget") }
    }
    @Published var selectedGuest: String =
        UserDefaults.standard.string(forKey: "AppNextJITGuest") ?? "" {
        didSet { UserDefaults.standard.set(
            selectedGuest, forKey: "AppNextJITGuest") }
    }
    @Published var scriptChoice: String =
        UserDefaults.standard.string(forKey: "AppNextJITScript")
            ?? "universal" {
        didSet { UserDefaults.standard.set(
            scriptChoice, forKey: "AppNextJITScript") }
    }
    @Published var customScriptName: String =
        UserDefaults.standard.string(
            forKey: "AppNextJITCustomScriptName") ?? ""

    struct GuestApp: Identifiable, Hashable {
        var id: String { bundleID }
        let name: String
        let bundleID: String
    }

    static func guestApps() -> [GuestApp] {
        let fm = FileManager.default
        let documents = fm.urls(for: .documentDirectory,
                                in: .userDomainMask)[0]
        var roots = [documents.appendingPathComponent("Applications")]
        if let shared = fm.containerURL(
            forSecurityApplicationGroupIdentifier:
                "group.com.SideStore.SideStore") {
            roots.append(shared.appendingPathComponent(
                "LiveContainer/Applications"))
        }
        var seen = Set<String>()
        var apps: [GuestApp] = []
        for root in roots {
            let entries = (try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil)) ?? []
            for entry in entries where entry.pathExtension == "app" {
                let plistURL = entry.appendingPathComponent("Info.plist")
                guard let data = try? Data(contentsOf: plistURL),
                      let plist = try? PropertyListSerialization
                          .propertyList(from: data, options: [],
                                        format: nil) as? [String: Any],
                      let bundleID = plist["CFBundleIdentifier"]
                          as? String,
                      !seen.contains(bundleID) else { continue }
                seen.insert(bundleID)
                let name = (plist["CFBundleDisplayName"] as? String)
                    ?? (plist["CFBundleName"] as? String)
                    ?? entry.deletingPathExtension().lastPathComponent
                apps.append(GuestApp(name: name, bundleID: bundleID))
            }
        }
        return apps.sorted { $0.name < $1.name }
    }

    /// Per-guest script assignment (app name -> choice), applied
    /// automatically at guest launch when the guest itself has
    /// no JIT launch script configured.
    func assignScriptToSelectedGuest() {
        guard !selectedGuest.isEmpty else { return }
        var map = LCUtils.appGroupUserDefault.dictionary(
            forKey: "AppNextJITScriptMap") as? [String: String] ?? [:]
        map[selectedGuest] = scriptChoice
        LCUtils.appGroupUserDefault.set(
            map, forKey: "AppNextJITScriptMap")
        UserDefaults.standard.set(map, forKey: "AppNextJITScriptMap")
        resultText = "「\(selectedGuest)」にスクリプト「"
            + (scriptChoice == "custom"
               ? (customScriptName.isEmpty ? "カスタム" : customScriptName)
               : "universal")
            + "」を割り当てました。次回ゲスト起動時に自動適用します。"
    }

    func resolvedScriptBase64(appName: String?) -> String? {
        let map = LCUtils.appGroupUserDefault.dictionary(
            forKey: "AppNextJITScriptMap") as? [String: String]
            ?? UserDefaults.standard.dictionary(
                forKey: "AppNextJITScriptMap") as? [String: String]
            ?? [:]
        let choice = appName.flatMap { map[$0] } ?? scriptChoice
        guard choice == "custom" else { return nil }
        return LCUtils.appGroupUserDefault.string(
            forKey: "AppNextJITCustomScriptBase64")
            ?? UserDefaults.standard.string(
                forKey: "AppNextJITCustomScriptBase64")
    }

    func installCustomScript(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), !data.isEmpty,
              data.count < 2_000_000 else {
            resultText = "スクリプトを読み込めませんでした（2MB未満の.jsを選んでください）"
            return
        }
        UserDefaults.standard.set(
            data.base64EncodedString(),
            forKey: "AppNextJITCustomScriptBase64")
        LCUtils.appGroupUserDefault.set(
            data.base64EncodedString(),
            forKey: "AppNextJITCustomScriptBase64")
        customScriptName = url.lastPathComponent
        UserDefaults.standard.set(
            customScriptName, forKey: "AppNextJITCustomScriptName")
        scriptChoice = "custom"
        resultText = "カスタムスクリプト「\(customScriptName)」を取り込みました。"
    }

    func installPairingFile(from url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil)
                  as? [String: Any],
              plist["private_key"] != nil else {
            resultText = "RemotePairing形式のペアリングファイルではありません。"
                + "a-Shellの appnext-pair で生成した "
                + "PairingFile_RemoteRP.plist を選んでください。"
            return
        }
        let fm = FileManager.default
        let documents = fm.urls(for: .documentDirectory,
                                in: .userDomainMask)[0]
        var destinations = [documents.appendingPathComponent(
            "ペアリングファイル/PairingFile_RemoteRP.plist")]
        if let shared = fm.containerURL(
            forSecurityApplicationGroupIdentifier:
                "group.com.SideStore.SideStore") {
            destinations.append(shared.appendingPathComponent(
                "PairingFile_RemoteRP.plist"))
        }
        var placed = 0
        for dest in destinations {
            try? fm.createDirectory(
                at: dest.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            if (try? data.write(to: dest, options: .atomic)) != nil {
                placed += 1
            }
        }
        refreshPreflight()
        resultText = placed > 0
            ? "ペアリングファイルを配置しました。"
            : "ペアリングファイルの配置に失敗しました。"
    }

    func openContainer(_ scheme: String, label: String) {
        guard let url = URL(string: scheme + "://") else { return }
        UIApplication.shared.open(url) { [weak self] ok in
            Task { @MainActor in
                self?.resultText = ok
                    ? "\(label)を開きました。左上のStikDebugから"
                      + "AppNextを選んでJITを有効化してください。"
                    : "\(label)が見つかりません。「複数のAppNext」から"
                      + "生成・インストールしてください。"
            }
        }
    }

    var statusText: String {
        // CS_DEBUGGED remains set after any past attach, so it must
        // not be presented as "JIT有効" on its own: only a script
        // that actually ran to completion (sessionEnabled) proves
        // TXM region preparation happened in this process.
        if running {
            return debugged
                ? "JITデバッガ接続中（ゲストアプリの起動待ち）"
                : "JIT有効化中…"
        }
        if sessionEnabled {
            return "✅ JIT有効（スクリプト完了）"
        }
        if !lastFailure.isEmpty {
            return "⚠️ JIT取得に失敗（再試行できます）"
        }
        if debugged {
            return "デバッガ接続履歴あり（ゲスト起動時に再取得します）"
        }
        return "JIT未接続"
    }

    /// Place the bundled universal.js where the user / StikDebug
    /// can see it, without any manual script selection or file
    /// placement (「スプリクトも自動で配置」). The helper itself
    /// already defaults to the bundled universal script; this
    /// keeps a visible, shared copy in sync with the bundle.
    func installBundledScriptAutomatically() {
        let fm = FileManager.default
        let candidates = [
            Bundle.main.bundleURL.appendingPathComponent(
                "Frameworks/StikJIT.framework/universal.js"),
            Bundle.main.privateFrameworksURL?.appendingPathComponent(
                "StikJIT.framework/universal.js"),
        ].compactMap { $0 }
        guard let source = candidates.first(where: {
            fm.fileExists(atPath: $0.path)
        }), let data = try? Data(contentsOf: source),
              !data.isEmpty else { return }
        let documents = fm.urls(for: .documentDirectory,
                                in: .userDomainMask)[0]
        var destinations = [
            documents.appendingPathComponent(
                "JITスクリプト/universal.js"),
            documents.appendingPathComponent(
                "StikDebug/universal.js"),
        ]
        if let shared = fm.containerURL(
            forSecurityApplicationGroupIdentifier:
                LCSharedUtils.appGroupID()) {
            destinations.append(shared.appendingPathComponent(
                "JITスクリプト/universal.js"))
        }
        for dest in destinations {
            if (try? Data(contentsOf: dest)) == data { continue }
            try? fm.createDirectory(
                at: dest.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try? data.write(to: dest, options: .atomic)
        }
        LCUtils.appGroupUserDefault.set(
            true, forKey: "AppNextJITScriptAutoPlaced")
    }

    /// AppNext2 carries JIT built in: force the built-in enabler
    /// there (no StikDebug menu round-trip) and auto-place the
    /// script. In the primary container this only arms once the
    /// user has enabled JIT successfully at least once.
    func seedAutoJITIfNeeded() {
        if Self.isAppNext2Container || autoEnable {
            LCUtils.appGroupUserDefault.set(
                7, forKey: "LCJITEnablerType")
            installBundledScriptAutomatically()
        }
    }

    /// Make the built-in helper the guest-launch JIT enabler.
    /// Seeded once when the user has no working enabler configured
    /// (SideJITServer default with no address); an explicit other
    /// choice is never overridden afterwards.
    func seedBuiltInEnablerIfNeeded() {
        let defaults = LCUtils.appGroupUserDefault
        if !UserDefaults.standard.bool(
            forKey: "AppNextJITEnablerSeededV3") {
            UserDefaults.standard.set(
                true, forKey: "AppNextJITEnablerSeededV3")
            let current = defaults.integer(forKey: "LCJITEnablerType")
            let address = defaults.string(
                forKey: "LCSideJITServerAddress") ?? ""
            // 0 = SideJITServer default (no address configured),
            // 4 = SideStore/AppNextStore (2026-12-13 device video:
            // guest launches were routed there, so the built-in
            // helper never ran at guest-launch time). Switch once;
            // the settings picker can change it back afterwards.
            if (current == 0 && address.isEmpty) || current == 4 {
                defaults.set(7, forKey: "LCJITEnablerType")
            }
        }
    }

    var builtInEnablerSelected: Bool {
        LCUtils.appGroupUserDefault.integer(
            forKey: "LCJITEnablerType") == 7
    }

    func selectBuiltInEnabler() {
        LCUtils.appGroupUserDefault.set(7, forKey: "LCJITEnablerType")
        refreshPreflight()
    }

    func startStatusPolling() {
        debugged = Self.isDebugged
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 2,
                                           repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let now = Self.isDebugged
                if now != self.debugged { self.debugged = now }
            }
        }
    }

    func stopStatusPolling() {
        statusTimer?.invalidate()
        statusTimer = nil
    }

    /// Automatic enable on launch, once per process, only after a
    /// previous manual success and only when every precondition
    /// already holds. Any failure leaves the manual button as-is.
    private var memoryWarningObserverInstalled = false

    /// Record host memory warnings while a guest launch record
    /// is outstanding (jetsam estimate material for the exit
    /// check; the guest itself runs in another process in
    /// multitask mode, so this never proves jetsam).
    func installMemoryWarningObserverIfNeeded() {
        guard !memoryWarningObserverInstalled else { return }
        memoryWarningObserverInstalled = true
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: nil) { _ in
            let defaults = LCUtils.appGroupUserDefault
            guard defaults.string(
                forKey: "AppNextGuestLaunchName") != nil
            else { return }
            defaults.set(Date().timeIntervalSince1970,
                         forKey: "AppNextGuestMemoryWarningAt")
            defaults.synchronize()
        }
    }

    func autoEnableIfNeeded() {
        installMemoryWarningObserverIfNeeded()
        checkGuestExitIfNeeded()
        loadDiagnostic()
        seedBuiltInEnablerIfNeeded()
        seedAutoJITIfNeeded()
        // StikDebug等で既にJITが付いている場合も「1度有効化した」
        // として自動フラグを立てる（従来は内蔵JIT成功時だけ）。
        if Self.isDebugged && !autoEnable {
            autoEnable = true
        }
        guard autoEnable, !autoAttempted, !running,
              !sessionEnabled, !Self.isDebugged else { return }
        guard #available(iOS 17.4, *), Self.hasGetTaskAllow,
              Self.remotePairingData() != nil,
              Self.vpnHintPresent else { return }
        autoAttempted = true
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !self.running, !self.sessionEnabled,
                  !Self.isDebugged else { return }
            // 1.5.9: do not attach a debugger to the host while
            // a guest carrying its own injection (frida/H5GG)
            // is running from a launch in the last 3 minutes.
            // Multitask guests are a separate process, but the
            // ordering removes one more host-side difference
            // while that guest is up; manual enable still works.
            let defaults = LCUtils.appGroupUserDefault
            let guestLaunchedAt = defaults.double(
                forKey: "AppNextGuestLaunchAt")
            let guestInjection = defaults.string(
                forKey: "AppNextGuestLaunchInjection") ?? "なし"
            if guestInjection != "なし",
               guestLaunchedAt > 0,
               Date().timeIntervalSince1970 - guestLaunchedAt < 180,
               Self.port27042Responds() {
                self.appendDiagnostic(
                    "自動JIT接続を延期: 既存注入ゲスト稼働中のため"
                    + "（手動の有効化はそのまま使えます）")
                return
            }
            self.run(.enable)
        }
    }

    private var ext: NSExtension?
    private var listener: NSXPCListener?
    private var launch: LCLivePlugIn?
    private var finished = true
    private var firstEventWatchdog: DispatchWorkItem?
    private var overallWatchdog: DispatchWorkItem?
    private var enableTimeoutWatchdog: DispatchWorkItem?

    // MARK: - Preflight

    /// get-task-allow belongs to the target process (the host), so
    /// it is checked here, never in the helper. SecTask SPI is
    /// declared in FoundationPrivate.h (bridging header).
    static var hasGetTaskAllow: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        // The SPI returns CFTypeRef, which Swift imports as
        // Unmanaged<CFTypeRef>; it must be taken with
        // takeRetainedValue() (same as upstream LCTabView). Casting
        // the Unmanaged wrapper itself to NSNumber always fails,
        // which made this check report "missing" on every signing,
        // including development profiles that do carry the
        // entitlement (1.3.7 device report).
        guard let value = SecTaskCopyValueForEntitlement(
            task, "get-task-allow" as CFString, nil) else { return false }
        return (value.takeRetainedValue() as? NSNumber)?.boolValue == true
    }

    /// CS_DEBUGGED: a debugger (StikJIT script / StikDebug) is
    /// attached to this process right now.
    nonisolated static var isDebugged: Bool {
        var flags: UInt32 = 0
        let rc = appNextCSOps(getpid(), 0 /* CS_OPS_STATUS */,
                              &flags, MemoryLayout<UInt32>.size)
        return rc == 0 && (flags & 0x1000_0000) != 0
    }

    /// IPv4 addresses on tunnel (utun*) interfaces. LocalDevVPN
    /// historically used 10.7.0.x, but current versions default to
    /// tunnel 10.7.1.1/32 + device 10.7.1.2/32, so matching only
    /// the 10.7.0. prefix missed a connected VPN (1.3.7 device
    /// report). Match the whole 10.7. range and any utun IPv4.
    static func tunnelInterfaces() -> [(name: String, ip: String)] {
        var result: [(String, String)] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else {
            return result
        }
        defer { freeifaddrs(ifaddr) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET),
                  let namePtr = current.pointee.ifa_name
            else { continue }
            let name = String(cString: namePtr)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                              &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let ip = String(cString: host)
            if name.hasPrefix("utun") || ip.hasPrefix("10.7.") {
                result.append((name, ip))
            }
        }
        return result
    }

    static var vpnHintPresent: Bool {
        !tunnelInterfaces().isEmpty
    }

    /// Short TCP connect probe, used to confirm the loopback
    /// tunnel actually reaches this device's lockdown/usbmux
    /// services instead of trusting interface names alone.
    nonisolated static func tcpReachable(host: String, port: UInt16,
                                         timeout: TimeInterval) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(host)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, Int32(timeout * 1000)) > 0 else {
            return false
        }
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0
        else { return false }
        return error == 0
    }

    /// RemotePairing-format pairing data (must contain private_key;
    /// a Lockdown-only file cannot drive StikJIT). Searches the same
    /// folders the signing engine uses. Returns data + file name;
    /// the data is a secret and is never logged.
    static func remotePairingData() -> (data: Data, name: String)? {
        let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        var candidates: [(Data, String, Date)] = []
        func consider(_ file: URL) {
            guard let data = try? Data(contentsOf: file),
                  let plist = try? PropertyListSerialization
                      .propertyList(from: data, options: [], format: nil)
                      as? [String: Any],
                  plist["private_key"] != nil else { return }
            let date = (try? file.resourceValues(
                forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            candidates.append((data, file.lastPathComponent, date))
        }
        let pairingDir = documents.appendingPathComponent(
            "ペアリングファイル", isDirectory: true)
        if let files = try? FileManager.default.contentsOfDirectory(
            at: pairingDir, includingPropertiesForKeys: nil) {
            for file in files
            where file.pathExtension.lowercased() == "plist" {
                consider(file)
            }
        }
        consider(documents.appendingPathComponent(
            "AppNextStore/Documents/PairingFile_RemoteRP.plist"))
        consider(documents.appendingPathComponent(
            "SideStore/Documents/PairingFile_RemoteRP.plist"))
        // AppNext2/3 containers have their own Documents, so a
        // pairing file placed from the primary AppNext is invisible
        // there. Also search the shared app-group container.
        for group in ["group.com.SideStore.SideStore",
                      "group.com.rileytestut.AltStore"] {
            guard let shared = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: group)
            else { continue }
            let sharedPairing = shared.appendingPathComponent(
                "ペアリングファイル", isDirectory: true)
            if let files = try? FileManager.default.contentsOfDirectory(
                at: sharedPairing, includingPropertiesForKeys: nil) {
                for file in files
                where file.pathExtension.lowercased() == "plist" {
                    consider(file)
                }
            }
            consider(shared.appendingPathComponent(
                "PairingFile_RemoteRP.plist"))
            consider(shared.appendingPathComponent(
                "AppNextStore/Documents/PairingFile_RemoteRP.plist"))
            consider(shared.appendingPathComponent(
                "SideStore/Documents/PairingFile_RemoteRP.plist"))
        }
        guard let best = candidates.max(by: { $0.2 < $1.2 }) else {
            return nil
        }
        return (best.0, best.1)
    }

    /// JIT試行の結果を1行追記する（直近40行保持）。
    /// ペアリングデータ等の秘密は書かない。
    ///
    /// 1.5.9: the write is synchronous (append + fsync on the
    /// caller's thread) and always re-reads the file first.
    /// The 1.5.8 version wrote from a detached utility task
    /// and only from the in-memory copy: a guest launch that
    /// took over the main runloop (or crashed the host) lost
    /// the record before the task ran, another container's
    /// record could be overwritten by a stale in-memory copy,
    /// and loadDiagnostic() never refreshed a non-empty
    /// in-memory copy -- together the "ログなし" report.
    nonisolated(unsafe) private static let diagnosticLock = NSLock()

    nonisolated static func diagnosticLogURL() -> URL? {
        guard let shared = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier:
                LCSharedUtils.appGroupID()) else { return nil }
        let dir = shared.appendingPathComponent(
            "LiveContainer", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("AppNextJITLog.txt")
    }

    /// Append one line synchronously and fsync before
    /// returning, so the record survives the guest launch
    /// (and a host crash) that immediately follows. Safe to
    /// call from any thread / actor.
    @discardableResult
    nonisolated static func appendDiagnosticSync(
        _ line: String) -> String {
        diagnosticLock.lock()
        defer { diagnosticLock.unlock() }
        let stamp = ISO8601DateFormatter().string(from: Date())
        let entry = "[\(stamp)] \(line)"
        guard let url = diagnosticLogURL() else { return entry }
        var lines: [String] = []
        if let text = try? String(contentsOf: url,
                                  encoding: .utf8),
           !text.isEmpty {
            lines = text.components(separatedBy: "\n")
                .filter { !$0.isEmpty }
        }
        lines.append(entry)
        if lines.count > 40 {
            lines.removeFirst(lines.count - 40)
        }
        let snapshot = lines.joined(separator: "\n") + "\n"
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.truncateFile(atOffset: 0)
            handle.write(Data(snapshot.utf8))
            handle.synchronizeFile()
            handle.closeFile()
        } else {
            try? snapshot.write(to: url, atomically: false,
                                encoding: .utf8)
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.synchronizeFile()
                handle.closeFile()
            }
        }
        return snapshot
    }

    func appendDiagnostic(_ line: String) {
        diagnosticText = Self.appendDiagnosticSync(line)
    }

    func loadDiagnostic() {
        // Always reload: another container / extension process
        // may have appended since this process last looked.
        guard let url = Self.diagnosticLogURL(),
              let text = try? String(contentsOf: url,
                                     encoding: .utf8)
        else { return }
        diagnosticText = text
    }

    /// StikDebug等の外部経路でJITが付いたことを記録し、
    /// 次回から自動にする（失敗経路では呼ばない）。
    func noteExternalJITSuccess() {
        if !autoEnable { autoEnable = true }
        LCUtils.appGroupUserDefault.set(
            true, forKey: "AppNextJITAutoGuestLaunch")
        appendDiagnostic("外部経路でデバッガ接続を確認（次回から自動）")
    }

    // MARK: - Guest launch / exit diagnostics (1.5.8)
    //
    // A guest carrying its own injection (frida-gadget /
    // h5frida / H5GG in Frameworks/) exited about 30 seconds
    // after launch with nothing turned on (2026-12-19). The
    // launch decision in LCAppModel now keeps such guests
    // out of automatic JIT and prefers multitask launch (a
    // separate process that does not inherit this host's
    // debugger attachment); this record is what makes the
    // next device report decidable: launch time, JIT
    // decision reason, detected injection, launch mode,
    // host debugger state and whether port 27042 already
    // answered before the guest started (a leftover guest
    // would make frida's on_port_conflict=fail fire).

    nonisolated static func port27042Responds() -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 0, tv_usec: 300_000)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(27042).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0,
                        socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }

    /// Host physical footprint in MB (jetsam estimate material;
    /// the guest runs in another process in multitask mode, so
    /// this is the host side only and stays an estimate).
    nonisolated static func physFootprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size
            / MemoryLayout<integer_t>.size)
        let rc = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self,
                                  capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO),
                          $0, &count)
            }
        }
        guard rc == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / (1024 * 1024))
    }

    /// Record a guest launch synchronously, before the guest
    /// starts. Called directly from LCAppModel.runApp (no
    /// main-queue hop: in 1.5.8 the record was queued with
    /// DispatchQueue.main.async and the guest bootstrap took
    /// over the runloop before it ran, so nothing was logged).
    nonisolated static func noteGuestLaunchSync(
        name: String, reason: String, injection: String,
        multitask: Bool, jit: Bool, modeNote: String = "") {
        let defaults = LCUtils.appGroupUserDefault
        defaults.set(name, forKey: "AppNextGuestLaunchName")
        defaults.set(Date().timeIntervalSince1970,
                     forKey: "AppNextGuestLaunchAt")
        defaults.set(reason, forKey: "AppNextGuestLaunchReason")
        defaults.set(injection,
                     forKey: "AppNextGuestLaunchInjection")
        defaults.set(multitask,
                     forKey: "AppNextGuestLaunchMultitask")
        defaults.removeObject(
            forKey: "AppNextGuestMemoryWarningAt")
        defaults.synchronize()
        let portBefore = port27042Responds()
        appendDiagnosticSync(
            "ゲスト起動記録 \(name): JIT判定=\(reason)"
            + " / 既存注入=\(injection)"
            + " / 起動方式=\(multitask ? "マルチタスク" : "インプロセス")"
            + (modeNote.isEmpty ? "" : "（\(modeNote)）")
            + " / JIT起動=\(jit ? "あり" : "なし")"
            + " / ホストデバッガ接続=\(isDebugged ? "あり" : "なし")"
            + " / 起動前ポート27042=\(portBefore ? "応答あり（前回ゲスト残存の疑い）" : "応答なし")"
            + " / ホストメモリ約\(physFootprintMB())MB")
        if injection != "なし" && !multitask && isDebugged {
            appendDiagnosticSync(
                "注意 \(name): 既存注入ゲストがデバッガ接続済みの"
                + "ホスト内で起動しています。約30秒で落ちる場合は、"
                + "AppNextを再起動してJITを有効化する前に"
                + "このアプリを最初に起動してください")
        }
    }

    func noteGuestLaunch(name: String, reason: String,
                         injection: String, multitask: Bool,
                         jit: Bool) {
        Self.noteGuestLaunchSync(
            name: name, reason: reason, injection: injection,
            multitask: multitask, jit: jit)
        loadDiagnostic()
    }

    /// Report the previous guest launch once it is over.
    /// In-process guests die with the host, so the record
    /// surviving into a fresh host process is itself the
    /// exit signal; multitask guests are only reported when
    /// port 27042 no longer answers. Elapsed time is to the
    /// confirmation point, and jetsam stays an estimate.
    func checkGuestExitIfNeeded() {
        let defaults = LCUtils.appGroupUserDefault
        guard let name = defaults.string(
                  forKey: "AppNextGuestLaunchName"),
              !name.isEmpty else { return }
        let startedAt = defaults.double(
            forKey: "AppNextGuestLaunchAt")
        guard startedAt > 0 else { return }
        let elapsed = Date().timeIntervalSince1970 - startedAt
        guard elapsed > 20 else { return }
        let multitask = defaults.bool(
            forKey: "AppNextGuestLaunchMultitask")
        let portNow = Self.port27042Responds()
        if multitask && portNow { return }
        let reason = defaults.string(
            forKey: "AppNextGuestLaunchReason") ?? "不明"
        let injection = defaults.string(
            forKey: "AppNextGuestLaunchInjection") ?? "不明"
        let memoryWarningAt = defaults.double(
            forKey: "AppNextGuestMemoryWarningAt")
        let memoryWarning = memoryWarningAt > startedAt
            ? "起動後約\(Int(memoryWarningAt - startedAt))秒で受信"
            : "なし"
        appendDiagnostic(
            "ゲスト終了確認（推定） \(name): 起動から確認まで約"
            + "\(Int(elapsed))秒 / JIT判定=\(reason)"
            + " / 既存注入=\(injection)"
            + " / 起動方式=\(multitask ? "マルチタスク" : "インプロセス")"
            + " / 現在ポート27042=\(portNow ? "応答あり" : "応答なし")"
            + " / ホストメモリ警告=\(memoryWarning)"
            + " / ホストメモリ約\(Self.physFootprintMB())MB"
            + " / メモリ不足（jetsam）の可能性は推定です")
        defaults.removeObject(forKey: "AppNextGuestLaunchName")
        defaults.removeObject(forKey: "AppNextGuestLaunchAt")
        defaults.removeObject(
            forKey: "AppNextGuestMemoryWarningAt")
        defaults.synchronize()
    }

    // MARK: - AppNextVPN (WireGuard loopback, LocalDevVPN代替)
    //
    // LocalDevVPN was removed from the App Store (2026-12).
    // WireGuard alone cannot hand packets back to this device:
    // an app must answer as the WireGuard server at
    // 127.0.0.1:51820 and reflect tunnel packets (swap the
    // IPv4 source/destination) so connections to 10.7.0.1 land
    // on this device's own services (lockdown / RemotePairing
    // / debugserver), exactly as SideStore's em_proxy does.
    // minimuxer already ships that server (EMProxy) and is
    // linked into the host, so AppNext answers it itself; no
    // external server and no bundled WireGuard app (the free
    // App Store WireGuard app imports AppNextVPN.conf).
    //
    // Address design matches the existing detection: tunnel
    // interface 10.7.0.10/32 (utun IPv4 + 10.7. range), device
    // address 10.7.0.1, AllowedIPs 10.7.0.0/24 only, so normal
    // traffic never enters the tunnel. DNS is set to AdGuard
    // DNS (94.140.14.14 / 94.140.15.15): queries go directly
    // to AdGuard (outside the tunnel), so ad-blocking DNS
    // keeps working while AppNextVPN is on, even though iOS
    // allows only one VPN at a time and AdGuard's own local
    // VPN therefore cannot run alongside WireGuard. A
    // Personal VPN (IKEv2) version is not possible here:
    // NEVPNManager needs the allow-vpn entitlement, which
    // free/imported signing cannot carry, and iOS would need
    // an IKEv2 server answering on this device. Encrypted
    // DNS (DoH) profiles are separate from the VPN slot and
    // coexist with WireGuard, so we also export an AdGuard
    // DoH profile (AppNextDNS.mobileconfig). The keys are
    // em_proxy's fixed, published pair (the same tunnel as
    // SideStore.conf): the socket listens only on 127.0.0.1
    // and the tunnel can only reach this same device, so the
    // keys are not a secret; device-generated keys would not
    // handshake with the built-in server. Nothing is sent to
    // any external server.
    static let appNextVPNConfigText = """
    [Interface]
    PrivateKey = AIIeeUDvk3NeAFJ9BWCQvPJize/9WZibMnGJ/0rt5k4=
    Address = 10.7.0.10/32
    DNS = 94.140.14.14, 94.140.15.15

    [Peer]
    PublicKey = kHDoekeYhBvfW9a9UQ+UCmpbG423eejTjcjW+DT+JF0=
    AllowedIPs = 10.7.0.1/32
    Endpoint = 127.0.0.1:51820
    PersistentKeepalive = 25
    """

    /// Write AppNextVPN.conf into Documents for the share
    /// sheet (Files app / WireGuard import).
    func writeAppNextVPNConfig() -> URL? {
        let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        let url = documents.appendingPathComponent("AppNextVPN.conf")
        do {
            try (Self.appNextVPNConfigText + "\n").write(
                to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            vpnServerText = "⚠️ AppNextVPN.confを書き出せませんでした: "
                + error.localizedDescription
            return nil
        }
    }

    /// AdGuard DNS-over-HTTPS profile. Encrypted DNS is not
    /// a VPN on iOS: it coexists with the WireGuard tunnel,
    /// so ad blocking keeps working with AppNextVPN on (and
    /// with it off). This is AdGuard's public filtering DNS;
    /// custom filters from the AdGuard app do not apply.
    static let appNextDNSProfileText = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>PayloadContent</key>
        <array>
            <dict>
                <key>DNSSettings</key>
                <dict>
                    <key>DNSProtocol</key>
                    <string>HTTPS</string>
                    <key>ServerAddresses</key>
                    <array>
                        <string>94.140.14.14</string>
                        <string>94.140.15.15</string>
                    </array>
                    <key>ServerURL</key>
                    <string>https://dns.adguard-dns.com/dns-query</string>
                </dict>
                <key>PayloadDescription</key>
                <string>AdGuard DNS（広告ブロック）への暗号化DNSです。VPNではないのでAppNextVPNと併用できます。</string>
                <key>PayloadDisplayName</key>
                <string>AppNextDNS（AdGuard DNS）</string>
                <key>PayloadIdentifier</key>
                <string>com.d51youkun.appnext.dns</string>
                <key>PayloadType</key>
                <string>com.apple.dnsSettings.managed</string>
                <key>PayloadUUID</key>
                <string>8F3A2C10-4B6D-4E21-9A77-1C5D0E2B9401</string>
                <key>PayloadVersion</key>
                <integer>1</integer>
            </dict>
        </array>
        <key>PayloadDescription</key>
        <string>AdGuard DNS（広告ブロック）への暗号化DNSです。VPNではないのでAppNextVPNと併用できます。</string>
        <key>PayloadDisplayName</key>
        <string>AppNextDNS（AdGuard DNS）</string>
        <key>PayloadIdentifier</key>
        <string>com.d51youkun.appnext.dns.profile</string>
        <key>PayloadType</key>
        <string>Configuration</string>
        <key>PayloadUUID</key>
        <string>8F3A2C10-4B6D-4E21-9A77-1C5D0E2B9402</string>
        <key>PayloadVersion</key>
        <integer>1</integer>
    </dict>
    </plist>
    """

    /// Write AppNextDNS.mobileconfig into Documents for the
    /// share sheet (Files app, then install from Settings).
    func writeAppNextDNSProfile() -> URL? {
        let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        let url = documents.appendingPathComponent(
            "AppNextDNS.mobileconfig")
        do {
            try (Self.appNextDNSProfileText + "\n").write(
                to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            vpnServerText = "⚠️ AppNextDNS.mobileconfigを書き出せませんでした: "
                + error.localizedDescription
            return nil
        }
    }

    /// Start the loopback WireGuard server once per process
    /// (manual retry resets the attempt flag). Binding happens
    /// at the start of EMProxy.start; its handshake probe may
    /// take a few seconds when WireGuard is still off, so this
    /// runs in the background and never blocks JIT launch.
    func startAppNextVPNServerIfNeeded(manual: Bool = false) {
        // 1.5.5 freeze/VPN fix: this used to run in a Task
        // inheriting the main actor, so EMProxy's blocking
        // handshake probe could stall the UI, and a single
        // failure (e.g. WireGuard still off) marked the
        // server attempted forever, so turning WireGuard on
        // afterwards never got an answer. Now: detached
        // background start, retrying every 5 seconds until
        // it is listening (manual button restarts the loop).
        if manual { vpnServerAttempted = false }
        guard !vpnServerAttempted, !vpnServerRunning else { return }
        vpnServerAttempted = true
        vpnServerText = "AppNextVPNサーバーを開始しています…"
        Task.detached(priority: .utility) { [weak self] in
            var lastError = ""
            for attempt in 1...60 {
                do {
                    Minimuxer.shared.emproxy.setHandshakeClient(
                        host: "10.7.0.1", port: 62078, enabled: true)
                    try await Minimuxer.shared.emproxy.start(
                        host: "127.0.0.1", port: 51820)
                    await MainActor.run {
                        guard let self else { return }
                        self.vpnServerRunning = true
                        self.vpnServerText =
                            "✅ AppNextVPNサーバー待受中（127.0.0.1:51820）"
                        self.appendDiagnostic(
                            "AppNextVPNサーバー待受中（127.0.0.1:51820、"
                            + "試行\(attempt)回目）")
                        self.refreshPreflight()
                    }
                    return
                } catch {
                    lastError = error.localizedDescription
                    if attempt == 1 || attempt % 6 == 0 {
                        await MainActor.run {
                            guard let self else { return }
                            self.vpnServerText =
                                "AppNextVPNサーバー開始待ち"
                                + "（WireGuardでAppNextVPNをオンに"
                                + "してください。自動で再試行中）: "
                                + lastError
                            self.appendDiagnostic(
                                "AppNextVPNサーバー開始失敗"
                                + "（試行\(attempt)回目、再試行中）: "
                                + lastError)
                        }
                    }
                    try? await Task.sleep(
                        nanoseconds: 5_000_000_000)
                }
            }
            await MainActor.run {
                guard let self else { return }
                self.vpnServerAttempted = false
                self.vpnServerText =
                    "⚠️ AppNextVPNサーバーを開始できませんでした"
                    + "（他のアプリが応答中の場合はそのまま"
                    + "使えます）: " + lastError
                self.appendDiagnostic(
                    "AppNextVPNサーバー開始を断念: " + lastError)
            }
        }
    }

    private var lastDirectRefreshAt = Date.distantPast

    func refreshPreflight() {
        startAppNextVPNServerIfNeeded()
        // VPN不要モード（直接接続）の到達確認。結果は
        // キャッシュされ、20秒に1回だけ背景で取り直す。
        if Date().timeIntervalSince(lastDirectRefreshAt) > 20 {
            lastDirectRefreshAt = Date()
            AppNextDirect.shared.refreshInBackground { [weak self] in
                self?.refreshPreflight()
            }
        }
        loadDiagnostic()
        debugged = Self.isDebugged
        var lines: [String] = []
        if #available(iOS 17.4, *) {
            lines.append("iOS: 17.4以降（対応）")
        } else {
            lines.append("iOS: 17.4未満のため内蔵JITは使えません")
        }
        lines.append(Self.hasGetTaskAllow
            ? "✅ get-task-allow: あります"
            : "⚠️ get-task-allow: ありません。この署名ではJITを付けられません。"
              + "内蔵AppNextStoreでApple IDログインした状態で"
              + "リフレッシュ／再インストールしてください"
              + "（無料Apple IDの開発プロファイルには含まれます。"
              + "インポートした配布用証明書では付きません）")
        if let pairing = Self.remotePairingData() {
            lines.append("✅ ペアリングファイル: あります（\(pairing.name)）")
        } else {
            lines.append("⚠️ ペアリングファイル: RemotePairing形式がありません。"
                         + "「署名・インストール」の「ペアリングファイル」"
                         + "から配置してください")
        }
        lines.append(sessionEnabled
            ? "✅ JIT: スクリプト完了（このプロセスで有効）"
            : debugged
                ? "JIT: デバッガ接続履歴あり（完了はゲスト起動時）"
                : "JIT: 未接続")
        lines.append(builtInEnablerSelected
            ? "✅ ゲスト起動時のJIT取得: AppNext内蔵JIT"
            : "⚠️ ゲスト起動時のJIT取得: 内蔵JIT以外が選択中です。"
              + "下のボタンで内蔵JITに切り替えられます")
        lines.append(AppNextDirect.shared.statusLine)
        let tunnels = Self.tunnelInterfaces()
        if tunnels.isEmpty {
            if AppNextDirect.shared.isReachableCached {
                lines.append("VPNトンネル: なし"
                             + "（VPN不要モードで接続します）")
            } else {
                lines.append("⚠️ VPNトンネル: 検出できませんでした。"
                             + "Wi-Fiに接続してVPN不要モードを使うか、"
                             + "WireGuardでAppNextVPNをオンにするか、"
                             + "LocalDevVPNをオンにしてください")
            }
        } else {
            let desc = tunnels.map { "\($0.name) \($0.ip)" }
                .joined(separator: ", ")
            lines.append("✅ VPNトンネル検出"
                         + "（AppNextVPN／LocalDevVPN: \(desc)）")
        }
        if !vpnProbeText.isEmpty {
            lines.append(vpnProbeText)
        }
        preflightText = lines.joined(separator: "\n")
        probeTunnel()
    }

    /// Confirm the loopback tunnel reaches this device by trying
    /// a short TCP connect to the tunnel device addresses
    /// (usbmux 27015 / lockdown 62078). Runs in the background and
    /// updates the preflight line; never used as a hard gate,
    /// because StikJIT's own reachability check is authoritative.
    private func probeTunnel() {
        guard !probing,
              Date().timeIntervalSince(lastProbeAt) > 15 else { return }
        probing = true
        lastProbeAt = Date()
        var candidates: [String] = []
        for ip in Self.tunnelInterfaces().map({ $0.ip })
            + ["10.7.0.1", "10.7.0.10", "10.7.1.1", "10.7.1.2"]
        where !candidates.contains(ip) {
            candidates.append(ip)
        }
        Task.detached(priority: .utility) {
            var reached: String?
            outer: for host in candidates {
                for port: UInt16 in [27015, 62078] {
                    if Self.tcpReachable(host: host, port: port,
                                         timeout: 1.2) {
                        reached = "\(host):\(port)"
                        break outer
                    }
                }
            }
            await MainActor.run {
                self.probing = false
                let text = reached.map {
                    "✅ VPN到達確認（AppNextVPN／LocalDevVPN）: OK（\($0)）"
                } ?? "VPN到達確認（AppNextVPN／LocalDevVPN）: 応答なし"
                    + "（参考表示。AppNextVPN／LocalDevVPNと"
                    + "Wi-Fiを確認してください）"
                if text != self.vpnProbeText {
                    self.vpnProbeText = text
                    self.refreshPreflight()
                }
            }
        }
    }

    // MARK: - Launch

    /// Guest-launch entry point (askForJIT / multitask PID path).
    /// Starts the helper right before the guest starts so the
    /// script is attached and waiting when the guest's JIT
    /// allocator calls the brk protocol; the guest's own JIT
    /// launch script (base64, as stored by LiveContainer) is used
    /// when configured, otherwise the universal script.
    func runForGuest(scriptBase64: String?, appName: String?,
                     targetPID: pid_t? = nil) {
        seedBuiltInEnablerIfNeeded()
        seedAutoJITIfNeeded()
        if running {
            // A standalone/auto attach is already waiting for a
            // guest; that is exactly what this launch needs.
            return
        }
        run(.enable, scriptBase64: scriptBase64
                ?? resolvedScriptBase64(appName: appName),
            targetPID: targetPID,
            purpose: appName.map { "ゲスト「\($0)」起動" } ?? "ゲスト起動")
    }

    func run(_ command: AppNextJITCommand,
             scriptBase64: String? = nil,
             targetPID: pid_t? = nil,
             purpose: String = "") {
        guard !running else { return }
        currentCommand = command
        enablePurpose = purpose
        refreshPreflight()
        guard #available(iOS 17.4, *) else {
            resultText = "内蔵JITには iOS 17.4 以降が必要です"
            return
        }
        // get-task-allow belongs to the target. For the host
        // itself it is checked here; a multitask guest PID is a
        // LiveProcess instance signed with the same profile, and
        // its entitlement cannot be read from here, so the helper
        // result is authoritative there.
        if command == .enable, targetPID == nil, !Self.hasGetTaskAllow {
            resultText = "get-task-allow がないためJITを有効化できません。"
                + "内蔵AppNextStoreでApple IDログインした状態で"
                + "リフレッシュ／再インストールしてください"
                + "（無料Apple IDの開発プロファイルには含まれます）"
            return
        }
        var request: [String: Any] = [
            "command": command.rawValue,
            "targetPID": NSNumber(value: targetPID ?? getpid()),
            "forceScript": NSNumber(value: forceScript),
        ]
        if let scriptBase64, !scriptBase64.isEmpty {
            request["scriptBase64"] = scriptBase64
        }
        if command != .reset {
            guard let pairing = Self.remotePairingData() else {
                resultText = "RemotePairing形式のペアリングファイルが"
                    + "ありません。先に配置してください"
                return
            }
            request["pairingData"] = pairing.data
        }
        // VPN不要モード: when no tunnel is up, start the
        // direct relay (127.0.0.1 -> device RemotePairing
        // over the Wi-Fi/hotspot interface) and hand its
        // port to the helper, which points StikJIT's
        // Configuration at it. A live tunnel keeps the
        // proven VPN path.
        running = true
        let useDirect = command != .reset
            && Self.tunnelInterfaces().isEmpty
        Task {
            var request = request
            if useDirect {
                let port = await Task.detached(
                    priority: .userInitiated) {
                    AppNextDirect.shared.ensureRelay()
                }.value
                if let port {
                    request["directRelayPort"] =
                        NSNumber(value: port)
                    appendDiagnostic(
                        "VPN不要モード（直接接続）でJIT接続"
                        + "（中継127.0.0.1:\(port)）")
                }
            }
            await launch(command: command, request: request)
        }
    }

    private func launch(command: AppNextJITCommand,
                        request: [String: Any]) async {
        running = true
        finished = false
        lastFailure = ""
        resultText = ""
        logLines = []
        suppressedLogCounts = [:]
        fraction = nil
        stageText = "ヘルパー（LiveProcess）を起動しています…"

        guard let plugIns = Bundle.main.builtInPlugInsURL,
              let bundle = Bundle(url: plugIns.appendingPathComponent(
                  "LiveProcess.appex")),
              let bundleID = bundle.bundleIdentifier,
              let ext = try? NSExtension(identifier: bundleID) else {
            finish(ok: false,
                   message: "LiveProcess拡張が見つかりません。"
                       + "拡張を保持して入れ直してください")
            return
        }
        self.ext = ext
        ext.setRequestInterruptionBlock { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.finished else { return }
                self.finish(ok: false,
                            message: "ヘルパーが終了しました。"
                                + "AppNextVPN／LocalDevVPNの接続とペアリングファイルを"
                                + "確認して、もう一度試してください")
            }
        }

        let item = NSExtensionItem()
        if LCLivePlugIn.livePlugInServerIsRunning() {
            // Envelope transport: this process already runs the
            // LivePlugIn server, so the helper will be diverted to
            // LivePlugInMain and read its request from there.
            guard let launch = LCLivePlugIn(
                uuid: UUID(),
                configuration: ["appnextJIT": request]) else {
                finish(ok: false,
                       message: "ヘルパーを起動できませんでした。"
                           + "もう一度試してください")
                return
            }
            launch.jitEventHandler = { [weak self] event in
                guard let json = event?["json"] as? String else { return }
                Task { @MainActor in self?.handleEvent(json: json) }
            }
            self.launch = launch
            item.userInfo = ["appnextJIT":
                ["command": command.rawValue] as NSDictionary]
            let uuid = await ext.beginRequest(withInputItems: [item])
            launch.pid = ext.pid(forRequestIdentifier: uuid)
            LCLivePlugIn.resolvePendingRequests()
        } else {
            // Classic transport.
            let listener = NSXPCListener.anonymous()
            listener.delegate = self
            listener.resume()
            self.listener = listener
            var userInfo = request
            userInfo["appnextJITEndpoint"] = listener.endpoint
            item.userInfo = ["appnextJIT": userInfo as NSDictionary]
            _ = await ext.beginRequest(withInputItems: [item])
        }
        armWatchdogs(command: command)
    }

    private func armWatchdogs(command: AppNextJITCommand) {
        // No first event usually means the helper was diverted into
        // the guest-extension path by a race (server started between
        // our check and beginRequest) or crashed on load. Kill it
        // and let the user retry instead of hanging forever.
        let first = DispatchWorkItem { [weak self] in
            guard let self, !self.finished else { return }
            self.ext?._kill(9)
            self.finish(ok: false,
                        message: "ヘルパーから応答がありません。"
                            + "もう一度試してください"
                            + "（繰り返す場合はAppNextを再起動）")
        }
        firstEventWatchdog = first
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: first)
        // prepare/reset are bounded work (DDI download included).
        // enable legitimately blocks while the script waits for
        // the guest's brk protocol, but it must not wait forever:
        // with no guest allocation starting it sat at
        // "Handling signal 1" for 45s+ with neither completion nor
        // failure (2026-12-13 video, forceScript off). Bound it:
        // standalone attach gets 120s to launch a JIT guest,
        // a guest launch gets 180s for its allocator to call in.
        // On timeout the helper is stopped and the failure state
        // (retryable, auto-enable untouched) is shown. The host
        // deliberately does not fake the brk calls itself:
        // completing/detaching the script before the guest
        // allocates would leave the guest's regions unprepared
        // and its later brk unanswered on TXM hardware.
        if command == .enable {
            let limit: TimeInterval = enablePurpose.isEmpty ? 120 : 180
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, !self.finished else { return }
                self.ext?._kill(9)
                self.finish(ok: false,
                            message: "時間切れです（\(Int(limit))秒）。"
                                + "ゲストアプリ側のJIT割り当てが"
                                + "始まらなかったため、スクリプトは"
                                + "完了しませんでした。ゲストアプリを"
                                + "起動し直してください（自動でJIT起動し、"
                                + "スクリプトも自動で適用されます）。"
                                + "自動有効化はそのままです")
            }
            enableTimeoutWatchdog = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + limit,
                                          execute: timeout)
        }
        if command != .enable {
            let overall = DispatchWorkItem { [weak self] in
                guard let self, !self.finished else { return }
                self.ext?._kill(9)
                self.finish(ok: false,
                            message: "時間切れです。AppNextVPN／LocalDevVPNと"
                                + "ネットワークを確認してください")
            }
            overallWatchdog = overall
            DispatchQueue.main.asyncAfter(deadline: .now() + 600,
                                          execute: overall)
        }
    }

    func cancel() {
        guard running else { return }
        ext?._kill(9)
        finish(ok: false, message: "中止しました")
    }

    // MARK: - Events

    private var suppressedLogCounts: [String: Int] = [:]

    /// Aggregate repetitive script lines host-side too (defense in
    /// depth; the helper already aggregates). The screen must never
    /// fill with log spam (2026-12-12 video).
    private func appendLog(_ rawMessage: String) {
        // Raw attach_response register dumps filled the screen
        // (2026-12-13 video); keep one short line instead.
        let message = rawMessage.contains("attach_response")
            ? "デバッガが接続しました（attach_response）"
            : rawMessage.count > 160
                ? String(rawMessage.prefix(160)) + "…"
                : rawMessage
        let key: String?
        if message.contains("Failed to extract registers") {
            key = "registers"
        } else if message.hasPrefix("Handling signal") {
            key = "signal"
        } else {
            key = nil
        }
        if let key {
            let count = (suppressedLogCounts[key] ?? 0) + 1
            suppressedLogCounts[key] = count
            if count > 3 {
                // Update a single aggregate line in place.
                let summary = "（繰り返しログを集約中: "
                    + "シグナル処理 \(suppressedLogCounts["signal"] ?? 0) 回、"
                    + "レジスタ抽出失敗 "
                    + "\(suppressedLogCounts["registers"] ?? 0) 回）"
                if let idx = logLines.lastIndex(where: {
                    $0.hasPrefix("（繰り返しログを集約中")
                }) {
                    if count % 100 == 0 { logLines[idx] = summary }
                } else {
                    logLines.append(summary)
                }
                return
            }
        }
        logLines.append(message)
        if logLines.count > 30 {
            logLines.removeFirst(logLines.count - 30)
        }
    }

    func handleEvent(json: String) {
        firstEventWatchdog?.cancel()
        firstEventWatchdog = nil
        guard let data = json.data(using: .utf8),
              let event = (try? JSONSerialization.jsonObject(with: data))
                  as? [String: Any] else { return }
        switch event["type"] as? String {
        case "stage":
            fraction = (event["fraction"] as? NSNumber)?.doubleValue
            stageText = Self.stageLabel(event["stage"] as? String ?? "",
                                        status: event["status"] as? String)
        case "log":
            if let message = event["message"] as? String {
                appendLog(message)
            }
        case "loopDetected":
            // The script is spinning on signal handling without
            // extracting registers, or the debug connection
            // dropped (NotConnected): nobody answered the brk
            // protocol. Stop the helper instead of letting it
            // loop, but do NOT turn auto-enable off permanently
            // (2026-12-13 video): the usual cause is timing --
            // the script ran while no JIT guest was starting --
            // so the next guest launch can succeed. Guidance
            // names the concrete next step.
            ext?._kill(9)
            let reason = event["reason"] as? String ?? ""
            let detail = reason == "notConnected"
                ? "デバッグ接続が切れました（NotConnected）。"
                  + "ゲスト側のJIT割り当て（brk）が始まる前に"
                  + "接続が落ちています。"
                : "ゲスト側がJIT割り当て（brk）に応答しませんでした"
                  + "（レジスタ取得失敗が続いたため停止）。"
            finish(ok: false,
                   message: "JIT取得に失敗しました。" + detail
                       + "TXM搭載機では、ゲストアプリの起動と同時に"
                       + "スクリプトが動く必要があります。ゲストアプリを"
                       + "起動し直してください（自動でJIT起動し、"
                       + "スクリプトも自動で適用されます）。"
                       + "自動有効化はそのままです（次回も再試行します）。"
                       + "JITなしで起動することもできます")
        case "result":
            let ok = (event["ok"] as? NSNumber)?.boolValue == true
            if ok {
                let readiness = event["readiness"] as? String
                finish(ok: true, message: readiness == "ready"
                    ? "準備完了：DDIはマウント済みで、JITを有効化できます"
                    : "完了しました。このままアプリを起動してください")
            } else {
                var message = (event["reason"] as? String)
                    ?? (event["error"] as? String)
                    ?? "失敗しました"
                if (event["readiness"] as? String) == "unreachable" {
                    message += "\nAppNextVPN（WireGuard）かLocalDevVPNがオンか、Wi-Fiに接続して"
                        + "いるか確認してください。Wi-Fiがない場合は"
                        + "モバイルデータ通信をオンにしてVPNを"
                        + "接続し、機内モードをオンにしてから戻って"
                        + "ください"
                }
                finish(ok: false, message: message)
            }
        default:
            break
        }
    }

    private static func stageLabel(_ stage: String,
                                   status: String?) -> String {
        switch stage {
        case "checkingReachability":
            return "デバイスへの到達性を確認しています…"
        case "checkingDDI":
            return "Developer Disk Imageを確認しています…"
        case "downloadingDDI":
            return status.map { "DDIをダウンロード中: \($0)" }
                ?? "DDIをダウンロードしています…"
        case "mountingDDI":
            return "DDIをマウントしています…"
        case "verifyingDDI":
            return "DDIのマウントを検証しています…"
        case "ready":
            return "準備完了"
        default:
            return "処理しています…"
        }
    }

    private func finish(ok: Bool, message: String) {
        finished = true
        running = false
        if ok, currentCommand == .enable {
            sessionEnabled = true
            lastFailure = ""
            debugged = Self.isDebugged
            // First success turns on automatic enable from the
            // next launch, automatic JIT guest launches and
            // automatic script placement (2026-12-12 / 12-13).
            if !autoEnable { autoEnable = true }
            LCUtils.appGroupUserDefault.set(
                true, forKey: "AppNextJITAutoGuestLaunch")
            LCUtils.appGroupUserDefault.set(
                7, forKey: "LCJITEnablerType")
            installBundledScriptAutomatically()
        } else if !ok, currentCommand == .enable {
            // Keep the failure visible in the status line; a stale
            // CS_DEBUGGED must not mask it. Retry stays possible:
            // autoEnable is left as the user set it.
            lastFailure = message
        }
        appendDiagnostic(
            (ok ? "成功" : "失敗")
            + (enablePurpose.isEmpty ? "" : "（\(enablePurpose)）")
            + ": " + message)
        currentCommand = nil
        stageText = ""
        fraction = nil
        resultText = (ok ? "✅ " : "⚠️ ") + message
        firstEventWatchdog?.cancel()
        overallWatchdog?.cancel()
        enableTimeoutWatchdog?.cancel()
        firstEventWatchdog = nil
        overallWatchdog = nil
        enableTimeoutWatchdog = nil
        listener?.invalidate()
        listener = nil
        launch = nil
        refreshPreflight()
    }
}

// Classic-transport event sink. The protocol is declared in
// LivePlugInServer.h so the Objective-C helper can call it.
extension AppNextJITCoordinator: NSXPCListenerDelegate,
                                 AppNextJITHelperEvents {
    nonisolated func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        newConnection.exportedInterface = NSXPCInterface(
            with: AppNextJITHelperEvents.self)
        newConnection.exportedObject = self
        newConnection.resume()
        return true
    }

    nonisolated func jitEvent(_ json: String) {
        Task { @MainActor in self.handleEvent(json: json) }
    }
}

// MARK: - View (inserted into AppNextSignView)

/// AppNextVPN / AppNextDNS box, shared by the JIT menu,
/// the bottom of Settings, and reachable from the store
/// start wizard guidance. Export + instructions only; the
/// answering server is started on appear.
struct AppNextVPNBoxView: View {
    @StateObject private var jit = AppNextJITCoordinator.shared
    @State private var vpnConfURL: URL?
    @State private var sharingVPNConf = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("AppNextVPN＋AppNextDNS（AdGuard併用）")
                .font(.headline)
            Text(AppNextDirect.shared.statusLine)
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            Text("Wi-Fiに接続している間は、VPN不要モード"
                 + "（直接接続）でAppNextVPNをオフにしても"
                 + "リフレッシュ／インストール／JITを試せます。"
                 + "この間はAdGuardのローカルVPNとも"
                 + "競合しません。モバイルデータだけ・"
                 + "機内モードでは使えないので、その場合は"
                 + "下のAppNextVPNを使ってください。"
                 + "内蔵AppNextStore側のリフレッシュは"
                 + "まだVPN経路です。")
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("LocalDevVPNがApp Storeから消えた代替です。"
                 + "①下のボタンでAppNextVPN.confを書き出す "
                 + "②無料のWireGuardアプリで読み込む"
                 + "（＋→ファイルまたはアーカイブから作成） "
                 + "③WireGuardでAppNextVPNをオンにする "
                 + "④AppNextに戻ってJIT有効化。"
                 + "（既にAppNextVPNを入れた人は、"
                 + "設定が変わったので書き出し直して"
                 + "WireGuardで入れ替えてください）"
                 + "WireGuardアプリ自体は同梱していません。"
                 + "LocalDevVPNが入っている場合はそちらでも"
                 + "使えます。AppNextを開いている間だけ"
                 + "AppNextがVPNの応答をします。"
                 + "通常の通信はVPNを通りません。"
                 + "iOSはVPNを1つしか同時に使えないため、"
                 + "AdGuardのローカルVPNとは併用できません。"
                 + "代わりにDNS方式にしました："
                 + "AppNextVPN.confにはAdGuard DNSを設定済みで、"
                 + "VPNオン中も広告ブロックDNSが効きます。"
                 + "さらに下のAppNextDNSプロファイル"
                 + "（暗号化DNS）を入れると、VPNオン／オフ"
                 + "どちらでもAdGuard DNSが効きます"
                 + "（設定→一般→VPNとデバイス管理で"
                 + "インストールし、DNSで選択。"
                 + "AdGuardアプリのローカルVPNはオフに"
                 + "してください。Safariのコンテンツブロッカーは"
                 + "そのまま使えます。AdGuardアプリの"
                 + "カスタムフィルターはDNS方式には"
                 + "適用されません）。")
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !jit.vpnServerText.isEmpty {
                Text(jit.vpnServerText)
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Button("AppNextVPN.confを書き出す") {
                    if let url = jit.writeAppNextVPNConfig() {
                        vpnConfURL = url
                        sharingVPNConf = true
                    }
                }
                Button("VPNサーバーを開始") {
                    jit.startAppNextVPNServerIfNeeded(manual: true)
                }
            }
            .font(.footnote)
            Button("AppNextDNSプロファイルを書き出す") {
                if let url = jit.writeAppNextDNSProfile() {
                    vpnConfURL = url
                    sharingVPNConf = true
                }
            }
            .font(.footnote)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(10)
        .sheet(isPresented: $sharingVPNConf) {
            if let vpnConfURL {
                AppNextShareSheet(url: vpnConfURL)
            }
        }
    }
}

/// Full-screen AppNextVPN page (Settings bottom entry).
struct AppNextVPNView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                AppNextVPNBoxView()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("AppNextVPN")
        .tint(Color(red: 0, green: 122.0 / 255.0, blue: 1))
        .onAppear {
            AppNextJITCoordinator.shared
                .startAppNextVPNServerIfNeeded()
            AppNextJITCoordinator.shared.refreshPreflight()
        }
    }
}

struct AppNextJITSection: View {
    @StateObject private var jit = AppNextJITCoordinator.shared
    @State private var guests: [AppNextJITCoordinator.GuestApp] = []
    @State private var importingPairing = false
    @State private var importingScript = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(AppNextJITCoordinator.isAppNext2Container
                     ? "JIT有効化（内蔵JIT）"
                     : "JIT有効化（内蔵StikJIT）")
                .font(.title3)
                .fontWeight(.bold)
            VStack(alignment: .leading, spacing: 12) {
                Text(jit.statusText)
                    .font(.headline)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("対象は署名して入れたアプリ（get-task-allow付き）だけです。"
                     + "1度有効化したら次回から自動で有効化し、"
                     + "「JITで起動」をONにしたアプリだけ自動でJIT起動し、OFFのアプリや入れたばかりのアプリは通常起動します。"
                     + "スクリプト（universal.js）も自動で配置します。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Picker("署名して入れたアプリ", selection: $jit.selectedTarget) {
                    Text("このAppNext").tag("host")
                    AppNextSlotLabel(slot: "2").tag("appnext2")
                    AppNextSlotLabel(slot: "3").tag("appnext3")
                    Text("Macで有効化").tag("mac")
                }
                .pickerStyle(.inline)
                if jit.selectedTarget == "host" {
                    if guests.isEmpty {
                        Text("スクリプト割り当て先ゲストが見つかりません"
                             + "（対象選択ではありません。ゲスト起動時に"
                             + "自動で接続します）")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    } else {
                        Text("下はスクリプト割り当て専用です"
                             + "（JIT対象の選択ではありません）。")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        Picker("対象ゲスト（スクリプト割り当て専用）",
                               selection: $jit.selectedGuest) {
                            Text("指定なし").tag("")
                            ForEach(guests) { guest in
                                Text(guest.name).tag(guest.name)
                            }
                        }
                        .font(.footnote)
                    }
                    Picker("スクリプト", selection: $jit.scriptChoice) {
                        Text("universal（標準）").tag("universal")
                        Text(jit.customScriptName.isEmpty
                             ? "カスタム（未取込）"
                             : "カスタム: \(jit.customScriptName)")
                            .tag("custom")
                    }
                    .font(.footnote)
                    HStack(spacing: 12) {
                        Button("スクリプトを取り込む") {
                            importingScript = true
                        }
                        Button("対象ゲストに割り当て") {
                            jit.assignScriptToSelectedGuest()
                        }
                        .disabled(jit.selectedGuest.isEmpty)
                    }
                    .font(.footnote)
                } else if jit.selectedTarget == "mac" {
                    Text("MacのAppNext Loaderを開き、USBまたはWi-Fiで"
                         + "このiPadに接続して「JITを有効化」を実行してください。"
                         + "対象は署名して入れたアプリだけが表示されます。"
                         + "信頼の通知が来ないとき: ①すでに信頼済みなら"
                         + "通知は出ないのが正常です。②USB接続＋ロック解除＋"
                         + "MacのFinderでiPadを選ぶと信頼ダイアログが出ます。"
                         + "③「信頼しない」を押した場合や出ない場合は、"
                         + "設定＞一般＞転送またはiPadをリセット＞リセット＞"
                         + "位置情報とプライバシーをリセット→再接続してください。"
                         + "④MacでLoaderが開けない場合は右クリック→開く／"
                         + "設定＞プライバシーとセキュリティ＞このまま開く。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("別コンテナへのJITは、そのコンテナ側のStikDebugから"
                         + "付けます（本体から直接付けると自己アタッチで"
                         + "固まるため）。下のボタンで開いてください。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 12) {
                    Button("ペアリングファイルを選んで配置") {
                        importingPairing = true
                    }
                    Button("準備状態を再確認") { jit.refreshPreflight() }
                }
                .font(.footnote)
                Button {
                    switch jit.selectedTarget {
                    case "appnext2":
                        jit.openContainer("appnext2", label: "AppNext")
                    case "appnext3":
                        jit.openContainer("appnext3", label: "AppNext")
                    case "mac":
                        jit.resultText = "MacのAppNext Loaderで"
                            + "「JITを有効化」を実行してください。"
                    default:
                        jit.run(.enable,
                                scriptBase64: jit.resolvedScriptBase64(
                                    appName: jit.selectedGuest.isEmpty
                                        ? nil : jit.selectedGuest),
                                purpose: jit.selectedGuest.isEmpty
                                    ? "設定メニュー" : jit.selectedGuest)
                    }
                } label: {
                    Text(jit.selectedTarget == "host" ? "JITを有効化（デバッガ接続・ゲスト起動待ち）" : "対象を開く")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color(red: 0, green: 122.0 / 255.0, blue: 1))
                .disabled(jit.running)
                if !jit.preflightText.isEmpty {
                    Text(jit.preflightText)
                        .font(.footnote)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Toggle(isOn: $jit.autoEnable) {
                    Text("1度有効化したら次から自動（JITで起動をONにしたアプリだけ）")
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !jit.builtInEnablerSelected {
                    Button("ゲスト起動時のJIT取得をAppNext内蔵JITにする") {
                        jit.selectBuiltInEnabler()
                    }
                    .font(.footnote)
                    .disabled(jit.running)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Button("準備状態を確認") { jit.run(.prepare) }
                        .disabled(jit.running)
                    Button("DDIキャッシュをリセット") { jit.run(.reset) }
                        .disabled(jit.running)
                    if jit.running {
                        Button("中止", role: .destructive) { jit.cancel() }
                    }
                }
                .font(.footnote)
                .frame(maxWidth: .infinity, alignment: .leading)
                Toggle(isOn: $jit.forceScript) {
                    Text("TXM検出を省略してスクリプトを強制実行")
                        .font(.footnote)
                }
                .disabled(jit.running)
                if jit.running {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(jit.stageText.isEmpty
                             ? "処理しています…" : jit.stageText)
                            .font(.footnote)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let fraction = jit.fraction {
                        ProgressView(value: min(max(fraction, 0), 1))
                            .progressViewStyle(.linear)
                    }
                    Text("デバッガ接続後は、JITで起動する設定の"
                         + "ゲストアプリを起動してください。アプリ側の"
                         + "JIT割り当てが始まるとスクリプトが完了します。"
                         + "割り当てが始まらない場合は時間切れで"
                         + "失敗表示になり、再試行できます"
                         + "（待機中と失敗は区別して表示します）")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !jit.resultText.isEmpty {
                    Text(jit.resultText)
                        .font(.footnote)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !jit.logLines.isEmpty {
                    // One Text for the whole log: per-line ForEach
                    // with offset identity reused views as lines
                    // shifted and the text overlapped on device
                    // (1.3.8 video).
                    Text(jit.logLines.suffix(8).joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !jit.diagnosticText.isEmpty {
                    Text("診断ログ（JIT・直近）")
                        .font(.footnote)
                        .fontWeight(.bold)
                    Text(jit.diagnosticText
                        .components(separatedBy: "\n")
                        .suffix(12).joined(separator: "\n"))
                        .font(.system(.caption2, design: .monospaced))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground))
            .cornerRadius(10)
            Text("AppNextVPN（WireGuard）かLocalDevVPNをオンにし、"
                 + "ペアリングファイルがある状態で"
                 + "使います。StikDebugを開かずにJITを付けます。"
                         + "TXM搭載機では、ゲストアプリの起動と同時に"
                 + "スクリプトが動く必要があります。1度有効化"
                 + "すれば、次回から「JITで起動」をONにしたアプリは自動でJIT起動し、"
                 + "スクリプトも自動で配置・適用されます"
                 + "（入れたばかりでONにしていないアプリは通常起動します）。"
                 + "アプリ設定で「JITで起動」をオフにしたアプリは、"
                 + "自動でオンに戻らず通常起動します。"
                 + "ゲスト側がbrk"
                 + "プロトコルに対応していないアプリには後付け"
                 + "できません。TXM強制実行は通常オフのままで"
                 + "大丈夫です。")
                .font(.footnote)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            AppNextVPNBoxView()

        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fileImporter(isPresented: $importingPairing,
                      allowedContentTypes: [.propertyList, .data]) { result in
            if case .success(let url) = result {
                jit.installPairingFile(from: url)
            }
        }
        .fileImporter(isPresented: $importingScript,
                      allowedContentTypes: [
                          UTType(filenameExtension: "js") ?? .data,
                          .plainText]) { result in
            if case .success(let url) = result {
                jit.installCustomScript(from: url)
            }
        }
        .onAppear {
            guests = AppNextJITCoordinator.guestApps()
            jit.seedBuiltInEnablerIfNeeded()
            jit.startAppNextVPNServerIfNeeded()
            jit.refreshPreflight()
            jit.startStatusPolling()
            jit.autoEnableIfNeeded()
        }
        .onDisappear { jit.stopStatusPolling() }
    }
}

