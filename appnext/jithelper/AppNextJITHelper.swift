//
//  AppNextJITHelper.swift
//  Built-in StikJIT helper, compiled into the existing LiveProcess
//  app extension (no new appex, no new App ID).
//
//  transform.py copies this file into the upstream tree's
//  LiveProcess/ folder, which is a PBXFileSystemSynchronizedRootGroup,
//  so it joins the LiveProcess target without pbxproj source entries.
//  The target's deployment target stays iOS 15.0 (multitask guest
//  apps and guest extensions must keep working on older systems);
//  StikJIT.xcframework (minimum iOS 17.4) is weak-linked into
//  LiveProcess only and embedded at the host app's Frameworks/ level,
//  where the appex rpath (@executable_path/../../Frameworks) finds
//  it. Every StikJIT use below is behind #available(iOS 17.4, *).
//  If swiftc refuses to import a 17.4 module into a 15.0 target in
//  CI, compile this same file standalone as a 17.4 dylib and dlopen
//  it from LivePlugIn.m instead: the @_cdecl entry point and the
//  JSON wire format are deliberately C-only so both shapes work.
//
//  Wire format (JSON, UTF-8):
//    request:  {"command":"prepare"|"enable"|"reset",
//               "targetPID":123,                  // enable only
//               "pairingDataBase64":"...",        // prepare/enable
//               "forceScript":false,              // enable only
//               "scriptBase64":"..."}             // enable only,
//             guest's own JIT launch script; absent = universal
//    progress: {"type":"stage","stage":"checkingReachability"}
//              {"type":"stage","stage":"downloadingDDI",
//               "fraction":0.5,"status":"..."}
//              {"type":"log","message":"..."}
//    result:   {"ok":true}
//              {"ok":true,"readiness":"ready"}
//              {"ok":false,"readiness":"unreachable","reason":"..."}
//              {"ok":false,"error":"..."}
//
//  The pairing file is a secret: it is written to an extension-local
//  temporary file with complete file protection, never logged, and
//  deleted as soon as the operation returns.
//
//  StikJIT is MPL-2.0 (github.com/StikDebug/StikJIT). The framework
//  is embedded unmodified; see appnext/jit/README.md.
//

import Foundation
#if canImport(StikJIT)
import StikJIT
#endif

/// Progress sink handed in from Objective-C. Called synchronously on
/// StikJIT's blocking call stack; the ObjC side forwards each line to
/// the host over XPC and must not block for long.
public typealias AppNextJITProgressCallback =
    @convention(c) (UnsafePointer<CChar>?) -> Void

private final class ProgressSink: @unchecked Sendable {
    let callback: AppNextJITProgressCallback?
    init(_ callback: AppNextJITProgressCallback?) {
        self.callback = callback
    }
    func send(_ object: [String: Any]) {
        guard let callback,
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        text.withCString { callback($0) }
    }

    // The universal script can spin on signal handling when the
    // target does not answer the brk protocol: on device it emitted
    // "Failed to extract registers: tid=null, pc=null, x16=null" and
    // "Handling signal <n>" hundreds of thousands of times, flooding
    // the JIT screen (2026-12-12 video). Aggregate repetitive lines
    // here at the source, and report a loop once the register
    // failures pass a threshold so the host can stop the helper
    // instead of letting it spin (and never auto-retry into it).
    private var suppressed: [String: Int] = [:]
    private var registerFailures = 0
    private var notConnected = 0
    private var loopReported = false
    private var lastSummaryAt = Date.distantPast

    private func repetitionKey(_ message: String) -> String? {
        if message.contains("Failed to extract registers") {
            return "registers"
        }
        if message.hasPrefix("Handling signal") {
            return "signal"
        }
        return nil
    }

