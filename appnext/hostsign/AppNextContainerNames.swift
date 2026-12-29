import Foundation

/// AppNext 1.6.1: コンテナフォルダ名をアプリ名と同じにする。
///
/// ゲストのデータフォルダは従来 UUID 名で、ファイルアプリの
/// 「Application」フォルダでは謎の文字にしか見えなかった。
/// 起動時（アプリ一覧の読込前）に UUID 名フォルダをアプリ表示名
/// （カスタム名があればその名前）へ改名し、参照
/// （LCAppInfo.plist の LCContainers / LCDataUUID、コンテナ内
/// LCContainerInfo.plist、containerLock.plist、起動時一時キー）
/// を全部追随させる。キーチェーンは LCContainerInfo.plist の
/// keychainGroupId で決まるため改名では壊れない。
/// 使用中（containerLock 有効）のコンテナは次回起動へ先送りし、
/// ブックマーク付き外部コンテナは対象外。冪等。
enum AppNextContainerNames {

    // MARK: - naming

    static func isUUIDName(_ name: String) -> Bool {
        UUID(uuidString: name) != nil
    }

    static func sanitized(_ raw: String) -> String {
        var name = raw
        for ch in ["/", ":", "\\", "\0"] {
            name = name.replacingOccurrences(of: ch, with: "・")
        }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") { name.removeFirst() }
        if name.count > 60 { name = String(name.prefix(60)) }
        name = name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "アプリ" : name
    }

    /// 空いているフォルダ名を返す（重複は「名前 2」「名前 3」…）。
    static func uniqueName(base: String, taken: Set<String>) -> String {
        let clean = sanitized(base)
        if !taken.contains(clean) { return clean }
        var n = 2
        while taken.contains("\(clean) \(n)") { n += 1 }
        return "\(clean) \(n)"
    }

    /// 新規コンテナ作成用：現在のデータルートを見て一意な名前を返す。
    static func newFolderName(appName: String, isShared: Bool) -> String {
        let root = isShared ? LCPath.lcGroupDataPath : LCPath.dataPath
        let existing = Set((try? FileManager.default
            .contentsOfDirectory(atPath: root.path)) ?? [])
        return uniqueName(base: appName, taken: existing)
    }

    // MARK: - builtin store folder (1.6.6)

