//
//  AppNextDirect.swift
//  VPN不要モード（直接接続）: on-device lockdownd /
//  RemotePairing reachability without a loopback VPN.
//
//  Technique (implemented from the public description in
//  zhosix/ldprobe's README; no code copied -- that PoC is
//  AGPL-3.0): on iOS 26.4+/27 a sandboxed app can reach its
//  own lockdownd (TCP 62078) with no VPN when a locally
//  deliverable, non-loopback, non-point-to-point IPv4
//  interface exists (Wi-Fi en0, or Personal Hotspot
//  bridge100). The socket is dual-stack IPv6 with an
//  IPv4-mapped destination (::ffff:<interface IPv4>) and
//  IPV6_BOUND_IF=lo0, which sidesteps the sandbox's local
//  port-62078 rule while the source address stays the
//  interface address lockdownd's peer check accepts.
//  QueryType then answers com.apple.mobile.lockdown.
//  This does not bypass pairing: a valid pairing record is
//  still required for every privileged service.
//
//  AppNext use: a small TCP relay on 127.0.0.1 (fixed port
//  51821, ephemeral fallback) forwards to the device's
//  RemotePairing daemon (49152) over that direct socket.
//  The host signing engine points minimuxer at the relay
//  (remote-server mode) and the JIT helper points StikJIT's
//  Configuration at it, so refresh/install/JIT can run
//  with AppNextVPN off while Wi-Fi (or hotspot) is up.
//  The VPN path stays as the fallback and is preferred
//  when a tunnel is already up (proven path first).
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif

final class AppNextDirect: @unchecked Sendable {
    static let shared = AppNextDirect()

    /// Relay listen port. Fixed so the built-in store's
    /// connection settings could also be pointed at it by
    /// hand; falls back to an ephemeral port when busy.
    static let preferredRelayPort: UInt16 = 51821
    static let lockdownPort: UInt16 = 62078
    static let remotePairingPort: UInt16 = 49152

    struct Candidate: Equatable {
        let name: String
        let ip: String
        var label: String {
            if name == "en0" { return "Wi-Fi（en0 \(ip)）" }
            if name.hasPrefix("bridge") || name.hasPrefix("ap") {
                return "テザリング（\(name) \(ip)）"
            }
            return "\(name)（\(ip)）"
        }
    }

    private let lock = NSLock()
    private var cachedCandidate: Candidate?
    private var cachedReachable = false
    private var cachedRPReachable = false
    private var cachedAt = Date.distantPast
    private var statusLineCache =
        "VPN不要モード（直接接続）: 未確認"
    private var relayFD: Int32 = -1
    private var relayPortValue: UInt16 = 0
    private var relayCandidate: Candidate?

    /// Last probe result line, safe to read from any thread
    /// (preflight builds its text synchronously).
    var statusLine: String {
        lock.lock(); defer { lock.unlock() }
        return statusLineCache
    }

    var isReachableCached: Bool {
        lock.lock(); defer { lock.unlock() }
        return cachedReachable
            && Date().timeIntervalSince(cachedAt) < 120
    }

    // MARK: - Interface enumeration