    func log(_ rawMessage: String) {
        // Raw attach_response register dumps filled the JIT
        // screen (2026-12-13 video); forward one short line.
        let message = rawMessage.contains("attach_response")
            ? "デバッガが接続しました（attach_response）"
            : rawMessage.count > 160
                ? String(rawMessage.prefix(160)) + "…"
                : rawMessage
        // A dropped debug connection ("send_command: NotConnected")
        // never recovers inside this run: the script keeps
        // handling phantom signals with null registers (2026-12-13
        // video). Report it early so the host stops the helper
        // and the user can retry with a guest actually starting,
        // instead of waiting for 500 register failures.
        if message.contains("NotConnected") {
            notConnected += 1
            if notConnected >= 3, !loopReported {
                loopReported = true
                send(["type": "loopDetected",
                      "failures": registerFailures,
                      "reason": "notConnected"])
                return
            }
        }
        guard let key = repetitionKey(message) else {
            send(["type": "log", "message": message])
            return
        }
        let count = (suppressed[key] ?? 0) + 1
        suppressed[key] = count
        if key == "registers" {
            registerFailures += 1
            if registerFailures >= 50, !loopReported {
                loopReported = true
                send(["type": "loopDetected",
                      "failures": registerFailures,
                      "reason": "registers"])
                return
            }
        }
        // First few verbatim, then a summary at most every 5s.
        if count <= 3 {
            send(["type": "log", "message": message])
        } else if Date().timeIntervalSince(lastSummaryAt) > 5 {
            lastSummaryAt = Date()
            send(["type": "log",
                  "message": "（繰り返しログを集約中: "
                      + "シグナル処理 \(suppressed["signal"] ?? 0) 回、"
                      + "レジスタ抽出失敗 \(registerFailures) 回）"])
        }
    }
    func stage(_ name: String, fraction: Double? = nil,
               status: String? = nil) {
        var object: [String: Any] = ["type": "stage", "stage": name]
        if let fraction { object["fraction"] = fraction }
        if let status { object["status"] = status }
        send(object)
    }
}

private struct HelperError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

/// StikJIT's preparation/enablement APIs are synchronous and must run
/// one at a time, in order, on a dedicated serial queue (official
/// integration guide). The @_cdecl entry point blocks its caller
/// until the queued work finishes.
private let jitQueue = DispatchQueue(
    label: "com.kdt.livecontainer.appnextjit.helper")

/// Entry point called from LiveProcess (LivePlugIn.m / main.m).
/// Returns a malloc'd JSON result string; the caller frees it.
@_cdecl("AppNextJITRun")
public func AppNextJITRun(
    _ requestJSON: UnsafePointer<CChar>?,
    _ progress: AppNextJITProgressCallback?
) -> UnsafeMutablePointer<CChar>? {
    let sink = ProgressSink(progress)
    let result: [String: Any]
    if let requestJSON,
       let data = String(cString: requestJSON).data(using: .utf8),
       let request = (try? JSONSerialization.jsonObject(with: data))
           as? [String: Any] {
        result = jitQueue.sync { run(request: request, sink: sink) }
    } else {
        result = ["ok": false, "error": "invalid JIT request"]
    }
    let data = (try? JSONSerialization.data(withJSONObject: result))
        ?? Data("{\"ok\":false,\"error\":\"encode failed\"}".utf8)
    return strdup(String(decoding: data, as: UTF8.self))
}

private func run(request: [String: Any],
                 sink: ProgressSink) -> [String: Any] {
    guard #available(iOS 17.4, *) else {
        return ["ok": false,
                "error": "内蔵JITには iOS 17.4 以降が必要です"]
    }
    #if canImport(StikJIT)
    return runAvailable(request: request, sink: sink)
    #else
    return ["ok": false,
            "error": "StikJIT.framework がこのビルドに含まれていません"]
    #endif
}

