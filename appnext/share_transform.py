"""Share-sheet deep-link conversion (AppNext 1.5.7).

Device report 2026-12-19: sharing a YouTube video to the LINE
guest handed LINE the raw youtube.com URL, and LINE answered
「接続できません」. The share extension now converts the shared
URL into a form the chosen guest can open:

- own-service links become that app's URL scheme
  (youtube/youtu.be -> youtube://, line.me -> line://,
  x.com status -> twitter://status, discord invite ->
  discord://invite, t.me -> tg://resolve, wa.me -> whatsapp://,
  instagram profile -> instagram://user, ...),
- foreign links to a messaging/social guest become a share-text
  deep link (LINE line://msg/text/, X twitter://post,
  Telegram tg://msg_url, WhatsApp whatsapp://send?text=)
  instead of an https URL the guest cannot open,
- anything else is passed through unchanged (universal links
  for the app's own domain keep working).

Recommendations get a local host -> bundle-ID table in front of
the associated-domain resolver, and matching tolerates the
trailing-"2" / team-suffix bundle IDs guests are installed
with. Plain-text shares are loaded too and routed the same way.
"""

SWIFT_HELPER = r'''

// MARK: - AppNext share link conversion (1.5.7)
// 共有URLを、選んだゲストが開ける形に変換する。別サービスの
// https URLをそのまま渡すとLINE等が「接続できません」で終わる
// ため、メッセージ系ゲストには共有テキスト形式で渡す。
enum AppNextShareLink {
    static func recommendedBundleIDs(for url: URL) -> [String] {
        guard let host = url.host?.lowercased() else { return [] }
        func isHost(_ names: [String]) -> Bool {
            names.contains { host == $0 || host.hasSuffix("." + $0) }
        }
        if isHost(["music.youtube.com"]) {
            return ["com.google.ios.youtubemusic",
                    "com.google.ios.youtube"]
        }
        if isHost(["youtube.com", "youtu.be", "youtube-nocookie.com"]) {
            return ["com.google.ios.youtube",
                    "com.google.ios.youtubemusic"]
        }
        if isHost(["line.me", "lin.ee"]) { return ["jp.naver.line"] }
        if isHost(["x.com", "twitter.com"]) {
            return ["com.atebits.Tweetie2"]
        }
        if isHost(["instagram.com"]) { return ["com.burbn.instagram"] }
        if isHost(["discord.com", "discord.gg", "discordapp.com"]) {
            return ["com.hammerandchisel.discord"]
        }
        if isHost(["t.me", "telegram.me", "telegram.org"]) {
            return ["ph.telegra.Telegraph"]
        }
        if isHost(["wa.me", "whatsapp.com"]) {
            return ["net.whatsapp.WhatsApp"]
        }
        if isHost(["messenger.com", "m.me"]) {
            return ["com.facebook.Messenger"]
        }
        if isHost(["facebook.com", "fb.com", "fb.watch"]) {
            return ["com.facebook.Facebook"]
        }
        if isHost(["twitch.tv"]) { return ["tv.twitch"] }
        if isHost(["spotify.com"]) { return ["com.spotify.client"] }
        if isHost(["tiktok.com"]) {
            return ["com.zhiliaoapp.musically"]
        }
        return []
    }

    private static func enc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(
            withAllowedCharacters: allowed) ?? s
    }

    private static func hostIs(_ url: URL, _ names: [String]) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return names.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    private static func pathParts(_ url: URL) -> [String] {
        url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
    }

    private static func queryValue(_ url: URL, _ name: String) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == name }?.value
    }

    /// Shared text (or a foreign URL as text) for messaging guests.
    static func shareTextURLString(text: String,
                                   targetBundleID: String) -> String? {
        let target = targetBundleID.lowercased()
        if target.hasPrefix("jp.naver.line") {
            return "line://msg/text/" + enc(text)
        }
        if target.hasPrefix("com.atebits.tweetie")
            || target.hasPrefix("com.twitter") {
            return "twitter://post?message=" + enc(text)
        }
        if target.hasPrefix("ph.telegra.telegraph")
            || target.hasPrefix("org.telegram") {
            return "tg://msg_url?url=" + enc(text)
        }
        if target.hasPrefix("net.whatsapp.whatsapp") {
            return "whatsapp://send?text=" + enc(text)
        }
        return nil
    }

    static func launchURLString(shared url: URL,
                                targetBundleID: String) -> String {
        let target = targetBundleID.lowercased()
        let parts = pathParts(url)
        let original = url.absoluteString

        // LINE
        if target.hasPrefix("jp.naver.line") {
            if hostIs(url, ["line.me"]) {
                // /R/ti/p/<id>, /ti/p/<id>, /R/ti/g/<id>
                if let ti = parts.firstIndex(of: "ti"),
                   ti + 2 < parts.count {
                    return "line://ti/\(parts[ti + 1])/\(parts[ti + 2])"
                }
                if parts.contains("msg"), parts.contains("text"),
                   let text = queryValue(url, "text") ?? url.query {
                    return "line://msg/text/" + enc(text)
                }
                return original
            }
            if hostIs(url, ["lin.ee"]) { return original }
            return "line://msg/text/" + enc(original)
        }

        // YouTube Music (before YouTube: prefix overlap)
        if target.hasPrefix("com.google.ios.youtubemusic") {
            if hostIs(url, ["music.youtube.com"]) { return original }
            if hostIs(url, ["youtube.com", "youtu.be"]) {
                let vid = hostIs(url, ["youtu.be"])
                    ? parts.first : queryValue(url, "v")
                if let vid {
                    return "https://music.youtube.com/watch?v=" + vid
                }
            }
            return original
        }

        // YouTube
        if target.hasPrefix("com.google.ios.youtube") {
            if hostIs(url, ["youtu.be"]), let vid = parts.first {
                var s = "youtube://www.youtube.com/watch?v=" + vid
                if let t = queryValue(url, "t") { s += "&t=" + t }
                return s
            }
            if hostIs(url, ["youtube.com", "youtube-nocookie.com"]) {
                var s = "youtube://www.youtube.com" + url.path
                if let q = url.query { s += "?" + q }
                return s
            }
            return original
        }

        // X / Twitter
        if target.hasPrefix("com.atebits.tweetie")
            || target.hasPrefix("com.twitter") {
            if hostIs(url, ["x.com", "twitter.com"]) {
                if parts.count >= 3, parts[1] == "status" {
                    return "twitter://status?id=" + parts[2]
                }
                let reserved: Set<String> = ["home", "explore",
                    "notifications", "messages", "search", "i",
                    "settings", "compose"]
                if parts.count == 1, !reserved.contains(parts[0]) {
                    return "twitter://user?screen_name=" + parts[0]
                }
                return original
            }
            return "twitter://post?message=" + enc(original)
        }

        // Instagram
        if target.hasPrefix("com.burbn.instagram") {
            if hostIs(url, ["instagram.com"]), parts.count == 1 {
                let reserved: Set<String> = ["p", "reel", "reels",
                    "explore", "accounts", "direct", "stories"]
                if !reserved.contains(parts[0]) {
                    return "instagram://user?username=" + parts[0]
                }
            }
            return original
        }

        // Discord
        if target.hasPrefix("com.hammerandchisel.discord") {
            if hostIs(url, ["discord.gg"]), let code = parts.first {
                return "discord://invite/" + code
            }
            if hostIs(url, ["discord.com", "discordapp.com"]),
               parts.count >= 2, parts[0] == "invite" {
                return "discord://invite/" + parts[1]
            }
            return original
        }

        // Telegram
        if target.hasPrefix("ph.telegra.telegraph")
            || target.hasPrefix("org.telegram") {
            if hostIs(url, ["t.me", "telegram.me"]),
               let first = parts.first {
                if first == "joinchat", parts.count >= 2 {
                    return "tg://join?invite=" + parts[1]
                }
                if first.hasPrefix("+") {
                    return "tg://join?invite="
                        + String(first.dropFirst())
                }
                if first == "c", parts.count >= 3 {
                    return original
                }
                return "tg://resolve?domain=" + first
                    + (parts.count >= 2
                       ? "&post=" + parts[1] : "")
            }
            return "tg://msg_url?url=" + enc(original)
        }

        // WhatsApp
        if target.hasPrefix("net.whatsapp.whatsapp") {
            if hostIs(url, ["wa.me"]), let phone = parts.first {
                var s = "whatsapp://send?phone=" + phone
                if let text = queryValue(url, "text") {
                    s += "&text=" + enc(text)
                }
                return s
            }
            if hostIs(url, ["whatsapp.com"]) { return original }
            return "whatsapp://send?text=" + enc(original)
        }

        return original
    }
}
'''