    /// Locally deliverable IPv4 interfaces that can source
    /// the direct connection: Wi-Fi first, then the hotspot
    /// bridge, then other wired/other interfaces. Tunnels
    /// (utun/ipsec), cellular point-to-point (pdp_ip*),
    /// AWDL/LLW and loopback are excluded -- the technique
    /// does not work over them.
    static func candidates() -> [Candidate] {
        var result: [Candidate] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else {
            return result
        }
        defer { freeifaddrs(ifaddr) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard flags & IFF_UP != 0,
                  flags & IFF_LOOPBACK == 0,
                  flags & IFF_POINTOPOINT == 0,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET),
                  let namePtr = current.pointee.ifa_name
            else { continue }
            let name = String(cString: namePtr)
            let lower = name.lowercased()
            if lower.hasPrefix("utun") || lower.hasPrefix("ipsec")
                || lower.hasPrefix("pdp") || lower.hasPrefix("awdl")
                || lower.hasPrefix("llw") || lower.hasPrefix("pktap")
                || lower.hasPrefix("lo") {
                continue
            }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                              &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let ip = String(cString: host)
            guard !ip.hasPrefix("127."), !ip.hasPrefix("169.254.")
            else { continue }
            result.append(Candidate(name: name, ip: ip))
        }
        func rank(_ c: Candidate) -> Int {
            if c.name == "en0" { return 0 }
            if c.name.hasPrefix("bridge") || c.name.hasPrefix("ap") {
                return 1
            }
            return 2
        }
        return result.sorted {
            (rank($0), $0.name) < (rank($1), $1.name)
        }
    }

    // MARK: - Direct socket

    /// Open a TCP connection to this device's own service
    /// port over the direct (VPN-free) path. Returns a
    /// blocking fd, or -1. Caller closes.
    static func connectDirect(candidateIP: String, port: UInt16,
                              timeoutMs: Int32 = 900) -> Int32 {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                   socklen_t(MemoryLayout<Int32>.size))
        var v6Only: Int32 = 0
        setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only,
                   socklen_t(MemoryLayout<Int32>.size))
        var loIndex = if_nametoindex("lo0")
        if loIndex != 0 {
            setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &loIndex,
                       socklen_t(MemoryLayout<UInt32>.size))
        }
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_port = port.bigEndian
        let mapped = "::ffff:\(candidateIP)"
        guard mapped.withCString({
            inet_pton(AF_INET6, $0, &address.sin6_addr)
        }) == 1 else {
            close(fd)
            return -1
        }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let rc = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0,
                        socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if rc != 0 {
            guard errno == EINPROGRESS || errno == EWOULDBLOCK
            else {
                close(fd)
                return -1
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT),
                             revents: 0)
            guard poll(&pfd, 1, timeoutMs) > 0 else {
                close(fd)
                return -1
            }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error,
                             &length) == 0, error == 0 else {
                close(fd)
                return -1
            }
        }
        _ = fcntl(fd, F_SETFL, flags)
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    /// lockdownd QueryType over the direct path. True only
    /// when the framed plist answer names the lockdown
    /// service, so a stray listener cannot fake it.
    static func probeLockdown(candidate: Candidate) -> Bool {
        let fd = connectDirect(candidateIP: candidate.ip,
                               port: lockdownPort)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
            + "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
            + "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
            + "<plist version=\"1.0\"><dict><key>Request</key>"
            + "<string>QueryType</string></dict></plist>"
        let body = Data(xml.utf8)
        var length = UInt32(body.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(body)
        let sent = frame.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < frame.count {
                let n = send(fd, base.advanced(by: offset),
                             frame.count - offset, 0)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        guard sent else { return false }
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(1.2)
        while Date() < deadline, received.count < 65536 {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN),
                             revents: 0)
            guard poll(&pfd, 1, 300) > 0 else { continue }
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            received.append(buffer, count: n)
            if received.range(
                of: Data("com.apple.mobile.lockdown".utf8)) != nil {
                return true
            }
        }
        return received.range(
            of: Data("com.apple.mobile.lockdown".utf8)) != nil
    }

    static func probeRemotePairing(candidate: Candidate) -> Bool {
        let fd = connectDirect(candidateIP: candidate.ip,
                               port: remotePairingPort,
                               timeoutMs: 700)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    // MARK: - Probe + relay lifecycle

    /// Probe candidates (background-safe, blocking) and
    /// update the cached status. Returns the reachable
    /// candidate, if any. Results are cached for 30s
    /// unless forced.
    @discardableResult
    func probe(force: Bool = false) -> Candidate? {
        lock.lock()
        let fresh = Date().timeIntervalSince(cachedAt) < 30
        let cached = cachedCandidate
        let reachable = cachedReachable
        lock.unlock()
        if fresh, !force {
            return reachable ? cached : nil
        }
        var found: Candidate?
        var rpOK = false
        for candidate in Self.candidates().prefix(3) {
            if Self.probeLockdown(candidate: candidate) {
                found = candidate
                rpOK = Self.probeRemotePairing(candidate: candidate)
                break
            }
        }
        lock.lock()
        cachedCandidate = found
        cachedReachable = found != nil
        cachedRPReachable = rpOK
        cachedAt = Date()
        if let found {
            statusLineCache =
                "✅ VPN不要モード（直接接続）: \(found.label) で"
                + "lockdownd到達OK"
                + (rpOK ? "・RemotePairing到達OK" : "")
                + "。AppNextVPNをオフにしても"
                + "リフレッシュ／インストール／JITを試せます"
                + "（AdGuardのローカルVPNとも競合しません）"
        } else if Self.candidates().isEmpty {
            statusLineCache =
                "VPN不要モード（直接接続）: 使える"
                + "インターフェースがありません。Wi-Fiに接続するか"
                + "テザリングをオンにしてください"
                + "（モバイルデータだけ・機内モードでは使えません。"
                + "その場合はAppNextVPNを使ってください）"
        } else {
            statusLineCache =
                "VPN不要モード（直接接続）: lockdowndに"
                + "届きませんでした。Wi-Fi接続を確認するか、"
                + "AppNextVPNを使ってください"
        }
        lock.unlock()
        return found
    }

    /// Refresh the cached status in the background, then
    /// run `done` on the main actor (preflight re-render).
    func refreshInBackground(done: @escaping @MainActor () -> Void) {
        Task.detached(priority: .utility) { [weak self] in
            _ = self?.probe()
            await MainActor.run { done() }
        }
    }

    /// Ensure the relay is listening and return its port,
    /// or nil when the direct path is unreachable. Blocking
    /// probe included; call from a background context.
    func ensureRelay() -> UInt16? {
        guard let candidate = probe() else { return nil }
        lock.lock()
        if relayFD >= 0, relayCandidate == candidate {
            let port = relayPortValue
            lock.unlock()
            return port
        }
        if relayFD >= 0 {
            close(relayFD)
            relayFD = -1
            relayPortValue = 0
            relayCandidate = nil
        }
        lock.unlock()

        for wanted in [Self.preferredRelayPort, 0] as [UInt16] {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            var reuse: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse,
                       socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = wanted.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let bound = withUnsafePointer(to: &address) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self,
                                      capacity: 1) {
                    bind(fd, $0,
                         socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, listen(fd, 16) == 0 else {
                close(fd)
                continue
            }
            var actual = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &actual) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self,
                                      capacity: 1) {
                    getsockname(fd, $0, &length)
                }
            }
            let port = UInt16(bigEndian: actual.sin_port)
            lock.lock()
            relayFD = fd
            relayPortValue = port
            relayCandidate = candidate
            lock.unlock()
            let upstreamIP = candidate.ip
            Thread.detachNewThread {
                Self.acceptLoop(listenFD: fd, upstreamIP: upstreamIP)
            }
            return port
        }
        return nil
    }

    private static func acceptLoop(listenFD: Int32,
                                   upstreamIP: String) {
        while true {
            var clientAddr = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(
                to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self,
                                      capacity: 1) {
                    accept(listenFD, $0, &length)
                }
            }
            if client < 0 {
                if errno == EINTR { continue }
                return
            }
            Thread.detachNewThread {
                relay(clientFD: client, upstreamIP: upstreamIP)
            }
        }
    }

    private static func relay(clientFD: Int32, upstreamIP: String) {
        let upstream = connectDirect(
            candidateIP: upstreamIP, port: remotePairingPort,
            timeoutMs: 3000)
        guard upstream >= 0 else {
            close(clientFD)
            return
        }
        defer {
            close(clientFD)
            close(upstream)
        }
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            var fds = [
                pollfd(fd: clientFD, events: Int16(POLLIN),
                       revents: 0),
                pollfd(fd: upstream, events: Int16(POLLIN),
                       revents: 0),
            ]
            let ready = poll(&fds, 2, 120_000)
            if ready <= 0 { return }
            for index in 0..<2 where fds[index].revents != 0 {
                let from = index == 0 ? clientFD : upstream
                let to = index == 0 ? upstream : clientFD
                let n = recv(from, &buffer, buffer.count, 0)
                if n <= 0 { return }
                var offset = 0
                while offset < n {
                    let sent = buffer.withUnsafeBytes { raw in
                        send(to,
                             raw.baseAddress!.advanced(by: offset),
                             n - offset, 0)
                    }
                    if sent <= 0 { return }
                    offset += sent
                }
            }
        }
    }
}