    /// 内蔵ストアのホームフォルダは従来 Documents/SideStore で、
    /// ファイルアプリにそのまま見えていた。AppNextStore へ改名し、
    /// 既存データ（ログイン状態・ペアリング等）はそのまま引き継ぐ。
    /// 両方ある場合は既存 AppNextStore を優先し、旧フォルダは
    /// データを消さないよう残す。冪等。
    private static func migrateBuiltinStoreFolder(fm: FileManager) {
        for docRoot in [LCPath.docPath, LCPath.lcGroupDocPath] {
            let oldURL = docRoot.appendingPathComponent("SideStore")
            let newURL = docRoot.appendingPathComponent("AppNextStore")
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: oldURL.path,
                                isDirectory: &isDir),
                  isDir.boolValue,
                  !fm.fileExists(atPath: newURL.path) else { continue }
            do {
                try fm.moveItem(at: oldURL, to: newURL)
                NSLog("[AppNext] 内蔵ストアフォルダ改名: SideStore -> AppNextStore")
            } catch {
                NSLog("[AppNext] 内蔵ストアフォルダ改名失敗: \(error)")
            }
        }
        // マルチタスク起動用に覚えた旧パスも追随させる。
        for defaults in [UserDefaults.standard,
                         LCUtils.appGroupUserDefault] {
            if let path = defaults.string(
                forKey: "specifiedSideStoreContainerPath"),
               path.hasSuffix("/SideStore") {
                defaults.set(String(path.dropLast("SideStore".count))
                             + "AppNextStore",
                             forKey: "specifiedSideStoreContainerPath")
            }
        }
    }

    // MARK: - migration

    private struct Job {
        let bundleURL: URL          // .app
        let dataRoot: URL
        let oldName: String
        let baseName: String
        let isDefault: Bool
        let containerIndex: Int     // LCContainers 内の位置（-1 = 孤立）
    }

    static func migrateIfNeeded() {
        let fm = FileManager.default
        migrateBuiltinStoreFolder(fm: fm)
        var roots: [(bundle: URL, data: URL)] = [
            (LCPath.bundlePath, LCPath.dataPath)
        ]
        if LCPath.lcGroupDocPath != LCPath.docPath {
            roots.append((LCPath.lcGroupBundlePath,
                          LCPath.lcGroupDataPath))
        }
        for root in roots {
            migrateRoot(bundleRoot: root.bundle, dataRoot: root.data,
                        fm: fm)
        }
    }

    private static func migrateRoot(bundleRoot: URL, dataRoot: URL,
                                    fm: FileManager) {
        guard let dataEntries = try? fm.contentsOfDirectory(
            atPath: dataRoot.path) else { return }
        var taken = Set(dataEntries.filter { !isUUIDName($0) })
        var jobs: [Job] = []
        var referenced = Set<String>()

        let appDirs = (try? fm.contentsOfDirectory(
            atPath: bundleRoot.path)) ?? []
        for appDir in appDirs where appDir.hasSuffix(".app") {
            let bundleURL = bundleRoot.appendingPathComponent(appDir)
            let info = plistDict(bundleURL
                .appendingPathComponent("LCAppInfo.plist"))
            let containers = info?["LCContainers"]
                as? [[String: Any]] ?? []
            let defaultName = info?["LCDataUUID"] as? String
            let display = displayName(of: bundleURL)
            for (i, c) in containers.enumerated() {
                guard let folder = c["folderName"] as? String,
                      !folder.isEmpty else { continue }
                referenced.insert(folder)
                guard isUUIDName(folder), c["bookmarkData"] == nil
                else { continue }
                let custom = c["name"] as? String
                var base = (custom != nil && custom != folder
                            && !isUUIDName(custom!))
                    ? custom! : display
                if base == "SideStore" { base = "AppNextStore" }
                jobs.append(Job(bundleURL: bundleURL,
                                dataRoot: dataRoot,
                                oldName: folder, baseName: base,
                                isDefault: folder == defaultName,
                                containerIndex: i))
            }
            // LCContainers が無い旧形式：LCDataUUID だけが参照。
            if containers.isEmpty, let old = defaultName,
               isUUIDName(old) {
                referenced.insert(old)
                jobs.append(Job(bundleURL: bundleURL,
                                dataRoot: dataRoot, oldName: old,
                                baseName: display, isDefault: true,
                                containerIndex: -2))
            }
        }

        // 孤立 UUID フォルダ：LCContainerInfo.plist から名前を拾う。
        for entry in dataEntries where isUUIDName(entry)
            && !referenced.contains(entry) {
            let info = plistDict(dataRoot.appendingPathComponent(entry)
                .appendingPathComponent("LCContainerInfo.plist"))
            var base: String?
            if let n = info?["name"] as? String, !isUUIDName(n) {
                base = n
            } else if let id = info?["appIdentifier"] as? String,
                      !id.isEmpty {
                base = id
            }
            guard let base else { continue }
            jobs.append(Job(bundleURL: bundleRoot, dataRoot: dataRoot,
                            oldName: entry, baseName: base,
                            isDefault: false, containerIndex: -1))
        }

        // 既定コンテナが素のアプリ名を取れるよう先に割り当てる。
        jobs.sort { ($0.isDefault ? 0 : 1) < ($1.isDefault ? 0 : 1) }
        for job in jobs {
            let oldURL = dataRoot.appendingPathComponent(job.oldName)
            guard fm.fileExists(atPath: oldURL.path) else { continue }
            // 使用中は次回起動へ先送り。
            if LCSharedUtils.getContainerUsingLCScheme(
                withFolderName: job.oldName) != nil { continue }
            let newName = uniqueName(base: job.baseName, taken: taken)
            let newURL = dataRoot.appendingPathComponent(newName)
            do {
                try fm.moveItem(at: oldURL, to: newURL)
            } catch {
                NSLog("[AppNext] コンテナ改名失敗 \(job.oldName): \(error)")
                continue
            }
            taken.insert(newName)
            updateReferences(job: job, newName: newName)
            NSLog("[AppNext] コンテナ改名: \(job.oldName) -> \(newName)")
        }
    }

    private static func updateReferences(job: Job, newName: String) {
        let fm = FileManager.default
        // LCAppInfo.plist
        if job.containerIndex >= -2 && job.bundleURL.pathExtension == "app" {
            let url = job.bundleURL
                .appendingPathComponent("LCAppInfo.plist")
            if var info = plistDict(url) {
                if var containers = info["LCContainers"]
                    as? [[String: Any]],
                   job.containerIndex >= 0,
                   job.containerIndex < containers.count,
                   (containers[job.containerIndex]["folderName"]
                        as? String) == job.oldName {
                    containers[job.containerIndex]["folderName"] = newName
                    let oldCustom = containers[job.containerIndex]["name"]
                        as? String
                    if oldCustom == nil || oldCustom == job.oldName
                        || isUUIDName(oldCustom!) {
                        containers[job.containerIndex]["name"] = newName
                    }
                    info["LCContainers"] = containers
                }
                if (info["LCDataUUID"] as? String) == job.oldName {
                    info["LCDataUUID"] = newName
                }
                writePlist(info, to: url)
            }
        }
        // コンテナ内 LCContainerInfo.plist の name
        let containerInfoURL = job.dataRoot
            .appendingPathComponent(newName)
            .appendingPathComponent("LCContainerInfo.plist")
        if var cinfo = plistDict(containerInfoURL) {
            let n = cinfo["name"] as? String
            if n == nil || n == job.oldName || isUUIDName(n!) {
                cinfo["name"] = newName
                writePlist(cinfo, to: containerInfoURL)
            }
        }
        // containerLock.plist のキー
        let lockURL = LCSharedUtils.appGroupPath()?
            .appendingPathComponent("LiveContainer/containerLock.plist")
        if let lockURL, var lock = plistDict(lockURL),
           let value = lock[job.oldName] {
            lock.removeValue(forKey: job.oldName)
            lock[newName] = value
            writePlist(lock, to: lockURL)
        }
        // 起動時一時キー
        for defaults in [UserDefaults.standard,
                         LCUtils.appGroupUserDefault] {
            for key in ["selectedContainer",
                        "LCLaunchExtensionContainerName",
                        "lastLaunchDataUUID"] {
                if defaults.string(forKey: key) == job.oldName {
                    defaults.set(newName, forKey: key)
                }
            }
        }
        _ = fm
    }

    // MARK: - helpers

    private static func displayName(of bundleURL: URL) -> String {
        let info = plistDict(bundleURL
            .appendingPathComponent("Info.plist"))
        for key in ["CFBundleDisplayName", "CFBundleName",
                    "CFBundleExecutable"] {
            if let v = info?[key] as? String, !v.isEmpty { return v }
        }
        return bundleURL.deletingPathExtension().lastPathComponent
    }

    private static func plistDict(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url),
              let obj = try? PropertyListSerialization.propertyList(
                from: data, format: nil) else { return nil }
        return obj as? [String: Any]
    }

    private static func writePlist(_ dict: [String: Any], to url: URL) {
        guard let data = try? PropertyListSerialization.data(
            fromPropertyList: dict, format: .binary, options: 0)
        else { return }
        try? data.write(to: url, options: .atomic)
    }
}