def _replace(text, old, new, count, label, fail):
    found = text.count(old)
    if found != count:
        fail(f'share: {label} count {found} != {count}')
    return text.replace(old, new)


def step_share_links(tree, fail, log):
    import os
    vm_path = os.path.join(tree, 'ShareExtension',
                           'ShareExtensionViewModel.swift')
    text = open(vm_path, encoding='utf-8').read()
    if 'AppNextShareLink' in text:
        fail('share: ShareExtensionViewModel already patched')

    # Recommendation: local table first, resolver as supplement.
    text = _replace(
        text,
        """    private func refreshRecommendation(for url: URL) async {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else {
            recommendedBundleIDs = []
            return
        }
        let bundleIDs = await AssociatedDomainResolver.bundleIDs(for: host)
        await MainActor.run {
            self.recommendedBundleIDs = bundleIDs
        }
    }""",
        """    private func refreshRecommendation(for url: URL) async {
        // AppNext: ローカル変換表を先に当て、解決できた分は
        // その後ろに足す（youtube URLならYouTubeが先頭）。
        let local = AppNextShareLink.recommendedBundleIDs(for: url)
        if !local.isEmpty {
            recommendedBundleIDs = local
        }
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else {
            if local.isEmpty {
                recommendedBundleIDs = []
            }
            return
        }
        let bundleIDs = await AssociatedDomainResolver.bundleIDs(for: host)
        await MainActor.run {
            var merged = local
            for bundleID in bundleIDs
            where !merged.contains(where: {
                $0.lowercased() == bundleID.lowercased()
            }) {
                merged.append(bundleID)
            }
            self.recommendedBundleIDs = merged
        }
    }""",
        1, 'refreshRecommendation local table', fail)

    # Recommended matching tolerates trailing-2 / team suffixes.
    text = _replace(
        text,
        """        var rank: [String: Int] = [:]
        for bundleID in recommendedBundleIDs {
            let normalizedID = bundleID.lowercased()
            if rank[normalizedID] == nil {
                rank[normalizedID] = rank.count
            }
        }
        return candidates
            .filter { rank[$0.bundleIdentifier.lowercased()] != nil }
            .sorted { (rank[$0.bundleIdentifier.lowercased()] ?? Int.max) < (rank[$1.bundleIdentifier.lowercased()] ?? Int.max) }""",
        """        var rank: [String: Int] = [:]
        for bundleID in recommendedBundleIDs {
            let normalizedID = bundleID.lowercased()
            if rank[normalizedID] == nil {
                rank[normalizedID] = rank.count
            }
        }
        // AppNext: 末尾「2」付き・チームIDサフィックス付きの
        // ゲストBundle IDでもおすすめに一致させる。
        func rankOf(_ app: ShareApp) -> Int? {
            let id = app.bundleIdentifier.lowercased()
            if let exact = rank[id] { return exact }
            for (recommended, value) in rank
            where id == recommended + "2"
                || id.hasPrefix(recommended + ".") {
                return value
            }
            return nil
        }
        return candidates
            .filter { rankOf($0) != nil }
            .sorted { (rankOf($0) ?? Int.max) < (rankOf($1) ?? Int.max) }""",
        1, 'recommendedApps suffix match', fail)

    # Payload preparation converts for the chosen guest.
    text = _replace(
        text,
        '            let launchURLString = try preparePayloadForLaunch()',
        '            let launchURLString = try preparePayloadForLaunch(app: app)',
        1, 'launch prepare with app', fail)
    text = _replace(
        text,
        """    private func preparePayloadForLaunch() throws -> String? {
        switch payload.kind {
        case .url(let url):
            return url.absoluteString""",
        """    private func preparePayloadForLaunch(app: ShareApp? = nil) throws -> String? {
        switch payload.kind {
        case .url(let url):
            // AppNext: 選んだゲストが開ける形に変換する
            // （例：YouTube URL→LINEは共有テキスト形式）。
            if let app {
                return AppNextShareLink.launchURLString(
                    shared: url, targetBundleID: app.bundleIdentifier)
            }
            return url.absoluteString
        case .text(let sharedText):
            if let app,
               let converted = AppNextShareLink.shareTextURLString(
                   text: sharedText,
                   targetBundleID: app.bundleIdentifier) {
                return converted
            }
            return nil""",
        1, 'preparePayloadForLaunch conversion', fail)

    text = text.rstrip() + '\n' + SWIFT_HELPER
    open(vm_path, 'w', encoding='utf-8').write(text)
    log('  share: URL conversion table installed')

    # Plain-text shares: load them instead of dropping to empty.
    models_path = os.path.join(tree, 'ShareExtension',
                               'ShareModels.swift')
    text = open(models_path, encoding='utf-8').read()
    text = _replace(
        text,
        """        case url(URL)
        case file(URL)""",
        """        case url(URL)
        case file(URL)
        case text(String)""",
        1, 'SharePayload text case', fail)
    text = _replace(
        text,
        """        return .empty
    }
}""",
        """        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(
                UTType.plainText.identifier) {
                let item = try await provider.loadItem(
                    forTypeIdentifier: UTType.plainText.identifier)
                if let string = item as? String, !string.isEmpty {
                    if let url = URL(string: string),
                       url.scheme == "http" || url.scheme == "https" {
                        return .url(url)
                    }
                    return .text(string)
                }
                if let data = item as? Data,
                   let string = String(data: data, encoding: .utf8),
                   !string.isEmpty {
                    return .text(string)
                }
            }
        }
        return .empty
    }
}""",
        1, 'SharePayload plain text load', fail)
    open(models_path, 'w', encoding='utf-8').write(text)
    log('  share: plain-text payload installed')

    # Grid labels: wider cells so names do not truncate.
    views_path = os.path.join(tree, 'ShareExtension',
                              'ShareExtensionViews.swift')
    text = open(views_path, encoding='utf-8').read()
    text = _replace(
        text,
        '        GridItem(.adaptive(minimum: 58, maximum: 70), spacing: 10)',
        '        GridItem(.adaptive(minimum: 76, maximum: 92), spacing: 10)',
        1, 'share grid column width', fail)
    text = _replace(
        text,
        """            Text(app.displayName)
                .font(.caption)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .foregroundStyle(.primary)
                .frame(width: 64, height: 32, alignment: .top)
        }
        .frame(width: 64)""",
        """            Text(app.displayName)
                .font(.caption)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .foregroundStyle(.primary)
                .frame(width: 84, height: 32, alignment: .top)
        }
        .frame(width: 84)""",
        1, 'share grid label width', fail)
    open(views_path, 'w', encoding='utf-8').write(text)
    log('  share: grid label width installed')