#if canImport(StikJIT)
@available(iOS 17.4, *)
private func runAvailable(request: [String: Any],
                          sink: ProgressSink) -> [String: Any] {
    do {
        let command = request["command"] as? String ?? ""
        switch command {
        case "reset":
            try StikJIT.resetCachedDDI(at: ddiPaths())
            return ["ok": true]
        case "prepare", "enable":
            return try withPairingFile(request) { pairingURL in
                // VPN不要モード（直接接続）: the host relay
                // on 127.0.0.1 forwards to this device's
                // RemotePairing daemon over Wi-Fi/hotspot,
                // so point StikJIT at the relay instead of
                // the default tunnel endpoint 10.7.0.1:49152.
                let configuration: StikJIT.Configuration
                if let relayPort = (request["directRelayPort"]
                    as? NSNumber)?.uint16Value, relayPort > 0 {
                    configuration = StikJIT.Configuration(
                        deviceAddress: "127.0.0.1",
                        rsdPort: relayPort,
                        automaticallyDiscoverRSDPort: false)
                } else {
                    configuration = .default
                }
                if command == "prepare" {
                    let readiness = StikJIT.prepareDevice(
                        pairingFile: pairingURL,
                        paths: ddiPaths(),
                        configuration: configuration
                    ) { stage in
                        report(stage, sink: sink)
                    }
                    switch readiness {
                    case .ready(_):
                        return ["ok": true, "readiness": "ready"]
                    case .unreachable(let reason):
                        return ["ok": false,
                                "readiness": "unreachable",
                                "reason": reason]
                    case .preparationFailed(let reason):
                        return ["ok": false,
                                "readiness": "preparationFailed",
                                "reason": reason]
                    @unknown default:
                        return ["ok": false,
                                "error": "不明な準備状態です"]
                    }
                }
                guard let pid = (request["targetPID"] as? NSNumber)?
                        .int32Value, pid > 0 else {
                    throw HelperError(message: "対象PIDが不正です")
                }
                let forceScript =
                    (request["forceScript"] as? NSNumber)?.boolValue
                    ?? false
                // Script choice follows the guest, exactly like
                // the StikDebug flow: the guest's configured JIT
                // launch script (base64, as LiveContainer stores
                // it) when present, otherwise the universal
                // protocol. Running universal against an idle host
                // with no guest allocator answering the brk
                // protocol never completes on TXM hardware
                // (2026-12-13 video), so timing (guest starting)
                // and the matching script both matter.
                let script: StikJIT.Script
                if let base64 = request["scriptBase64"] as? String,
                   !base64.isEmpty {
                    guard let data = Data(base64Encoded: base64),
                          String(data: data, encoding: .utf8) != nil
                    else {
                        throw HelperError(
                            message: "JIT起動スクリプトが不正です。"
                                + "アプリ設定で選び直してください")
                    }
                    script = .customBase64(base64)
                } else {
                    script = .universal
                }
                try StikJIT.enableJIT(
                    targetPID: pid,
                    pairingFile: pairingURL,
                    ddiPaths: ddiPaths(),
                    configuration: configuration,
                    script: script,
                    forceScript: forceScript,
                    preparationProgress: { stage in
                        report(stage, sink: sink)
                    },
                    progress: { line in
                        sink.log(line)
                    })
                return ["ok": true]
            }
        default:
            throw HelperError(message: "不明なJITコマンド: \(command)")
        }
    } catch {
        return ["ok": false, "error": error.localizedDescription]
    }
}
#endif

#if canImport(StikJIT)
@available(iOS 17.4, *)
private func report(_ stage: StikJIT.PreparationStage,
                    sink: ProgressSink) {
    switch stage {
    case .checkingReachability:
        sink.stage("checkingReachability")
    case .checkingDDI:
        sink.stage("checkingDDI")
    case .downloadingDDI(let fraction, let status):
        sink.stage("downloadingDDI", fraction: fraction, status: status)
    case .mountingDDI(let fraction):
        sink.stage("mountingDDI", fraction: fraction)
    case .verifyingDDI:
        sink.stage("verifyingDDI")
    case .ready:
        sink.stage("ready")
    @unknown default:
        sink.stage("unknown")
    }
}

/// DDI cache lives in the helper extension's own Library, so it
/// survives between helper launches and is not shared with guests
/// (guest containers overwrite HOME; this branch runs before that).
@available(iOS 17.4, *)
private func ddiPaths() -> DDIPaths {
    let library = FileManager.default.urls(
        for: .libraryDirectory, in: .userDomainMask)[0]
    let dir = library.appendingPathComponent("StikJIT", isDirectory: true)
    try? FileManager.default.createDirectory(
        at: dir, withIntermediateDirectories: true)
    return DDIPaths.default(in: dir)
}
#endif

/// Materialize the pairing data the host sent over XPC into an
/// extension-local temporary file, run `body`, then delete it.
/// The data itself is never logged.
private func withPairingFile<T>(
    _ request: [String: Any],
    _ body: (URL) throws -> T
) throws -> T {
    guard let base64 = request["pairingDataBase64"] as? String,
          let data = Data(base64Encoded: base64), !data.isEmpty else {
        throw HelperError(message: "ペアリングファイルが渡されていません")
    }
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent(
            "appnext-jit-pairing-\(UUID().uuidString).plist")
    try data.write(to: url,
                   options: [.atomic, .completeFileProtection])
    defer { try? FileManager.default.removeItem(at: url) }
    return try body(url)
}
