#!/usr/bin/env python3
"""Apply the AppNext modifications to a pristine upstream LiveContainer
source tree. Every replacement is count-asserted: if upstream changes
under us, this fails loudly and the workflow publishes nothing.

Modifications:
  - appnext/patches/appnext-lc.patch: AppNext2/3 container names,
    JIT/data-management wording, SideStore (Beta) builtin-store
    support: real app group (group.com.SideStore.SideStore), pairing
    file seeding into SideStore's Documents, certificate bridge
    (SideStore keychain signingCertificate -> host JIT-less
    placement, host/imported certificate -> SideStore slots,
    Documents 証明書 folder import/export), default source =
    AppNext source, display-string rebrand hook (SideStore name
    kept), compositional-layout NaN-inset sanitize hook.
  - appnext/hostsign/: host-side AppNext store: SideStore
    certificate/session sync, certificate import, IPA install and
    refresh (AltSign + minimuxer SwiftPM dependencies pinned by
    revision), linked from Settings as 「署名・インストール」.
    Imported E-Sign packages sign with their bundled profile.
    Apple ID login itself happens only in SideStore.
  - Localizable.xcstrings: brand rebrand of every localized value
    (URLs protected, SideStore name kept) + Japanese fill for keys
    upstream has not translated yet.
  - InfoPlist.strings in every locale: CFBundleName = AppNext.
  - Host Info.plist display name, Settings.bundle title.
  - AccentColor -> blue #007AFF (host only).
  - AppIcon / AppIconGrey replaced with the AppNext icon set.
  - MARKETING_VERSION / CURRENT_PROJECT_VERSION = AppNext version.
Bundle IDs, app-group IDs and existing URL schemes are unchanged.
"""
import argparse
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from jit_transform import step_jit  # noqa: E402

NEW_NAME = 'AppNext'
URL_RE = re.compile(r'https?://[^\s)\]]+')

# Japanese translations for keys upstream ships without ja (36 keys at
# upstream 5e25b29; keys that gain an upstream ja translation are
# skipped automatically).
JA_FILL = {
    'lc.appSettings.classicMode': '（実験的）互換モード',
    'lc.appSettings.classicModeDesc': '（実験的）アプリを適切な解像度で表示するようシステムを誘導します。iPad OSでは、iPadにネイティブ対応していないアプリはiPhoneモードで表示されます。',
    'lc.appSettings.fixBackgroundTaskIdentifiers': 'バックグラウンド処理タスクを修正',
    'lc.appSettings.helperProcessesSupport': 'ヘルパープロセス対応',
    'lc.appSettings.selected32BitEmulator': '32ビットエミュレータ',
    'lc.appSettings.signer': '署名ツール',
    'lc.common.suggested': 'おすすめ',
    'lc.container.invalidIDFV': '無効なIDFV',
    'lc.settings.cleanCacheComplete': 'キャッシュを消去しました。',
    'lc.settings.cleanCacheConfirm': 'キャッシュを消去しますか？',
    'lc.settings.cleanCaches': 'キャッシュを消去',
    'lc.settings.cleanTmp': '一時ファイルを消去',
    'lc.settings.cleanTmpComplete': '一時ファイルを削除しました。',
    'lc.settings.cleanTmpConfirm': '一時ファイルを削除しますか？',
    'lc.settings.clearNotifications': '通知を消去',
    'lc.settings.hideCollapsedDock': '折りたたんだDockを隠す',
    'lc.settings.injectLCItself': 'AppNext本体にTweakを読み込む',
    'lc.settings.multiLCLaunchPriority': '起動の優先順位',
    'lc.settings.multiLCLaunchPriorityDesc': 'AppNextをドラッグして、共有アプリ起動時に最初に試すものを選んでください。',
    'lc.settings.noCacheToClean': '消去するキャッシュはありません。',
    'lc.settings.noTmpToClean': '削除する一時ファイルはありません。',
    'lc.settings.selected32BitEmulator': 'デフォルトの32ビットエミュレータ',
    'lc.settings.storageManagement': 'ストレージ管理',
    'lc.shareExtension.error.noContainer': 'このアプリで使用できるコンテナがありません。',
    'lc.sources.manage.recommended': 'おすすめのソース',
    'lc.sources.manage.recommended.empty': 'おすすめのソースはありません。',
    'lc.storage.appBundle': 'アプリバンドル',
    'lc.storage.appGroupData': 'App Groupデータ',
    'lc.storage.calculating': '計算中…',
    'lc.storage.containers': 'コンテナ',
    'lc.storage.installedApps': 'インストール済みアプリ',
    'lc.storage.noAppStorageData': 'アプリのストレージデータがありません',
    'lc.storage.other': 'その他',
    'lc.storage.temporaryFiles': '一時ファイル',
    'lc.storage.totalStorage': '合計ストレージ',
    'lc.storage.tweaks': 'Tweak',
}


def log(msg):
    print(msg, flush=True)


def fail(msg):
    print(f'TRANSFORM FAILED: {msg}', file=sys.stderr, flush=True)
    sys.exit(1)


def rebrand(text):
    if not isinstance(text, str):
        return text
    urls = []

    def stash(m):
        urls.append(m.group(0))
        return f'\x00URL{len(urls) - 1}\x00'

    tmp = URL_RE.sub(stash, text)
    # Protect functional identifiers that merely contain the old
    # brand names (bundle/group IDs, framework names, file names).
    protected = []
    for pat in (r'group\.com\.SideStore\.SideStore',
                r'com\.SideStore\.SideStore',
                r'SideStoreApp', r'SideStoreSupport',
                r'SideStore\.conf', r'sidestore\.io'):
        def _stash(m):
            protected.append(m.group(0))
            return f'\x00ID{len(protected) - 1}\x00'
        tmp = re.sub(pat, _stash, tmp)
    tmp = tmp.replace('Pair with SideStore', 'Pair with AppNext')
    tmp = tmp.replace('SideJITServer', 'NextJITServer')
    tmp = tmp.replace('Fabian (thdev)', '夏村洋平')
    tmp = tmp.replace('Chris (LitRitt)', '夏村洋平')
    tmp = tmp.replace('LiveContainers', NEW_NAME)
    tmp = tmp.replace('LiveContainer', NEW_NAME)
    # AppNext 1.3.2: user-visible store name is AppNextStore.
    tmp = tmp.replace('AltStore', 'AppNextStore')
    tmp = tmp.replace('SideStore', 'AppNextStore')
    tmp = tmp.replace('Sidestore', 'AppNextStore')
    tmp = tmp.replace('SideTeam', 'AppNextStore Team')
    tmp = tmp.replace('Side Team', 'AppNextStore Team')
    for i, p in enumerate(protected):
        tmp = tmp.replace(f'\x00ID{i}\x00', p)
    for i, u in enumerate(urls):
        tmp = tmp.replace(f'\x00URL{i}\x00', u)
    return tmp


def replace_in_file(path, pairs, label):
    """pairs: list of (old, new, expected_count or None for >=1)."""
    text = open(path, encoding='utf-8').read()
    for old, new, expected in pairs:
        count = text.count(old)
        if expected is None:
            if count < 1:
                fail(f'{label}: {old!r} not found in {path}')
        elif count != expected:
            fail(f'{label}: {old!r} count {count} != expected {expected} '
                 f'in {path}')
        text = text.replace(old, new)
        log(f'  {label}: {old!r} -> {new!r} x{count}')
    open(path, 'w', encoding='utf-8').write(text)


def step_patch(tree, patch_path):
    log('applying appnext-lc.patch')
    r = subprocess.run(['git', '-C', tree, 'apply', '--whitespace=nowarn',
                        os.path.abspath(patch_path)],
                       capture_output=True, text=True)
    if r.returncode != 0:
        fail(f'git apply failed (upstream drift?):\n{r.stderr}')
    hooks = open(os.path.join(tree, 'SideStoreSupport',
                              'SideStoreHooks.m'), encoding='utf-8').read()
    for needle in ('group.com.SideStore.SideStore',
                   'PairingFile_RemoteRP.plist',
                   'PairingFile_Lockdown.plist',
                   'SSSanitizedContentInsets',
                   'SSInstallCertificateImport',
                   'SSCertificateImportScan',
                   'SSReadStoreCertificate',
                   'SSWriteStoreCertificate',
                   'SSBridgeCertificateToHost',
                   'signingCertificate',
                   'signingCertificatePassword',
                   'LCCertificateData',
                   'SideStoreSigningCertificate.p12',
                   'AppNextNoAutoUpdateSeedVersion',
                   'SSFriendlyAuthError',
                   'hook_alertControllerWithTitle',
                   'appnext-mods-source.by-youhei.workers.dev'):
        if needle not in hooks:
            fail(f'SideStoreHooks.m missing {needle!r} after patch')
    if 'hook_colorNamed' in hooks:
        fail('store color hook present; blue default is Assets.car')
    for banned in ('prefersRemoteAltServer', 'devicePairingFile',
                   'AppNextSourceRedirectProtocol'):
        if banned in hooks:
            fail(f'AltStore-era hook {banned!r} still present')
    # The insets hook must be on NSCollectionLayoutItem (the class
    # defining setContentInsets:); on Group it swaps Item's IMP and
    # plain items crash with unrecognized hook_setContentInsets:.
    if '@implementation NSCollectionLayoutItem(SideStoreHooksLayout)' not in hooks \
            or 'NSCollectionLayoutGroup(SideStoreHooksLayout)' in hooks:
        fail('layout insets hook must target NSCollectionLayoutItem')
    log('  patch applied; SideStore hooks verified')


# SwiftPM dependencies for the host-side signing engine. Branch
# requirements: AltSign uses unsafeFlags (version requirements are
# rejected) and minimuxer depends on local packages (revision
# requirements are rejected), so both track their develop branch.
HOSTSIGN_PACKAGES = [
    # (package name, repo URL or local relative path, product name)
    # Both must be local packages: minimuxer depends on local packages
    # (Common/DeviceGateway), which remote requirements reject, and
    # AltSign's OpenSSL target name conflicts with RemotePairingKit's
    # OpenSSL target, so the workflow clones AltSign locally and
    # renames that target before transform.
    ('AltSign', 'Dependencies/AltSign', 'AltSign-Static'),
    ('minimuxer', 'Dependencies/minimuxer', 'Minimuxer'),
]


def step_multi_container(tree):
    """AppNext2/3 recognition.

    Root cause of 「AppNext2,3、認識されない」: the install buttons
    were renamed LiveContainer2/3 -> AppNext2/3, and
    archiveIPAWithBundleName: derives BOTH the bundle ID
    (com.kdt.AppNext2) and the URL scheme (appnext2) from that
    name. But every recognition path still only knew the upstream
    schemes livecontainer2/3: the launch-priority list
    (canOpenURL), LCSharedUtils.lcUrlSchemes (shared-app /
    multitask launch order) and LSApplicationQueriesSchemes
    (without which canOpenURL always answers NO). So an installed
    AppNext2 was invisible to the primary container.

    Fix: recognize appnext2/3 everywhere, keeping livecontainer2/3
    as legacy aliases so existing LiveContainer2/3 installs keep
    working. The priority list resolves each container to the
    scheme that is actually installed (appnext2 preferred) and
    maps saved legacy schemes onto it.
    """
    shared_utils = os.path.join(tree, 'LiveContainer',
                                'LCSharedUtils.m')
    replace_in_file(shared_utils, [
        ('NSArray<NSString *> *defaultSchemes = '
         '@[@"livecontainer", @"livecontainer2", @"livecontainer3"];',
         'NSArray<NSString *> *defaultSchemes = '
         '@[@"livecontainer", @"appnext2", @"livecontainer2", '
         '@"appnext3", @"livecontainer3"];', 1),
    ], 'multi-container schemes')

    info_plist = os.path.join(tree, 'LiveContainer', 'Info.plist')
    replace_in_file(info_plist, [
        ('\t\t<string>livecontainer3</string>\n',
         '\t\t<string>livecontainer3</string>\n'
         '\t\t<string>appnext2</string>\n'
         '\t\t<string>appnext3</string>\n', 1),
    ], 'multi-container query schemes')

    multi = os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                         'Settings', 'LCMultiLCManagementView.swift')
    replace_in_file(multi, [
        ("""private struct LaunchPriorityLC: Identifiable, Hashable {
    let scheme: String
    let displayName: String

    var id: String { scheme }
}

private let knownLiveContainers = [
    LaunchPriorityLC(scheme: "livecontainer", displayName: "AppNext"),
    LaunchPriorityLC(scheme: "livecontainer2", displayName: "AppNext2"),
    LaunchPriorityLC(scheme: "livecontainer3", displayName: "AppNext3")
]""",
         """private struct LaunchPriorityLC: Identifiable, Hashable {
    let scheme: String
    let displayName: String
    // Legacy upstream scheme for the same container slot
    // (LiveContainer2/3 installs made before the AppNext rename).
    var aliases: [String] = []

    var id: String { scheme }
    var allSchemes: [String] { [scheme] + aliases }
}

// AppNext2/3 are created by archiveIPAWithBundleName:, which
// derives the URL scheme from the name (appnext2/appnext3) --
// probing only livecontainer2/3 never recognized them.
private let knownLiveContainers = [
    LaunchPriorityLC(scheme: "livecontainer", displayName: "AppNext"),
    LaunchPriorityLC(scheme: "appnext2", displayName: "AppNext2",
                     aliases: ["livecontainer2"]),
    LaunchPriorityLC(scheme: "appnext3", displayName: "AppNext3",
                     aliases: ["livecontainer3"])
]

private func appNextCanOpen(scheme: String) -> Bool {
    guard let url = URL(string: "\\(scheme)://") else {
        return false
    }
    return UIApplication.shared.canOpenURL(url)
}""", 1),
        # Install-button check mark: recognize both the AppNext2/3
        # scheme and a legacy LiveContainer2/3 install.
        ("""        self._detected = State(initialValue: UIApplication.shared.canOpenURL(URL(string: "\\(lcName.lowercased())://")!))""",
         """        self._detected = State(initialValue: InstallAnotherLCButton.isDetected(lcName: lcName))""", 1),
        ("""    func updateInstallStatus() {
        detected = UIApplication.shared.canOpenURL(URL(string: "\\(lcName.lowercased())://")!)
    }""",
         """    func updateInstallStatus() {
        detected = Self.isDetected(lcName: lcName)
    }

    static func isDetected(lcName: String) -> Bool {
        let scheme = lcName.lowercased()
        if appNextCanOpen(scheme: scheme) {
            return true
        }
        // Legacy LiveContainer2/3 installed under the old scheme.
        let legacy = scheme.replacingOccurrences(of: "appnext",
                                                 with: "livecontainer")
        return legacy != scheme && appNextCanOpen(scheme: legacy)
    }""", 1),
        ("""    private func isInstalled(scheme: String) -> Bool {
        if scheme == "livecontainer" {
            return true
        }
        guard let url = URL(string: "\\(scheme)://") else {
            return false
        }
        return UIApplication.shared.canOpenURL(url)
    }""",
         """    // Resolve a container slot to the scheme that is actually
    // installed (appnext2 preferred, legacy livecontainer2 as
    // fallback), or nil when neither is present.
    private func resolvedItem(_ item: LaunchPriorityLC)
        -> LaunchPriorityLC? {
        if item.scheme == "livecontainer" {
            return item
        }
        for scheme in item.allSchemes where appNextCanOpen(scheme: scheme) {
            return LaunchPriorityLC(scheme: scheme,
                                    displayName: item.displayName,
                                    aliases: item.aliases)
        }
        return nil
    }""", 1),
        ("""        let installedItems = knownLiveContainers.filter { isInstalled(scheme: $0.scheme) }
        let installedByScheme = Dictionary(uniqueKeysWithValues: installedItems.map { ($0.scheme, $0) })
        let installedSchemes = Set(installedItems.map(\\.scheme))""",
         """        let installedItems = knownLiveContainers.compactMap { resolvedItem($0) }
        let installedByScheme = Dictionary(uniqueKeysWithValues: installedItems.map { ($0.scheme, $0) })""", 1),
        # Saved priority may hold legacy schemes; map them onto the
        # resolved item instead of dropping the container.
        ("""        for rawScheme in savedSchemes {
            let scheme = rawScheme.lowercased()
            guard installedSchemes.contains(scheme), !orderedSchemes.contains(scheme) else {
                continue
            }
            orderedSchemes.append(scheme)
        }""",
         """        for rawScheme in savedSchemes {
            let saved = rawScheme.lowercased()
            guard let item = installedItems.first(where: {
                      $0.allSchemes.contains(saved)
                  }), !orderedSchemes.contains(item.scheme) else {
                continue
            }
            orderedSchemes.append(item.scheme)
        }""", 1),
    ], 'multi-container recognition')
    log('  multi-container: appnext2/3 recognized '
        '(livecontainer2/3 kept as legacy aliases)')



def step_builtin_stikdebug(tree):
    """AppNext2 built-in StikDebug (user instruction 2026-12-13).

    「AppNext2にStikDebugを内蔵。(AppNextのAppNextStoreの位置に
    StikDebugを内蔵」

    The primary container shows the built-in store (AppNextStore)
    as the top-left toolbar icon in My Apps. AppNext2 is generated
    by archiveIPAWithBundleName:, which strips SideStoreApp, so
    that slot fell back to a Help (?) button. StikDebugApp.framework
    is already bundled in the host IPA (package.py) and survives
    archiving, but nothing could launch it.

    This mirrors the builtinSideStore guest path for a
    builtinStikDebug guest, gated to the AppNext2 container
    (appnext2 / legacy livecontainer2 scheme) only: primary and
    AppNext3 keep their current behaviour. AppNext3 archives also
    strip StikDebugApp so only AppNext2 carries it.

    Existing AppNext2 installs run the old host code, so they must
    be regenerated/reinstalled from the new primary to pick this
    up; updating the primary alone does not change AppNext2.
    """
    # --- ObjC declarations -------------------------------------
    utils_h = os.path.join(tree, 'LiveContainer', 'utils.h')
    replace_in_file(utils_h, [
        ('+ (bool)isSideStore;\n+ (bool)sideStoreExist;',
         '+ (bool)isSideStore;\n+ (bool)sideStoreExist;\n'
         '+ (bool)isBuiltinStikDebug;\n+ (bool)stikDebugExist;', 1),
    ], 'builtin stikdebug declarations')

    # --- Bootstrap: detection, selection, bundle/home paths ----
    boot = os.path.join(tree, 'LiveContainer', 'LCBootstrap.m')
    replace_in_file(boot, [
        ('bool isSideStore = false;\nbool sideStoreExist = false;',
         'bool isSideStore = false;\nbool sideStoreExist = false;\n'
         '// AppNext2 built-in StikDebug guest (see transform.py\n'
         '// step_builtin_stikdebug). isSideStore is also set for it\n'
         '// so the certificate/JIT-less bypass and guest-switch\n'
         '// semantics match the built-in store; this flag selects\n'
         '// the StikDebug framework + home folder.\n'
         'bool isBuiltinStikDebug = false;\n'
         'bool stikDebugExist = false;', 1),
        ("""+ (bool)sideStoreExist {
    return sideStoreExist;
}""",
         """+ (bool)sideStoreExist {
    return sideStoreExist;
}
+ (bool)isBuiltinStikDebug {
    return isBuiltinStikDebug;
}
+ (bool)stikDebugExist {
    return stikDebugExist;
}""", 1),
        # Guest bundle path: StikDebug framework instead of store.
        ("""    NSString *bundlePath = 0;
    if(!isSideStore) {
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", docPath, selectedApp];
    } else if (isLiveProcess) {
        bundlePath = [[NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    } else {
        bundlePath = [[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
    }""",
         """    NSString *bundlePath = 0;
    if(!isSideStore) {
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", docPath, selectedApp];
    } else if (isLiveProcess) {
        bundlePath = [[NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent URLByAppendingPathComponent:isBuiltinStikDebug ? @"Frameworks/StikDebugApp.framework" : @"Frameworks/SideStoreApp.framework"] path];
    } else {
        bundlePath = [[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:isBuiltinStikDebug ? @"Frameworks/StikDebugApp.framework" : @"Frameworks/SideStoreApp.framework"] path];
    }""", 1),
        # Guest home folder: Documents/StikDebug in AppNext2.
        ("""    if(isSideStore) {
        if(isLiveProcess) {
            newHomePath = [lcUserDefaults stringForKey:@"specifiedSideStoreContainerPath"];;
            [lcUserDefaults removeObjectForKey:@"specifiedSideStoreContainerPath"];
        } else {
            newHomePath = [docPath stringByAppendingPathComponent:@"SideStore"];
        }
    } else if (bookmarkURL) {""",
         """    if(isSideStore) {
        if(isLiveProcess) {
            newHomePath = [lcUserDefaults stringForKey:@"specifiedSideStoreContainerPath"];;
            [lcUserDefaults removeObjectForKey:@"specifiedSideStoreContainerPath"];
            if(!newHomePath) {
                newHomePath = [docPath stringByAppendingPathComponent:isBuiltinStikDebug ? @"StikDebug" : @"SideStore"];
            }
        } else {
            newHomePath = [docPath stringByAppendingPathComponent:isBuiltinStikDebug ? @"StikDebug" : @"SideStore"];
        }
    } else if (bookmarkURL) {""", 1),
        # Detection + selection, gated to AppNext2 only.
        ("""    if([lcUserDefaults boolForKey:@"LCOpenSideStore"] || [selectedApp isEqualToString:@"builtinSideStore"]) {
        if(sideStoreExist) {
            isSideStore = true;
        } else {
            [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
        }
    }""",
         """    if(isLiveProcess) {
        stikDebugExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/StikDebugApp.framework"]];
    } else {
        stikDebugExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/StikDebugApp.framework"]];
    }

    if([lcUserDefaults boolForKey:@"LCOpenSideStore"] || [selectedApp isEqualToString:@"builtinSideStore"]) {
        if(sideStoreExist) {
            isSideStore = true;
        } else {
            [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
        }
    }

    // Built-in StikDebug (primary + AppNext2; AppNext3 archives
    // strip the framework, so stikDebugExist gates it there).
    // User instruction 2026-12-13: 「AppNext本体にもいれて。」
    if([selectedApp isEqualToString:@"builtinStikDebug"] && stikDebugExist) {
        isSideStore = true;
        isBuiltinStikDebug = true;
    }""", 1),
    ], 'builtin stikdebug bootstrap')

    # --- LiveProcess: container bookmark for multitask ---------
    liveprocess = os.path.join(tree, 'LiveProcess', 'main.m')
    replace_in_file(liveprocess, [
        ("""    if ([appInfo[@"selected"] isEqualToString:@"builtinSideStore"]) {""",
         """    if ([appInfo[@"selected"] isEqualToString:@"builtinStikDebug"]) {
        if(access && bookmarkedUrls.count > 0) {
            [lcUserDefaults setObject:bookmarkedUrls.firstObject.path forKey:@"specifiedSideStoreContainerPath"];
        }
    }

    if ([appInfo[@"selected"] isEqualToString:@"builtinSideStore"]) {""", 1),
    ], 'builtin stikdebug liveprocess')

    # --- Archive generation: only AppNext2 keeps StikDebug -----
    lcutils_m = os.path.join(tree, 'LiveContainerSwiftUI',
                             'Utilities', 'LCUtils.m')
    replace_in_file(lcutils_m, [
        ("""    [manager removeItemAtURL:[appBundlePath URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] error:nil];""",
         """    [manager removeItemAtURL:[appBundlePath URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] error:nil];
    // AppNext2 carries the built-in StikDebug in the slot the
    // built-in store has in the primary container; AppNext3 (and
    // any other generated container) strips it like the store.
    if(![newBundleName isEqualToString:@"AppNext2"] && ![newBundleName isEqualToString:@"LiveContainer2"]) {
        [manager removeItemAtURL:[appBundlePath URLByAppendingPathComponent:@"Frameworks/StikDebugApp.framework"] error:nil];
    }""", 1),
    ], 'builtin stikdebug archive')

    # --- Swift: BuiltInStikDebugAppInfo ------------------------
    builtin_info = os.path.join(tree, 'LiveContainerSwiftUI',
                                'Models',
                                'BuiltInSideStoreAppInfo.swift')
    text = open(builtin_info, encoding='utf-8').read()
    if 'BuiltInStikDebugAppInfo' in text:
        fail('BuiltInStikDebugAppInfo already present; upstream drift?')
    text += """
// AppNext2 built-in StikDebug: same guest-framework shape as the
// built-in store above, pointing at the bundled StikDebugApp
// framework. Only surfaced in the AppNext2 container (see
// LCUtils.builtinStikDebugAvailable).
final class BuiltInStikDebugAppInfo : LCAppInfo {
    static let shared = BuiltInStikDebugAppInfo()

    private override init() {
        super.init(bundlePath: Bundle.main.bundleURL.appendingPathComponent("Frameworks/StikDebugApp.framework").path)
    }

    override func iconIsDarkIcon(_ isDarkIcon: Bool) -> UIImage! {
        if isDarkIcon {
            if let cachedIconDark {
                return cachedIconDark
            }
        } else {
            if let cachedIcon {
                return cachedIcon
            }
        }
        guard let iconCacheUrl = ensureAndGetIconCacheFolder() else {
            return nil;
        }
        let cachedIconURL = iconCacheUrl.appendingPathComponent(
            isDarkIcon ? "LCAppIconDark.png" : "LCAppIconLight.png")
        var ans: UIImage? = nil
        if(FileManager.default.fileExists(atPath: cachedIconURL.path)) {
            ans = UIImage(contentsOfFile: cachedIconURL.path)
        }
        if let ans {
            return ans
        }
        ans = UIImage.generateIcon(forBundleURL: URL(fileURLWithPath: bundlePath()), style: isDarkIcon ? .Dark : .Light, hasBorder: true)
        if let ans {
            saveCGImage(ans.cgImage, cachedIconURL)
        }
        if isDarkIcon {
            cachedIconDark = ans
        } else {
            cachedIcon = ans
        }
        return ans;
    }

    override var lastLaunched: Date!{
        get {
            return nil
        }
        set {

        }
    }

    private func ensureAndGetIconCacheFolder() -> URL? {
        let directory = LCPath.docPath
            .appendingPathComponent("StikDebug/Library/Caches", isDirectory: true)
            .appendingPathComponent("BuiltInStikDebugIconCache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                return nil
            }
        }
        return directory
    }
}
"""
    open(builtin_info, 'w', encoding='utf-8').write(text)
    log('  builtin stikdebug: BuiltInStikDebugAppInfo installed')

    # --- Swift: container folder -------------------------------
    container = os.path.join(tree, 'LiveContainerSwiftUI',
                             'Models', 'LCContainer.swift')
    replace_in_file(container, [
        ("""            if self is BuiltInSideStoreAppInfo {
                let container = LCContainer(folderName: "", name: "SideStore", isShared: false)
                container.resolvedContainerURL = LCPath.docPath.appendingPathComponent("SideStore")
                return [container]
            }""",
         """            if self is BuiltInSideStoreAppInfo {
                let container = LCContainer(folderName: "", name: "SideStore", isShared: false)
                container.resolvedContainerURL = LCPath.docPath.appendingPathComponent("SideStore")
                return [container]
            }
            if self is BuiltInStikDebugAppInfo {
                let container = LCContainer(folderName: "", name: "StikDebug", isShared: false)
                container.resolvedContainerURL = LCPath.docPath.appendingPathComponent("StikDebug")
                return [container]
            }""", 1),
    ], 'builtin stikdebug container')

    # --- Swift: open helper + JIT-enabler fallback -------------
    ext = os.path.join(tree, 'LiveContainerSwiftUI', 'Utilities',
                       'LCUtilsExtensions.swift')
    replace_in_file(ext, [
        ("""    static func openSideStore(delegate: LCAppModelDelegate? = nil, urlStr: String? = nil) {
        let sideStoreApp = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared, delegate: delegate)
        
        Task {
            try await sideStoreApp.runApp(bundleIdOverride: "builtinSideStore", urlStr: urlStr)
        }
    }""",
         """    static func openSideStore(delegate: LCAppModelDelegate? = nil, urlStr: String? = nil) {
        let sideStoreApp = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared, delegate: delegate)

        Task {
            try await sideStoreApp.runApp(bundleIdOverride: "builtinSideStore", urlStr: urlStr)
        }
    }

    // Built-in StikDebug: primary container and AppNext2 (the
    // framework is stripped from AppNext3 archives, so existence
    // is the gate). User instruction 2026-12-13:
    // 「AppNext本体にもいれて。」
    static var builtinStikDebugAvailable: Bool {
        return UserDefaults.stikDebugExist()
    }

    static func openStikDebug(delegate: LCAppModelDelegate? = nil, urlStr: String? = nil) {
        // AppNextSelfAttachGuard (1.4.7): in the primary container
        // the built-in StikDebug runs in a LiveProcess scene hosted
        // by this very process. Tapping "AppNext" inside it attaches
        // the debugger to the host process itself; the universal
        // script then waits for a brk answer from an idle host while
        // the host scene that presents StikDebug is stopped/hidden,
        // leaving a black screen with no way back (device report
        // 2026-12-13). Route to AppNext2's built-in StikDebug when
        // that container is installed -- attaching to the primary
        // from another container is the proven path -- and only
        // open the embedded copy here when there is no AppNext2
        // (still useful for AppNext2/3 targets and script setup;
        // self-JIT then goes through the built-in JIT enabler).
        if UserDefaults.sideStoreExist() {
            for scheme in ["appnext2", "livecontainer2"] {
                guard let probe = URL(string: "\(scheme)://"),
                      UIApplication.shared.canOpenURL(probe) else {
                    continue
                }
                var components = URLComponents()
                components.scheme = scheme
                components.host = "livecontainer-launch"
                var queryItems = [URLQueryItem(name: "bundle-name",
                                               value: "builtinStikDebug")]
                if let urlStr, !urlStr.isEmpty {
                    queryItems.append(URLQueryItem(
                        name: "open-url",
                        value: Data(urlStr.utf8).base64EncodedString()))
                }
                components.queryItems = queryItems
                guard let launchURL = components.url else {
                    continue
                }
                print("AppNextSelfAttachGuard routing StikDebug to \(scheme)")
                UIApplication.shared.open(launchURL, options: [:]) { success in
                    if !success {
                        LCUtils.openEmbeddedStikDebug(delegate: delegate,
                                                      urlStr: urlStr)
                    }
                }
                return
            }
        }
        openEmbeddedStikDebug(delegate: delegate, urlStr: urlStr)
    }

    static func openEmbeddedStikDebug(delegate: LCAppModelDelegate? = nil, urlStr: String? = nil) {
        let stikDebugApp = LCAppModel(appInfo: BuiltInStikDebugAppInfo.shared, delegate: delegate)

        Task {
            // Always launch in multitask (LiveProcess) mode: a
            // non-multitask guest launch replaces the host process
            // (launchToGuestApp), which looks like AppNext
            // reopening itself. Multitask keeps the host alive.
            // User instruction 2026-12-13: 「StikDebugはAppNext
            // 内蔵にするとAppNext開き直しになるからそこ対策」
            try await stikDebugApp.runApp(multitask: true, bundleIdOverride: "builtinStikDebug", urlStr: urlStr)
        }
    }""", 1),
        # JIT enabler: no shared StikDebug guest installed, but
        # AppNext2 carries one built in -- route stikjit:// there.
        ("""                guard let appToLaunch else {
                    onServerMessage?("StikDebugがAppNextにインストールされていません。")
                    return false
                }""",
         """                guard let appToLaunch else {
                    // Built-in StikDebug in this container: open it
                    // directly (multitask) instead of round-tripping
                    // through another container's URL scheme, which
                    // reopened AppNext. User instruction 2026-12-13.
                    if LCUtils.builtinStikDebugAvailable {
                        onServerMessage?("JITの取得は内蔵StikDebugで続行されます。")
                        LCUtils.openStikDebug(urlStr: launchURLStr)
                        return false
                    }
                    onServerMessage?("StikDebugがAppNextにインストールされていません。")
                    return false
                }""", 1),
    ], 'builtin stikdebug open/jit fallback')

    # --- Swift: app-list toolbar, deep link, stikjit:// --------
    applist = os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                           'AppList', 'LCAppListView.swift')
    replace_in_file(applist, [
        ("""                ToolbarItem(placement: .topBarLeading) {
                    if(UserDefaults.sideStoreExist()) {
                        Button {
                            LCUtils.openSideStore(delegate: self)
                        } label: {
                            IconImageView(icon: BuiltInSideStoreAppInfo.shared.iconIsDarkIcon(darkModeIcon))
                                .frame(width: UIFont.preferredFont(forTextStyle: .body).lineHeight, height: UIFont.preferredFont(forTextStyle: .body).lineHeight)

                        }
                    } else {""",
         """                ToolbarItem(placement: .topBarLeading) {
                    if(UserDefaults.sideStoreExist()) {
                        Button {
                            LCUtils.openSideStore(delegate: self)
                        } label: {
                            IconImageView(icon: BuiltInSideStoreAppInfo.shared.iconIsDarkIcon(darkModeIcon))
                                .frame(width: UIFont.preferredFont(forTextStyle: .body).lineHeight, height: UIFont.preferredFont(forTextStyle: .body).lineHeight)

                        }
                    } else if(LCUtils.builtinStikDebugAvailable) {
                        // AppNext2: built-in StikDebug in the slot
                        // the built-in store has in the primary.
                        Button {
                            LCUtils.openStikDebug(delegate: self)
                        } label: {
                            IconImageView(icon: BuiltInStikDebugAppInfo.shared.iconIsDarkIcon(darkModeIcon))
                                .frame(width: UIFont.preferredFont(forTextStyle: .body).lineHeight, height: UIFont.preferredFont(forTextStyle: .body).lineHeight)

                        }
                        .accessibilityLabel("内蔵StikDebug")
                    } else {""", 1),
        ("""        if appFound == nil && bundleId == "builtinSideStore" {
            appFound = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared)
        }""",
         """        if appFound == nil && bundleId == "builtinSideStore" {
            appFound = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared)
        }

        if appFound == nil && bundleId == "builtinStikDebug"
            && LCUtils.builtinStikDebugAvailable {
            appFound = LCAppModel(appInfo: BuiltInStikDebugAppInfo.shared)
        }""", 1),
        ("""        if url.scheme == "sidestore" && UserDefaults.sideStoreExist() {
            UserDefaults.standard.setValue(url.absoluteString, forKey: "launchAppUrlScheme")
            LCUtils.openSideStore(delegate: self)
            return
        }""",
         """        if url.scheme == "sidestore" && UserDefaults.sideStoreExist() {
            UserDefaults.standard.setValue(url.absoluteString, forKey: "launchAppUrlScheme")
            LCUtils.openSideStore(delegate: self)
            return
        }

        if url.scheme == "stikjit" && LCUtils.builtinStikDebugAvailable {
            UserDefaults.standard.setValue(url.absoluteString, forKey: "launchAppUrlScheme")
            LCUtils.openStikDebug(delegate: self, urlStr: url.absoluteString)
            return
        }""", 1),
        # open-url stikjit:// forwarded from the primary container.
        ("""            guard let appToLaunch = appToLaunch else {
                errorInfo = "lc.appList.schemeCannotOpenError %@".localizeWithFormat(urlToOpen.scheme!)
                errorShow = true
                return
            }""",
         """            guard let appToLaunch = appToLaunch else {
                if urlToOpen.scheme == "stikjit"
                    && LCUtils.builtinStikDebugAvailable {
                    LCUtils.openStikDebug(delegate: self, urlStr: urlToOpen.url!.absoluteString)
                    return
                }
                errorInfo = "lc.appList.schemeCannotOpenError %@".localizeWithFormat(urlToOpen.scheme!)
                errorShow = true
                return
            }""", 1),
    ], 'builtin stikdebug app list')
    # Primary container: AppNextStore keeps the top-left slot and
    # built-in StikDebug sits next to it as a second leading item.
    replace_in_file(applist, [
        ("""                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.appList.openLink".loc, systemImage: "link", action: {""",
         """                ToolbarItem(placement: .topBarLeading) {
                    if(UserDefaults.sideStoreExist() && LCUtils.builtinStikDebugAvailable) {
                        Button {
                            LCUtils.openStikDebug(delegate: self)
                        } label: {
                            IconImageView(icon: BuiltInStikDebugAppInfo.shared.iconIsDarkIcon(darkModeIcon))
                                .frame(width: UIFont.preferredFont(forTextStyle: .body).lineHeight, height: UIFont.preferredFont(forTextStyle: .body).lineHeight)
                        }
                        .accessibilityLabel("内蔵StikDebug")
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.appList.openLink".loc, systemImage: "link", action: {""", 1),
    ], 'builtin stikdebug primary toolbar')
    log('  builtin stikdebug: primary+AppNext2 toolbar/deep-link/JIT routing')


def step_hostsign(tree, hostsign_dir):
    if not hostsign_dir:
        fail('--hostsign is required')
    dest = os.path.join(tree, 'LiveContainerSwiftUI', 'AppNextSign')
    os.makedirs(dest, exist_ok=True)
    copied = 0
    for name in sorted(os.listdir(hostsign_dir)):
        if name.endswith('.swift'):
            shutil.copyfile(os.path.join(hostsign_dir, name),
                            os.path.join(dest, name))
            copied += 1
    if copied < 2:
        fail(f'hostsign sources missing in {hostsign_dir}')
    log(f'  hostsign: {copied} Swift files installed')

    # Settings entry point, right after the JIT-less section.
    settings = os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                            'Settings', 'LCSettingsView.swift')
    anchor = """                    } header: {
                        Text("lc.settings.jitLess".loc)
                    } footer: {
                        Text("lc.settings.jitLessDesc".loc)
                    }
                }"""
    insertion = anchor + """
                Section {
                    NavigationLink {
                        AppNextSignView(mode: .jit)
                    } label: {
                        Text("JIT有効化")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    NavigationLink {
                        AppNextSignView(mode: .signing)
                    } label: {
                        Text("署名・インストール")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button {
                        LCUtils.openStikDebug()
                    } label: {
                        Text("内蔵StikDebugを開く")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } header: {
                    Text("AppNext")
                } footer: {
                    Text("JIT有効化は内蔵StikJITでこのAppNextへJITを付けます（LocalDevVPNとペアリングファイルが必要です）。Apple IDログインはAppNextStoreで行い、証明書は本体へ自動で配置されます。IPAインストールとリフレッシュは「署名・インストール」から行えます。内蔵StikDebugは、本体自身へのアタッチで画面が黒くなるのを避けるため、AppNext2がある場合はAppNext2側の内蔵StikDebugを開きます（本体へのJITはそちらか「JIT有効化」の内蔵JITで付けてください）。AppNext2が無い場合に本体の内蔵StikDebugで「AppNext」自身を選ぶと黒画面になるため選ばないでください。アプリはiOSのネイティブマルチタスク（Split View／Slide Over／ステージマネージャ）で使えます。")
                        .fixedSize(horizontal: false, vertical: true)
                }"""
    replace_in_file(settings, [(anchor, insertion, 1)],
                    'settings hostsign link')

    # AppNext: アップデートタブ（アプリと調整の間）。
    shared = os.path.join(tree, 'LiveContainerSwiftUI', 'Utilities',
                          'Shared.swift')
    replace_in_file(shared, [
        ('    case apps\n    case tweaks',
         '    case apps\n    case updates\n    case tweaks', 1),
    ], 'tab identifier updates')
    tabview = os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                           'LCTabView.swift')
    tweaks_anchor = """            if DataManager.shared.model.multiLCStatus != 2 {
                LCTweaksView()"""
    # Updates tab is primary-only: user instruction 2026-12-13
    # 「Appnext2、3は、アップデートタブなくていい」. (1.3.8 made
    # it always-visible for AppNext2 recognition; recognition is
    # handled by the scheme fixes, so gate it back to the primary
    # container like Sources/Tweaks.)
    updates_tab = """            if DataManager.shared.model.multiLCStatus != 2 {
                AppNextUpdatesView()
                    .tabItem {
                        Label("アップデート", systemImage: "arrow.down.circle")
                    }
                    .tag(LCTabIdentifier.updates)
            }
""" + tweaks_anchor
    replace_in_file(tabview, [(tweaks_anchor, updates_tab, 1)],
                    'updates tab')
    log('  updates tab installed (primary only, between apps and tweaks)')

    # AppNext 1.4.0: JIT auto-enable on launch after the first
    # successful manual enable (「JITを1度有効化したら次から自動に」).
    replace_in_file(tabview, [
        ('        .downloadAlert(helper: downloadHelper)',
         '        .downloadAlert(helper: downloadHelper)\n'
         '        .task { AppNextJITCoordinator.shared.autoEnableIfNeeded() }',
         1),
    ], 'jit auto-enable on launch')
    log('  jit auto-enable launch hook installed')

    # SwiftPM dependencies on the LiveContainerSwiftUI target.
    pbx_path = os.path.join(tree, 'LiveContainer.xcodeproj',
                            'project.pbxproj')
    pbx = open(pbx_path, encoding='utf-8').read()
    ref_entries = ''
    product_entries = ''
    product_refs = ''
    for i, (name, url, product) in enumerate(HOSTSIGN_PACKAGES):
        ref_id = f'AA{i:02d}' + '0' * 19 + '1'
        prod_id = f'AA{i:02d}' + '0' * 19 + '2'
        if name in pbx:
            fail(f'pbxproj already mentions {name}; upstream drift?')
        if url.startswith('http'):
            ref_entries += (
                f'\t\t{ref_id} /* XCRemoteSwiftPackageReference "{name}" */ = {{\n'
                f'\t\t\tisa = XCRemoteSwiftPackageReference;\n'
                f'\t\t\trepositoryURL = "{url}";\n'
                f'\t\t\trequirement = {{\n'
                f'\t\t\t\tbranch = develop;\n'
                f'\t\t\t\tkind = branch;\n'
                f'\t\t\t}};\n'
                f'\t\t}};\n')
            ref_comment = f'XCRemoteSwiftPackageReference "{name}"'
        else:
            ref_entries += (
                f'\t\t{ref_id} /* XCLocalSwiftPackageReference "{url}" */ = {{\n'
                f'\t\t\tisa = XCLocalSwiftPackageReference;\n'
                f'\t\t\trelativePath = {url};\n'
                f'\t\t}};\n')
            ref_comment = f'XCLocalSwiftPackageReference "{url}"'
        product_entries += (
            f'\t\t{prod_id} /* {product} */ = {{\n'
            f'\t\t\tisa = XCSwiftPackageProductDependency;\n'
            f'\t\t\tpackage = {ref_id} /* {ref_comment} */;\n'
            f'\t\t\tproductName = {product};\n'
            f'\t\t}};\n')
        product_refs += f'\t\t\t\t{prod_id} /* {product} */,\n'

    def insert_once(text, anchor, addition, label):
        if text.count(anchor) != 1:
            fail(f'pbxproj anchor {label} count {text.count(anchor)} != 1')
        return text.replace(anchor, addition + anchor)

    pbx = insert_once(pbx, '/* End XCRemoteSwiftPackageReference section */',
                      ref_entries, 'package references')
    pbx = insert_once(pbx, '/* End XCSwiftPackageProductDependency section */',
                      product_entries, 'product dependencies')
    # Project-level packageReferences list.
    def _ref_comment(name, url):
        if url.startswith('http'):
            return f'XCRemoteSwiftPackageReference "{name}"'
        return f'XCLocalSwiftPackageReference "{url}"'

    pbx = insert_once(
        pbx,
        '\t\t\t\t17FCB2D02F1B26B90070E560 /* XCRemoteSwiftPackageReference "swift-asn1" */,\n\t\t\t);',
        ''.join(
            f"\t\t\t\tAA{i:02d}" + '0' * 19
            + f'1 /* {_ref_comment(name, url)} */,\n'
            for i, (name, url, _p) in enumerate(HOSTSIGN_PACKAGES)),
        'project packageReferences')
    # LiveContainerSwiftUI target product dependencies.
    pbx = insert_once(
        pbx,
        '\t\t\t\t17FCB2D12F1B26B90070E560 /* SwiftASN1 */,\n\t\t\t);',
        product_refs, 'target packageProductDependencies')
    open(pbx_path, 'w', encoding='utf-8').write(pbx)
    log('  hostsign: AltSign + minimuxer local SwiftPM deps')


def step_notification(tree, hostsign_dir):
    """Guest local-notification forwarding: replace upstream
    TweakLoader/Notification.m with the AppNext version (host
    bundle ID by default + request rewrite keeping app name /
    title / body, toggle file in the app group, default ON)."""
    src = os.path.join(os.path.dirname(os.path.abspath(hostsign_dir)),
                       'notification', 'Notification.m')
    dest = os.path.join(tree, 'TweakLoader', 'Notification.m')
    if not os.path.exists(src):
        fail(f'notification hook missing: {src}')
    upstream = open(dest, encoding='utf-8').read()
    if 'fixLocalNotification' not in upstream:
        fail('upstream TweakLoader/Notification.m drifted; '
             're-check the AppNext replacement')
    shutil.copyfile(src, dest)
    log('  notification: guest forwarding hook installed')


def step_siriguard(tree, hostsign_dir):
    """Guest Siri Intents guard: guests run under the host
    signature, which cannot carry com.apple.developer.siri on a
    free Apple ID / imported certificate (SiriKit is not
    available with free provisioning and an entitlement outside
    the profile fails install). Guests touching INVocabulary
    (e.g. LINE) therefore die at launch. SiriGuard.m makes the
    SiriKit entry points fail soft in guests when the host
    really lacks the entitlement. The TweakLoader target is a
    file-system synchronized group, so dropping the file into
    TweakLoader/ is enough; assert that shape so an upstream
    project change fails loudly instead of silently dropping
    the guard."""
    src = os.path.join(os.path.dirname(os.path.abspath(hostsign_dir)),
                       'siriguard', 'SiriGuard.m')
    if not os.path.exists(src):
        fail(f'siri guard missing: {src}')
    pbx_path = os.path.join(tree, 'LiveContainer.xcodeproj',
                            'project.pbxproj')
    pbx = open(pbx_path, encoding='utf-8').read()
    if 'PBXFileSystemSynchronizedRootGroup' not in pbx \
            or 'path = TweakLoader;' not in pbx:
        fail('TweakLoader is no longer a synchronized group; '
             'SiriGuard.m would not be compiled')
    # In this project the synchronized group's membership is
    # spelled out in the exception set (every existing .m is
    # listed there); a new file that is not listed is silently
    # left out of the target (observed: archive succeeded but
    # the guard was missing from TweakLoader.dylib). Register
    # SiriGuard.m the same way, count-asserted.
    anchor = '\t\t\t\tTweakLoader.m,\n\t\t\t\t"UIKit+GuestHooks.m",'
    if pbx.count(anchor) != 1:
        fail('TweakLoader membership list drifted; '
             're-check SiriGuard registration')
    pbx = pbx.replace(anchor,
                      '\t\t\t\tSiriGuard.m,\n' + anchor)
    open(pbx_path, 'w', encoding='utf-8').write(pbx)
    dest = os.path.join(tree, 'TweakLoader', 'SiriGuard.m')
    shutil.copyfile(src, dest)
    log('  siriguard: guest SiriKit guard installed')


def step_display_names(tree):
    """User-visible store name literals in host code -> AppNextStore.
    Functional identifiers (builtinSideStore, folder names, bundle
    IDs) are untouched."""
    edits = [
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Views', 'Settings',
                      'LCSettingsView.swift'),
         [('case .SideStore: "SideStore"',
           'case .SideStore: "AppNextStore"', 1),
          ('Text("Nuke SideStore")',
           'Text("AppNextStoreをリセット")', 1)]),
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Views', 'Settings',
                      'LCSettingsView.swift'),
         [('''                    HStack {
                        Image("GitHub")
                        Button("LiveContainer/LiveContainer") {
                            openGitHub()
                        }
                    }
                    HStack {
                        Image("Twitter")
                        Button("khanhduytran0") {
                            openTwitter()
                        }
                    }
                    HStack {
                        Image("GitHub")
                        Button("Huge_Black") {
                            openGitHub2()
                        }
                    }''',
           '''                    HStack {
                        Image("GitHub")
                        Button("d51youkun/AppNext") {
                            openGitHub()
                        }
                    }''', 1),
          ('URL(string: "https://github.com/LiveContainer/LiveContainer")',
           'URL(string: "https://github.com/d51youkun/AppNext")', 1),
          ("""    func openGitHub2() {
        UIApplication.shared.open(URL(string: "https://github.com/hugeBlack")!)
    }
    
    func openTwitter() {
        UIApplication.shared.open(URL(string: "https://twitter.com/khanhduytran0")!)
    }
""", '', 1)]),
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Utilities',
                      'LCUtilsExtensions.swift'),
         [('return "AltStore"', 'return "AppNextStore"', 1),
          ('return "SideStore"', 'return "AppNextStore"', 1)]),
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Views', 'Settings',
                      'LCJITLessDiagnoseView.swift'),
         [('Text("AltStore")', 'Text("AppNextStore")', 1),
          ('Text("SideStore")', 'Text("AppNextStore")', 1)]),
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Models',
                      'LCContainer.swift'),
         [('LCContainer(folderName: "builtinSideStore", name: "SideStore"',
           'LCContainer(folderName: "builtinSideStore", name: "AppNextStore"', 1)]),
        (os.path.join(tree, 'ShareExtension',
                      'ShareExtensionViewModel.swift'),
         [('name: "SideStore",', 'name: "AppNextStore",', 1),
          ('displayName: "SideStore",',
           'displayName: "AppNextStore",', 1)]),
    ]
    for path, pairs in edits:
        replace_in_file(path, pairs, 'display names')


def step_xcstrings(tree):
    path = os.path.join(tree, 'Resources', 'Localizable.xcstrings')
    data = json.load(open(path, encoding='utf-8'))
    strings = data['strings']
    rebranded = 0
    ja_added = 0
    for key, entry in strings.items():
        locs = entry.setdefault('localizations', {})
        for lang, lv in locs.items():
            unit = lv.get('stringUnit')
            if unit and isinstance(unit.get('value'), str):
                new = rebrand(unit['value'])
                if new != unit['value']:
                    unit['value'] = new
                    rebranded += 1
            for plural in (lv.get('variations', {})
                           .get('plural', {}).values()):
                unit = plural.get('stringUnit')
                if unit and isinstance(unit.get('value'), str):
                    new = rebrand(unit['value'])
                    if new != unit['value']:
                        unit['value'] = new
                        rebranded += 1
        if key in JA_FILL and 'ja' not in locs:
            locs['ja'] = {'stringUnit': {'state': 'translated',
                                         'value': JA_FILL[key]}}
            ja_added += 1
    if rebranded < 100:
        fail(f'xcstrings rebrand count suspiciously low: {rebranded}')
    ja_total = sum(1 for e in strings.values()
                   if 'ja' in e.get('localizations', {}))
    log(f'  xcstrings: {rebranded} values rebranded, '
        f'{ja_added} ja fills, ja coverage {ja_total}/{len(strings)}')
    if ja_total < len(strings) - 5:
        fail('ja coverage dropped; upstream added untranslated keys, '
             'extend JA_FILL')
    with open(path, 'w', encoding='utf-8') as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write('\n')


def step_infoplist_strings(tree):
    count = 0
    res = os.path.join(tree, 'Resources')
    for name in sorted(os.listdir(res)):
        if not name.endswith('.lproj'):
            continue
        p = os.path.join(res, name, 'InfoPlist.strings')
        if not os.path.exists(p):
            continue
        raw = open(p, 'rb').read()
        if raw[:6] == b'bplist':
            d = plistlib.loads(raw)
            if not isinstance(d, dict) or not any(
                    k in d for k in ('CFBundleName', 'CFBundleDisplayName')):
                fail(f'{p}: no CFBundleName entry to rewrite')
            for k in ('CFBundleName', 'CFBundleDisplayName'):
                if k in d:
                    d[k] = NEW_NAME
            open(p, 'wb').write(plistlib.dumps(d, fmt=plistlib.FMT_BINARY))
            count += 1
            continue
        encoding = 'utf-16' if raw[:2] in (b'\xff\xfe', b'\xfe\xff') else 'utf-8'
        try:
            text = raw.decode(encoding)
        except UnicodeDecodeError:
            text = raw.decode('utf-16')
            encoding = 'utf-16'
        new = re.sub(r'("CFBundle(?:Display)?Name"\s*=\s*")[^"]*(")',
                     rf'\g<1>{NEW_NAME}\g<2>', text)
        if new == text and NEW_NAME not in text:
            fail(f'{p}: no CFBundleName entry to rewrite')
        if new != text:
            open(p, 'wb').write(new.encode(encoding))
            count += 1
    if count < 20:
        fail(f'InfoPlist.strings rewritten in only {count} locales')
    log(f'  InfoPlist.strings: AppNext in {count} locales')


def step_host_plist_and_settings(tree):
    p = os.path.join(tree, 'LiveContainer', 'Info.plist')
    # Rebrand ONLY the display-name keys. A blanket replace of
    # <string>LiveContainer</string> also rewrites CFBundleExecutable,
    # which then points at a non-existent "AppNext" file (the real
    # executable stays named LiveContainer) and breaks external
    # signers (isideload/AltSign resolve the executable via
    # CFBundleExecutable). The executable name is not user-visible,
    # so it keeps the upstream name.
    replace_in_file(p, [
        ('<key>CFBundleDisplayName</key>\n\t<string>LiveContainer</string>',
         f'<key>CFBundleDisplayName</key>\n\t<string>{NEW_NAME}</string>', 1),
        ('<key>CFBundleName</key>\n\t<string>LiveContainer</string>',
         f'<key>CFBundleName</key>\n\t<string>{NEW_NAME}</string>', 1),
    ], 'host Info.plist')
    text = open(p, encoding='utf-8').read()
    if ('<key>CFBundleExecutable</key>\n\t<string>LiveContainer</string>'
            not in text):
        fail('host Info.plist: CFBundleExecutable is not the upstream '
             'executable name LiveContainer; refusing to ship an IPA '
             'whose CFBundleExecutable does not match the real file')
    root = os.path.join(tree, 'Resources', 'Settings.bundle', 'Root.plist')
    if os.path.exists(root):
        text = open(root, encoding='utf-8').read()
        new = text.replace('LiveContainer', NEW_NAME)
        new = new.replace('SideStore', 'AppNextStore')
        if new != text:
            open(root, 'w', encoding='utf-8').write(new)
            log('  Settings.bundle Root.plist rebranded')


def step_tcc_usage_descriptions(tree):
    """Mic/camera (TCC) for guest apps (2026-12-13).

    Audit: the host Info.plist already carries
    NSMicrophoneUsageDescription / NSCameraUsageDescription
    (English "The guest app is requesting..."), so a guest
    running in the host process can raise the system prompt
    against AppNext's TCC identity. But guests now launch in
    multitask by default (1.4.5 seed), i.e. inside the
    LiveProcess extension process, whose Info.plist carried
    only Calendars/Reminders usage descriptions -- no
    microphone/camera/photo/location/... keys. A guest call
    (LINE voice/video, "マイク／スピーカーに問題が発生しました
    (N1)") then has no usage description to prompt with in
    that process and fails instead of asking.

    Fix: Japanese mic/camera usage descriptions on the host,
    and the full guest permission set (Japanese) on
    LiveProcess, so whichever process the guest runs in, the
    system prompt can appear against AppNext. TCC identity is
    AppNext's (host) either way; guests do not get their own
    TCC entries. Denied-state guidance is appended to the
    Settings footer (iOS never re-prompts after a denial).
    """
    mic = ('AppNext内のアプリが音声通話や録音のために'
           'マイクを使います。許可すると通話できるようになります。')
    cam = ('AppNext内のアプリがビデオ通話や撮影のために'
           'カメラを使います。許可するとビデオ通話できるように'
           'なります。')
    generic = 'AppNext内のアプリがこの許可を要求しています。'
    host = os.path.join(tree, 'LiveContainer', 'Info.plist')
    replace_in_file(host, [
        ('<key>NSCameraUsageDescription</key>\n\t<string>The guest '
         'app is requesting for this permission.</string>',
         f'<key>NSCameraUsageDescription</key>\n\t<string>{cam}</string>',
         1),
        ('<key>NSMicrophoneUsageDescription</key>\n\t<string>The '
         'guest app is requesting for this permission.</string>',
         f'<key>NSMicrophoneUsageDescription</key>\n\t<string>{mic}'
         '</string>', 1),
    ], 'host mic/camera usage descriptions')
    # LiveProcess: mirror the host guest-permission set.
    keys = {
        'NSMicrophoneUsageDescription': mic,
        'NSCameraUsageDescription': cam,
        'NSPhotoLibraryUsageDescription': generic,
        'NSPhotoLibraryAddUsageDescription': generic,
        'NSLocationWhenInUseUsageDescription': generic,
        'NSLocationAlwaysAndWhenInUseUsageDescription': generic,
        'NSContactsUsageDescription': generic,
        'NSFaceIDUsageDescription': generic,
        'NSBluetoothAlwaysUsageDescription': generic,
        'NSLocalNetworkUsageDescription': generic,
        'NSMotionUsageDescription': generic,
        'NSSpeechRecognitionUsageDescription': generic,
        'NSUserTrackingUsageDescription': generic,
        'NSAppleMusicUsageDescription': generic,
        'NSHealthShareUsageDescription': generic,
        'NSHealthUpdateUsageDescription': generic,
        'NSHomeKitUsageDescription': generic,
        'NSSiriUsageDescription': generic,
        'NSAlarmKitUsageDescription': generic,
        'NSBluetoothPeripheralUsageDescription': generic,
        'NSFallDetectionUsageDescription': generic,
        'NSGKFriendListUsageDescription': generic,
        'NSHealthClinicalHealthRecordsShareUsageDescription': generic,
        'NSIdentityUsageDescription': generic,
        'NSLocationUsageDescription': generic,
        'NSNearbyInteractionUsageDescription': generic,
        'NSNearbyInteractionAllowOnceUsageDescription': generic,
        'NSSensorKitUsageDescription': generic,
    }
    # LiveProcess usage descriptions actually come from
    # INFOPLIST_KEY_* build settings (they override the source
    # Info.plist in the packaged appex; verified by IPA check).
    pbx = os.path.join(tree, 'LiveContainer.xcodeproj',
                       'project.pbxproj')
    replace_in_file(pbx, [
        ('INFOPLIST_KEY_NSCameraUsageDescription = '
         '"The guest app is requesting for this permission.";',
         f'INFOPLIST_KEY_NSCameraUsageDescription = "{cam}";', 2),
        ('INFOPLIST_KEY_NSMicrophoneUsageDescription = '
         '"The guest app is requesting for this permission.";',
         f'INFOPLIST_KEY_NSMicrophoneUsageDescription = "{mic}";', 2),
    ], 'LiveProcess INFOPLIST_KEY mic/camera')
    lp = os.path.join(tree, 'LiveProcess', 'Info.plist')
    text = open(lp, encoding='utf-8').read()
    added = 0
    for key, value in keys.items():
        if f'<key>{key}</key>' in text:
            fail(f'LiveProcess Info.plist already has {key}; drift?')
        entry = f'\t<key>{key}</key>\n\t<string>{value}</string>\n'
        anchor = '\t<key>SBAppUsesLocalNotifications</key>'
        if text.count(anchor) != 1:
            fail('LiveProcess Info.plist anchor not unique')
        text = text.replace(anchor, entry + anchor, 1)
        added += 1
    if added != len(keys):
        fail(f'LiveProcess usage descriptions added {added}')
    open(lp, 'w', encoding='utf-8').write(text)
    # Denied-state guidance in the Settings footer, plus a
    # permission request entry (TCC is host-wide; a denied or
    # never-asked guest may never raise the prompt itself).
    settings = os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                            'Settings', 'LCSettingsView.swift')
    replace_in_file(settings, [
        ("""                    Button {
                        LCUtils.openStikDebug()
                    } label: {
                        Text("内蔵StikDebugを開く")
                            .fixedSize(horizontal: false, vertical: true)
                    }""",
         """                    Button {
                        LCUtils.openStikDebug()
                    } label: {
                        Text("内蔵StikDebugを開く")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    NavigationLink {
                        AppNextPermissionView()
                    } label: {
                        Text("マイク／カメラ許可")
                            .fixedSize(horizontal: false, vertical: true)
                    }""", 1),
    ], 'settings permission link')
    replace_in_file(settings, [
        ('アプリはiOSのネイティブマルチタスク（Split View／'
         'Slide Over／ステージマネージャ）で使えます。")',
         'アプリはiOSのネイティブマルチタスク（Split View／'
         'Slide Over／ステージマネージャ）で使えます。'
         'マイク／カメラは、アプリ内の通話などで初めて使うときに'
         '許可ダイアログが出ます。一度「許可しない」を選ぶと'
         '次から出ないため、その場合はiOSの設定 → プライバシーと'
         'セキュリティ → マイク（カメラ）→ AppNextをオンに'
         'してください。")', 1),
    ], 'settings mic/camera denied guidance')
    # Root cause beyond TCC (user: permission granted in
    # Settings, LINE call still fails with N1): app extensions
    # cannot access the camera or microphone at all (Apple
    # platform rule, iMessage extensions excepted). A guest in
    # multitask runs inside the LiveProcess appex, so no TCC
    # grant can make its mic/camera work there -- and CallKit
    # is likewise unavailable in an extension. The 1.4.5
    # multitask-by-default seed therefore broke guest calls.
    # Fix: VoIP guests (UIBackgroundModes contains "voip":
    # LINE / WhatsApp / Telegram / Discord / Signal ...) launch
    # in the host process by default, where mic/camera/CallKit
    # work against AppNext's TCC identity. An explicit per-app
    # multitask setting (.yes) or an explicit multitask launch
    # action still wins.
    model = os.path.join(tree, 'LiveContainerSwiftUI', 'Models',
                         'LCAppModel.swift')
    replace_in_file(model, [
        ("""    public var shouldLaunchInMultitaskMode : Bool {
        get {
            if #available(iOS 16.0, *) {
                return uiIsMultitaskModeSpecificed == .yes ||
                (uiIsMultitaskModeSpecificed == .default && UserDefaults.standard.bool(forKey: "LCLaunchInMultitaskMode"))
            } else {
                return false
            }
        }
    }""",
         """    public var shouldLaunchInMultitaskMode : Bool {
        get {
            if #available(iOS 16.0, *) {
                if uiIsMultitaskModeSpecificed == .yes {
                    return true
                }
                guard uiIsMultitaskModeSpecificed == .default,
                      UserDefaults.standard.bool(forKey: "LCLaunchInMultitaskMode") else {
                    return false
                }
                // AppNext: app extensions cannot use the
                // microphone/camera (or CallKit), so a VoIP
                // guest in multitask (LiveProcess appex) can
                // never call. Launch VoIP guests in the host
                // process by default instead.
                if let bundlePath = appInfo.bundlePath(),
                   let plist = NSDictionary(contentsOfFile: bundlePath + "/Info.plist"),
                   let modes = plist["UIBackgroundModes"] as? [String],
                   modes.contains("voip") {
                    print("AppNextVoIPGuestClassicLaunch \\(bundleIdentifier)")
                    return false
                }
                return true
            } else {
                return false
            }
        }
    }""", 1),
    ], 'voip guest classic launch')
    # PiPManager init grabbed the host audio session
    # (Playback, active) as soon as the multitask dock touched
    # PiPManager.shared, which can fight a guest call's
    # playAndRecord session in another process. Only configure
    # the session when PiP actually starts.
    pip = os.path.join(tree, 'LiveContainerSwiftUI',
                       'MultitaskSupport', 'PiPManager.m')
    replace_in_file(pip, [
        ("""- (instancetype)init {
    NSError* error = nil;
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:&error];
    [[AVAudioSession sharedInstance] setActive:YES withOptions:1 error:&error];
    return self;
}""",
         """- (instancetype)init {
    // AppNext: do not grab the host audio session here; an
    // active Playback session fights guest call audio.
    // Configured in startPiPWithVC: instead.
    return self;
}""", 1),
        ("""- (void)startPiPWithVC:(AppSceneViewController*)vc {
    [self.pipController stopPictureInPicture];""",
         """- (void)startPiPWithVC:(AppSceneViewController*)vc {
    NSError* audioError = nil;
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:&audioError];
    [[AVAudioSession sharedInstance] setActive:YES withOptions:1 error:&audioError];
    [self.pipController stopPictureInPicture];""", 1),
    ], 'pip audio session deferred')
    log(f'  TCC: host mic/camera ja + LiveProcess {added} usage '
        'descriptions + denied guidance + VoIP classic launch')


def step_accent_and_icons(tree, assets):
    accent = os.path.join(tree, 'Resources', 'Assets.xcassets',
                          'AccentColor.colorset', 'Contents.json')
    data = json.load(open(accent, encoding='utf-8'))
    changed = 0
    for entry in data.get('colors', []):
        comp = entry.get('color', {}).get('components')
        if comp:
            comp.update({'red': '0', 'green': '122', 'blue': '255',
                         'alpha': '1.000'})
            entry['color']['color-space'] = 'srgb'
            changed += 1
    if changed < 1:
        fail('AccentColor.colorset has no color entries')
    json.dump(data, open(accent, 'w', encoding='utf-8'), indent=2)
    log(f'  AccentColor -> #007AFF ({changed} entries, host only)')

    icons_dir = os.path.join(assets, 'icons')
    for set_name, prefix in (('AppIcon.appiconset', 'Icon-'),
                             ('AppIconGrey.appiconset', 'Grey-Icon-')):
        dest_dir = os.path.join(tree, 'Resources', 'Assets.xcassets',
                                set_name)
        if not os.path.isdir(dest_dir):
            fail(f'missing {set_name}')
        contents = json.load(open(os.path.join(dest_dir, 'Contents.json'),
                                  encoding='utf-8'))
        replaced = 0
        for image in contents.get('images', []):
            filename = image.get('filename')
            if not filename:
                continue
            # Map upstream filenames to our asset names by pixel size.
            src = None
            for cand in sorted(os.listdir(icons_dir)):
                if not cand.startswith(prefix):
                    continue
                if _png_size(os.path.join(icons_dir, cand)) == \
                        _expected_px(image):
                    src = os.path.join(icons_dir, cand)
                    break
            if src is None:
                fail(f'no {prefix}* asset for {set_name}/{filename} '
                     f'({image})')
            shutil.copyfile(src, os.path.join(dest_dir, filename))
            replaced += 1
        if replaced < 1:
            fail(f'no icons replaced in {set_name}')
        log(f'  {set_name}: {replaced} icons replaced')


def _png_size(path):
    with open(path, 'rb') as f:
        head = f.read(24)
    assert head[:8] == b'\x89PNG\r\n\x1a\n', path
    return int.from_bytes(head[16:20], 'big')


def _expected_px(image):
    size = image.get('size', '')
    scale = image.get('scale', '1x')
    try:
        pt = float(size.split('x')[0])
        factor = float(scale.rstrip('x'))
    except (ValueError, IndexError):
        return None
    return round(pt * factor)


def step_version(tree, version):
    pbx = os.path.join(tree, 'LiveContainer.xcodeproj', 'project.pbxproj')
    text = open(pbx, encoding='utf-8').read()
    text, n1 = re.subn(r'MARKETING_VERSION = [^;]+;',
                       f'MARKETING_VERSION = {version};', text)
    text, n2 = re.subn(r'CURRENT_PROJECT_VERSION = [^;]+;',
                       f'CURRENT_PROJECT_VERSION = {version};', text)
    if n1 < 1 or n2 < 1:
        fail(f'version fields not found (marketing {n1}, project {n2})')
    open(pbx, 'w', encoding='utf-8').write(text)
    log(f'  version {version} written ({n1} marketing, {n2} project)')

def step_native_multitask(tree):
    """iOS native multitasking (user instruction 2026-12-13).

    「iOSのネイティブマルチタスクに対応(APpNext内のアプリを
    マルチタスクで使える。)」

    The host already declares UIApplicationSupportsMultipleScenes
    and has no UIRequiresFullScreen, so Split View / Slide Over /
    Stage Manager can place it -- but LCTabView.closeDuplicatedWindow
    destroyed every second Main scene, which defeated native
    multi-window use. Allow multiple Main windows instead.

    Guest apps: the existing LiveProcess multitask already has a
    native-window mode (MultitaskMode.nativeWindow, each guest in
    its own iOS window scene), but it defaulted to virtualWindow
    and guests defaulted to non-multitask launch (which replaces
    the host process). Seed once: nativeWindow mode +
    launch-in-multitask by default. The user can change both back
    in Settings > マルチタスク; the seed runs only once.

    Wall: a guest still runs inside LiveProcess/host scenes, not
    as its own installed app, so iOS treats windows as AppNext
    windows (dock/app-switcher identity is AppNext's), and
    classic-mode / non-shared guests may still need the old
    single-process launch.
    """
    tabview = os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                           'LCTabView.swift')
    replace_in_file(tabview, [
        ("""    func closeDuplicatedWindow() {
        if let session = sceneDelegate.window?.windowScene?.session, DataManager.shared.model.mainWindowOpened {
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { e in
                print(e)
            }
        } else {
            shouldToggleMainWindowOpen = true
        }
        DataManager.shared.model.mainWindowOpened = true
    }""",
         """    func closeDuplicatedWindow() {
        // AppNext: iOS native multitasking (Split View / Slide
        // Over / Stage Manager) -- allow multiple Main windows
        // instead of destroying the second scene.
        shouldToggleMainWindowOpen = true
        DataManager.shared.model.mainWindowOpened = true
    }""", 1),
        ('        .downloadAlert(helper: downloadHelper)',
         '        .downloadAlert(helper: downloadHelper)\n'
         '        .task { AppNextNativeMultitaskSeed.runOnce() }',
         1),
    ], 'native multitask tabview')
    # Seed helper appended to Shared.swift (same module).
    shared = os.path.join(tree, 'LiveContainerSwiftUI', 'Utilities',
                          'Shared.swift')
    text = open(shared, encoding='utf-8').read()
    if 'AppNextNativeMultitaskSeed' in text:
        fail('AppNextNativeMultitaskSeed already present; drift?')
    text += """

// AppNext iOS native multitasking seed (2026-12-13): native-window
// multitask mode + launch guests in multitask by default, once.
// Settings > マルチタスク can change both afterwards.
enum AppNextNativeMultitaskSeed {
    static func runOnce() {
        let marker = "AppNextNativeMultitaskSeedVersion"
        guard UserDefaults.standard.integer(forKey: marker) < 1 else {
            return
        }
        UserDefaults.standard.set(1, forKey: marker)
        // MultitaskMode.nativeWindow == 1 (app-group defaults).
        LCUtils.appGroupUserDefault.set(1, forKey: "LCMultitaskMode")
        UserDefaults.standard.set(true, forKey: "LCLaunchInMultitaskMode")
    }
}
"""
    open(shared, 'w', encoding='utf-8').write(text)
    log('  native multitask: multiple Main windows + native-window seed')


def step_multitask_bookmark_fix(tree):
    """Fix 1.4.5 multitask crash (insertObject nil in
    AppSceneViewController init, primary + AppNext2).

    Root cause: 1.4.5 launches built-in StikDebug always in
    multitask mode and seeds multitask-by-default (which also
    routes the built-in store there). Built-in guests
    (builtinStikDebug / builtinSideStore) have no bundle under
    Documents/Applications, so findBundleWithBundleId: returns
    nil, bundle.bundleURL is nil, its bookmark data is nil, and
    the unchecked [bookmarks addObject:nil] throws
    -[__NSArrayM insertObject:atIndex:]: object cannot be nil.
    The same unchecked add crashed for a private guest whose
    Tweaks folder did not exist yet.

    Fix at the source, not just a nil guard: built-in guests
    bookmark their real home folder (Documents/StikDebug or
    Documents/SideStore, created first) as the first bookmark,
    which is exactly what LiveProcess expects as
    specifiedSideStoreContainerPath. Private guests create
    their container/Tweaks folders before bookmarking. Every
    bookmark is still nil-checked before insertion, and
    LiveProcess skips unresolvable bookmarks instead of
    subscript-assigning nil into its array.
    """
    scene = os.path.join(tree, 'LiveContainerSwiftUI',
                         'MultitaskSupport',
                         'AppSceneViewController.m')
    replace_in_file(scene, [
        ("""    NSExtensionItem *item = [NSExtensionItem new];
    NSMutableArray* bookmarks = [NSMutableArray array];
    NSMutableDictionary *userInfo = @{
        @"hostUrlScheme": NSUserDefaults.lcAppUrlScheme,
        @"selected": _bundleId,
        @"selectedContainer": _dataUUID,
        @"bookmarks": bookmarks,
        @"lcHomePath": NSHomeDirectory(),
    }.mutableCopy;""",
         """    NSExtensionItem *item = [NSExtensionItem new];
    NSMutableArray* bookmarks = [NSMutableArray array];
    // AppNext 1.4.6: built-in guests have no Applications bundle,
    // so the old unchecked bookmark adds inserted nil and crashed
    // (primary + AppNext2). Bookmark the real home folder for
    // built-ins, create guest folders before bookmarking, and
    // never insert a nil bookmark.
    void (^addBookmark)(NSURL*, BOOL) = ^(NSURL *url, BOOL createDirectory) {
        if(!url) {
            NSLog(@"AppNextMultitaskBookmarkSkipped nil-url");
            return;
        }
        if(createDirectory) {
            [NSFileManager.defaultManager createDirectoryAtURL:url withIntermediateDirectories:YES attributes:nil error:nil];
        }
        NSData *bookmarkData = [url bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0];
        if(bookmarkData) {
            [bookmarks addObject:bookmarkData];
        } else {
            NSLog(@"AppNextMultitaskBookmarkSkipped %@", url.path);
        }
    };
    NSMutableDictionary *userInfo = @{
        @"hostUrlScheme": NSUserDefaults.lcAppUrlScheme ?: @"",
        @"selected": _bundleId ?: @"",
        @"selectedContainer": _dataUUID ?: @"",
        @"bookmarks": bookmarks,
        @"lcHomePath": NSHomeDirectory(),
    }.mutableCopy;""", 1),
        ("""    NSURL *docURL = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"LCSharePrivateDataWithLiveProcess"]) {
        NSData* bookmarkData = [docURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0];
        [bookmarks addObject:bookmarkData];
    } else {
        bool isSharedApp = false;
        NSBundle* bundle = [LCSharedUtils findBundleWithBundleId:bundleId isSharedAppOut:&isSharedApp];
        // when mutlitask with private app, we can restrict its sandbox to only its own container
        if (!isSharedApp) {
            NSURL *dataURL = [docURL URLByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@", dataUUID]];
            NSURL *tweaksURL = [docURL URLByAppendingPathComponent:@"Tweaks"];
            [bookmarks addObject:[bundle.bundleURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0]];
            NSData* containerBookmark = [dataURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0];
            if(containerBookmark) {
                [bookmarks addObject:containerBookmark];
            }
            [bookmarks addObject:[tweaksURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0]];
        }
    }""",
         """    NSURL *docURL = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
    BOOL isBuiltinGuest = [bundleId isEqualToString:@"builtinStikDebug"]
        || [bundleId isEqualToString:@"builtinSideStore"];
    if (isBuiltinGuest) {
        // First bookmark must be the guest home folder:
        // LiveProcess stores it as specifiedSideStoreContainerPath.
        NSString *homeName = [bundleId isEqualToString:@"builtinStikDebug"]
            ? @"StikDebug" : @"SideStore";
        addBookmark([docURL URLByAppendingPathComponent:homeName], YES);
    } else if ([NSUserDefaults.standardUserDefaults boolForKey:@"LCSharePrivateDataWithLiveProcess"]) {
        addBookmark(docURL, NO);
    } else {
        bool isSharedApp = false;
        NSBundle* bundle = [LCSharedUtils findBundleWithBundleId:bundleId isSharedAppOut:&isSharedApp];
        // when mutlitask with private app, we can restrict its sandbox to only its own container
        if (!isSharedApp) {
            NSURL *tweaksURL = [docURL URLByAppendingPathComponent:@"Tweaks"];
            if(bundle) {
                addBookmark(bundle.bundleURL, NO);
            } else {
                NSLog(@"AppNextMultitaskBookmarkSkipped no-bundle %@", bundleId);
            }
            if(dataUUID.length > 0) {
                NSURL *dataURL = [docURL URLByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@", dataUUID]];
                addBookmark(dataURL, YES);
            }
            addBookmark(tweaksURL, YES);
        }
    }""", 1),
    ], 'multitask bookmark crash fix')
    liveprocess = os.path.join(tree, 'LiveProcess', 'main.m')
    replace_in_file(liveprocess, [
        ("""        bookmarkedUrls[i] = [NSURL URLByResolvingBookmarkData:bookmarks[i] options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&error];
        access = [bookmarkedUrls[i] startAccessingSecurityScopedResource];""",
         """        NSURL *resolvedURL = [NSURL URLByResolvingBookmarkData:bookmarks[i] options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&error];
        if(resolvedURL) {
            [bookmarkedUrls addObject:resolvedURL];
            access = [resolvedURL startAccessingSecurityScopedResource] || access;
        }""", 1),
    ], 'multitask bookmark resolve guard')
    log('  multitask bookmark: built-in home + nil-safe bookmarks')



def step_1411_fixes(tree):
    """1.4.11 fixes (2026-12-13 device reports): built-in store
    black screen, LINE black, black multitask windows left in
    the app switcher, StikDebug entry invisible in My Apps
    ("StikDebug内蔵じゃないじゃん"), guest dlopen failure
    "Library not loaded: /Library/Frameworks/CydiaSubstrate
    .framework/CydiaSubstrate" from a guest tweak dylib.

    1. 1.4.5 seeded native-window multitask + multitask-by-
       default; built-in store/guests then launch as LiveProcess
       native-window scenes that come up black. Seed v2 back to
       virtual-window + classic default (capability stays in
       Settings), and launch the built-in store explicitly in
       the host process.
    2. Primary StikDebug was a third topBarLeading ToolbarItem
       with a framework-generated icon; the iPad toolbar dropped
       it. Merge store + StikDebug into one leading item with a
       visible text+symbol StikDebug label.
    3. Rewrite the absolute substrate dependency in-place to
       @rpath/CydiaSubstrate.framework/CydiaSubstrate (shorter)
       in the guest executable and every guest dylib/framework,
       copy the bundled substrate into guest Frameworks at patch
       time, bump patch revision so existing guests re-patch.
    """
    applist = os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                           'AppList', 'LCAppListView.swift')
    frame = ('.frame(width: UIFont.preferredFont(forTextStyle: .body)'
             '.lineHeight, height: UIFont.preferredFont(forTextStyle: '
             '.body).lineHeight)')
    replace_in_file(applist, [
        ("""                ToolbarItem(placement: .topBarLeading) {
                    if(UserDefaults.sideStoreExist()) {
                        Button {
                            LCUtils.openSideStore(delegate: self)
                        } label: {
                            IconImageView(icon: BuiltInSideStoreAppInfo.shared.iconIsDarkIcon(darkModeIcon))
                                """ + frame + """

                        }
                    } else if(LCUtils.builtinStikDebugAvailable) {
                        // AppNext2: built-in StikDebug in the slot
                        // the built-in store has in the primary.
                        Button {
                            LCUtils.openStikDebug(delegate: self)
                        } label: {
                            IconImageView(icon: BuiltInStikDebugAppInfo.shared.iconIsDarkIcon(darkModeIcon))
                                """ + frame + """

                        }
                        .accessibilityLabel("内蔵StikDebug")
                    } else {""",
         """                ToolbarItem(placement: .topBarLeading) {
                    if(UserDefaults.sideStoreExist()) {
                        // AppNextStikDebugToolbarVisible: store and
                        // StikDebug share ONE leading toolbar item;
                        // a third leading item was dropped by the
                        // iPad toolbar (2026-12-13).
                        HStack(spacing: 14) {
                            Button {
                                LCUtils.openSideStore(delegate: self)
                            } label: {
                                IconImageView(icon: BuiltInSideStoreAppInfo.shared.iconIsDarkIcon(darkModeIcon))
                                    """ + frame + """
                            }
                            .accessibilityLabel("AppNextStore")
                            if(LCUtils.builtinStikDebugAvailable) {
                                Button {
                                    LCUtils.openStikDebug(delegate: self)
                                } label: {
                                    Label("StikDebug", systemImage: "ladybug.fill")
                                        .labelStyle(.titleAndIcon)
                                        .font(.subheadline)
                                }
                                .accessibilityLabel("内蔵StikDebug")
                            }
                        }
                    } else if(LCUtils.builtinStikDebugAvailable) {
                        Button {
                            LCUtils.openStikDebug(delegate: self)
                        } label: {
                            Label("StikDebug", systemImage: "ladybug.fill")
                                .labelStyle(.titleAndIcon)
                                .font(.subheadline)
                        }
                        .accessibilityLabel("内蔵StikDebug")
                    } else {""", 1),
        ("""                ToolbarItem(placement: .topBarLeading) {
                    if(UserDefaults.sideStoreExist() && LCUtils.builtinStikDebugAvailable) {
                        Button {
                            LCUtils.openStikDebug(delegate: self)
                        } label: {
                            IconImageView(icon: BuiltInStikDebugAppInfo.shared.iconIsDarkIcon(darkModeIcon))
                                """ + frame + """
                        }
                        .accessibilityLabel("内蔵StikDebug")
                    }
                }

""", "", 1),
    ], '1411 toolbar stikdebug visible')

    ext = os.path.join(tree, 'LiveContainerSwiftUI', 'Utilities',
                       'LCUtilsExtensions.swift')
    replace_in_file(ext, [
        ("""        Task {
            try await sideStoreApp.runApp(bundleIdOverride: "builtinSideStore", urlStr: urlStr)
        }""",
         """        Task {
            // AppNextBuiltinStoreClassicLaunch: never route the
            // built-in store through a LiveProcess multitask
            // scene; that came up black (2026-12-13).
            print("AppNextBuiltinStoreClassicLaunch")
            try await sideStoreApp.runApp(multitask: false, bundleIdOverride: "builtinSideStore", urlStr: urlStr)
        }""", 1),
    ], '1411 builtin store classic launch')

    shared = os.path.join(tree, 'LiveContainerSwiftUI', 'Utilities',
                          'Shared.swift')
    replace_in_file(shared, [
        ("""        guard UserDefaults.standard.integer(forKey: marker) < 1 else {
            return
        }
        UserDefaults.standard.set(1, forKey: marker)
        // MultitaskMode.nativeWindow == 1 (app-group defaults).
        LCUtils.appGroupUserDefault.set(1, forKey: "LCMultitaskMode")
        UserDefaults.standard.set(true, forKey: "LCLaunchInMultitaskMode")""",
         """        guard UserDefaults.standard.integer(forKey: marker) < 2 else {
            return
        }
        UserDefaults.standard.set(2, forKey: marker)
        // AppNextNativeMultitaskSeedV2: v1 seeded native-window
        // multitask + multitask-by-default, leaving black
        // guest/store windows on device (2026-12-13). Restore
        // virtual-window + classic default once; Settings can
        // re-enable native windows afterwards.
        print("AppNextNativeMultitaskSeedV2")
        LCUtils.appGroupUserDefault.set(0, forKey: "LCMultitaskMode")
        UserDefaults.standard.set(false, forKey: "LCLaunchInMultitaskMode")""", 1),
    ], '1411 multitask seed v2')

    macho = os.path.join(tree, 'LiveContainer', 'LCMachOUtils.m')
    substrate_fn = (
        '// AppNextSubstrateRewrite: guest tweak dylibs linked\n'
        '// against the absolute jailbreak substrate path die in\n'
        '// dyld before TweakLoader runs. Rewrite in-place to\n'
        '// the @rpath form (bundled substrate is copied into\n'
        '// the guest Frameworks folder at patch time).\n'
        'static void AppNextRewriteSubstrateDeps(struct mach_header_64 *header) {\n'
        '    if(!header || header->magic != MH_MAGIC_64) {\n'
        '        return;\n'
        '    }\n'
        '    struct load_command *command = (struct load_command *)((uint8_t *)header + sizeof(struct mach_header_64));\n'
        '    for(uint32_t i = 0; i < header->ncmds; i++) {\n'
        '        if(command->cmdsize == 0) {\n'
        '            break;\n'
        '        }\n'
        '        if(command->cmd == LC_LOAD_DYLIB || command->cmd == LC_LOAD_WEAK_DYLIB\n'
        '           || command->cmd == LC_REEXPORT_DYLIB || command->cmd == LC_LOAD_UPWARD_DYLIB) {\n'
        '            struct dylib_command *dylib = (struct dylib_command *)command;\n'
        '            char *name = (char *)dylib + dylib->dylib.name.offset;\n'
        '            if(strcmp(name, "/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate") == 0) {\n'
        '                const char *replacement = "@rpath/CydiaSubstrate.framework/CydiaSubstrate";\n'
        '                memset(name, 0, strlen(name));\n'
        '                strcpy(name, replacement);\n'
        '                printf("AppNextSubstrateRewrite %s\\n", replacement);\n'
        '            }\n'
        '        }\n'
        '        command = (struct load_command *)((void *)command + command->cmdsize);\n'
        '    }\n'
        '}\n'
        '\n'
    )
    replace_in_file(macho, [
        ('int LCPatchExecSlice(const char *path, struct mach_header_64 *header, bool doInject) {',
         substrate_fn +
         'int LCPatchExecSlice(const char *path, struct mach_header_64 *header, bool doInject) {\n'
         '    AppNextRewriteSubstrateDeps(header);', 1),
        ('void LCPatchAppBundleFixupARM64eSlice(NSURL *bundleURL) {',
         'static void AppNextRewriteSubstrateInFile(NSString *path) {\n'
         '    LCParseMachO(path.fileSystemRepresentation, false, ^(const char *slicePath, struct mach_header_64 *header, int fd, void *filePtr) {\n'
         '        if(header->cputype == CPU_TYPE_ARM64) {\n'
         '            AppNextRewriteSubstrateDeps(header);\n'
         '        }\n'
         '    });\n'
         '}\n'
         '\n'
         'void LCPatchAppBundleFixupARM64eSlice(NSURL *bundleURL) {', 1),
        ("""        if ([fileURL.pathExtension isEqualToString:@"dylib"]) {
            LCPatchMachOFixupARM64eSlice(fileURL.path.fileSystemRepresentation);""",
         """        if ([fileURL.pathExtension isEqualToString:@"dylib"]) {
            AppNextRewriteSubstrateInFile(fileURL.path);
            LCPatchMachOFixupARM64eSlice(fileURL.path.fileSystemRepresentation);""", 1),
        ("""            NSURL *executableURL = [fileURL URLByAppendingPathComponent:executableName];
            LCPatchMachOFixupARM64eSlice(executableURL.path.fileSystemRepresentation);""",
         """            NSURL *executableURL = [fileURL URLByAppendingPathComponent:executableName];
            AppNextRewriteSubstrateInFile(executableURL.path);
            LCPatchMachOFixupARM64eSlice(executableURL.path.fileSystemRepresentation);""", 1),
    ], '1411 substrate rewrite')

    appinfo = os.path.join(tree, 'LiveContainerSwiftUI', 'Models',
                           'LCAppInfo.m')
    replace_in_file(appinfo, [
        ('    int currentPatchRev = 7;',
         '    int currentPatchRev = 8; // AppNext 1.4.11 substrate', 1),
        ("""        if (!is32bit) {
            LCPatchAppBundleFixupARM64eSlice([NSURL fileURLWithPath:appPath]);""",
         """        if (!is32bit) {
            LCPatchAppBundleFixupARM64eSlice([NSURL fileURLWithPath:appPath]);
            // AppNextSubstrateGuestCopy: rewritten @rpath
            // substrate deps resolve inside guest Frameworks.
            NSString *substrateSrc = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"Frameworks/CydiaSubstrate.framework"];
            NSString *substrateDst = [appPath stringByAppendingPathComponent:@"Frameworks/CydiaSubstrate.framework"];
            if([fm fileExistsAtPath:substrateSrc] && ![fm fileExistsAtPath:substrateDst]) {
                [fm createDirectoryAtPath:[appPath stringByAppendingPathComponent:@"Frameworks"] withIntermediateDirectories:YES attributes:nil error:nil];
                [fm copyItemAtPath:substrateSrc toPath:substrateDst error:nil];
                NSLog(@"AppNextSubstrateGuestCopy %@", substrateDst);
            }""", 1),
    ], '1411 substrate guest copy')
    log('  1411: toolbar/store/multitask-seed/substrate fixes')


def step_1412_fixes(tree):
    """1.4.12 fixes (2026-12-13 device reports on 1.4.11):
    - AppNext2 built-in StikDebug tap crashes with
      -[__NSPlaceholderDictionary initWithObjects:forKeys:count:]
      attempt to insert nil object from objects[2] in
      AppSceneViewController init (selectedContainer).
    - Built-in store and normal guests (YouTube Music etc.)
      launch to a black screen; black windows pile up in the
      app switcher.

    Root cause chain: built-in guests' LCContainer folderName
    was "" and LCAppModel often had no selected container for
    them (default folder never matches ""), so selectedContainer
    was nil/empty all the way into launchMultitaskGuestApp ->
    DecoratedAppSceneViewController -> AppSceneViewController
    (dictionary nil crash on hosts without the 1.4.6 guard,
    e.g. an AppNext2 generated earlier), MultitaskManager
    registered the empty container, and the container-lock
    lookup for "" could match a stale multitask lock and
    reroute the launch back to the same container, leaving a
    black scene/window. Normal guests hit the same stale-lock /
    multitasking reroute paths.

    Fix at the source: built-in containers get stable non-empty
    IDs, runApp always selects a container and never writes an
    empty selectedContainer, multitask launch normalizes
    bundleId/dataUUID (error instead of black screen when the
    bundle is unknown), container-lock helpers ignore nil/empty
    folder names and purge the legacy "" lock, bootstrap never
    reroutes built-in guests through the container lock, and
    seed v3 forces virtual-window + classic (non-multitask)
    default launch once more so the normal launch path is the
    reliable default again.
    """
    # Built-in container IDs: stable and non-empty.
    container = os.path.join(tree, 'LiveContainerSwiftUI',
                             'Models', 'LCContainer.swift')
    replace_in_file(container, [
        ('let container = LCContainer(folderName: "", name: "SideStore", isShared: false)',
         'let container = LCContainer(folderName: "builtinSideStore", name: "SideStore", isShared: false) // AppNextBuiltinContainerID', 1),
    ], '1412 builtin store container id')
    # StikDebug container is added by step_builtin_stikdebug with
    # folderName ""; rewrite that anchor in this file's source is
    # not possible at runtime, so patch the generated Swift here
    # (step order: builtin_stikdebug runs before this step).
    replace_in_file(container, [
        ('let container = LCContainer(folderName: "", name: "StikDebug", isShared: false)',
         'let container = LCContainer(folderName: "builtinStikDebug", name: "StikDebug", isShared: false) // AppNextBuiltinContainerID', 1),
    ], '1412 builtin stikdebug container id')

    # runApp: always select a container; never persist empty
    # selectedContainer.
    model = os.path.join(tree, 'LiveContainerSwiftUI', 'Models',
                         'LCAppModel.swift')
    replace_in_file(model, [
        ("""        if let containerFolderName {
            uiSelectedContainer = uiContainers.first { $0.folderName == containerFolderName } ?? uiSelectedContainer
        }""",
         """        if let containerFolderName {
            uiSelectedContainer = uiContainers.first { $0.folderName == containerFolderName } ?? uiSelectedContainer
        }
        // AppNextBuiltinContainerID: built-in guests used to end
        // up with no selected container (nil selectedContainer
        // crashed multitask launch / black-screened classic
        // launch). Always fall back to the first container.
        if uiSelectedContainer == nil {
            uiSelectedContainer = uiContainers.first
        }
        print("AppNextBuiltinContainerID runApp selected=\(uiSelectedContainer?.folderName ?? "nil")")""", 1),
        ('        UserDefaults.standard.set(uiSelectedContainer?.folderName, forKey: "selectedContainer")',
         """        let selectedFolder = uiSelectedContainer?.folderName
        UserDefaults.standard.set((selectedFolder?.isEmpty == false ? selectedFolder : bundleIdOverride) ?? appInfo.relativeBundlePath, forKey: "selectedContainer")""", 1),
    ], '1412 runapp container selection')

    # Multitask launch: normalize IDs, fail loudly not black.
    lcutils_m = os.path.join(tree, 'LiveContainerSwiftUI',
                             'Utilities', 'LCUtils.m')
    replace_in_file(lcutils_m, [
        ("""    NSUserDefaults *lcUserDefaults = NSUserDefaults.standardUserDefaults;
    NSString* bundleId = [lcUserDefaults stringForKey:@"selected"];
    NSString* dataUUID = [lcUserDefaults stringForKey:@"selectedContainer"];""",
         """    NSUserDefaults *lcUserDefaults = NSUserDefaults.standardUserDefaults;
    NSString* bundleId = [lcUserDefaults stringForKey:@"selected"];
    NSString* dataUUID = [lcUserDefaults stringForKey:@"selectedContainer"];
    // AppNextBuiltinContainerID: nil/empty dataUUID inserted
    // into the userInfo dictionary crashed AppSceneViewController
    // (objects[2]) and empty IDs matched stale container locks,
    // leaving black windows. Normalize here at the source.
    if(bundleId.length == 0) {
        NSError *error = [NSError errorWithDomain:displayName ?: @"AppNext" code:3 userInfo:@{NSLocalizedDescriptionKey: @"起動するアプリが特定できませんでした。AppNextを再起動してからもう一度試してください。"}];
        if (completionHandler) completionHandler(nil, error);
        return;
    }
    if(dataUUID.length == 0) {
        dataUUID = bundleId;
        NSLog(@"AppNextBuiltinContainerID multitask dataUUID fallback %@", dataUUID);
    }""", 1),
    ], '1412 multitask launch normalize')

    # AppSceneViewController: normalize at init too (defense in
    # depth for regenerated containers / deep links).
    scene = os.path.join(tree, 'LiveContainerSwiftUI',
                         'MultitaskSupport',
                         'AppSceneViewController.m')
    replace_in_file(scene, [
        ("""    self.delegate = delegate;
    self.dataUUID = dataUUID;
    self.bundleId = bundleId;""",
         """    self.delegate = delegate;
    // AppNextBuiltinContainerID: never carry nil/empty IDs into
    // the userInfo dictionary, scene persistence identifier, or
    // multitask registration.
    self.bundleId = bundleId.length > 0 ? bundleId : @"builtinGuest";
    self.dataUUID = dataUUID.length > 0 ? dataUUID : self.bundleId;
    bundleId = self.bundleId;
    dataUUID = self.dataUUID;""", 1),
    ], '1412 scene vc normalize')

    # Container lock: ignore nil/empty, purge legacy "" lock.
    shared_m = os.path.join(tree, 'LiveContainer',
                            'LCSharedUtils.m')
    replace_in_file(shared_m, [
        ("""+ (NSString*)getContainerUsingLCSchemeWithFolderName:(NSString*)folderName {
    NSURL* infoPath = [self containerLockPath];""",
         """+ (NSString*)getContainerUsingLCSchemeWithFolderName:(NSString*)folderName {
    // AppNextBuiltinContainerID: empty folder names matched a
    // stale multitask lock for "" and rerouted launches back to
    // the same container (black screen). Never lock-match them.
    if(folderName.length == 0) {
        return nil;
    }
    NSURL* infoPath = [self containerLockPath];""", 1),
        ("""+ (void)setContainerUsingByLC:(NSString*)lc folderName:(NSString*)folderName auditToken:(uint64_t)val57 {
    NSURL* infoPath = [self containerLockPath];""",
         """+ (void)setContainerUsingByLC:(NSString*)lc folderName:(NSString*)folderName auditToken:(uint64_t)val57 {
    if(folderName.length == 0 || lc.length == 0) {
        return;
    }
    NSURL* infoPath = [self containerLockPath];""", 1),
        ("""        [lcUserDefaults setObject:launchBundleId forKey:@"selected"];
        [lcUserDefaults setObject:containerFolderName forKey:@"selectedContainer"];""",
         """        [lcUserDefaults setObject:launchBundleId forKey:@"selected"];
        // AppNextBuiltinContainerID: deep links for built-in
        // guests carry no container-folder-name; setObject:nil
        // would throw. Fall back to the bundle id.
        [lcUserDefaults setObject:containerFolderName.length > 0 ? containerFolderName : launchBundleId forKey:@"selectedContainer"];""", 1),
    ], '1412 container lock guards')

    # Bootstrap: built-in guests never reroute via container lock;
    # empty selectedContainer is treated as absent.
    boot = os.path.join(tree, 'LiveContainer', 'LCBootstrap.m')
    replace_in_file(boot, [
        ("""    NSString* runningLC = [LCSharedUtils getContainerUsingLCSchemeWithFolderName:selectedContainer];""",
         """    // AppNextBuiltinContainerID: built-in store/StikDebug must
    // launch in this container, never reroute through a stale
    // container lock (black screen, 2026-12-13).
    NSString* runningLC = isSideStore ? nil : [LCSharedUtils getContainerUsingLCSchemeWithFolderName:selectedContainer];""", 1),
    ], '1412 bootstrap builtin no reroute')

    # MultitaskManager: never register empty containers (that
    # made isMultitasking() stick true and blocked classic
    # launches behind the multitask alert / black windows).
    manager = os.path.join(tree, 'LiveContainerSwiftUI',
                           'MultitaskSupport',
                           'MultitaskManager.swift')
    replace_in_file(manager, [
        ("""    @objc class func registerMultitaskContainer(container: String) {
        usingMultitaskContainers.append(container)
    }""",
         """    @objc class func registerMultitaskContainer(container: String) {
        // AppNextBuiltinContainerID
        guard !container.isEmpty else { return }
        if !usingMultitaskContainers.contains(container) {
            usingMultitaskContainers.append(container)
        }
    }""", 1),
    ], '1412 multitask manager guard')

    # Seed v3: virtual window + classic default, once more.
    shared = os.path.join(tree, 'LiveContainerSwiftUI',
                          'Utilities', 'Shared.swift')
    replace_in_file(shared, [
        ("""        guard UserDefaults.standard.integer(forKey: marker) < 2 else {
            return
        }
        UserDefaults.standard.set(2, forKey: marker)""",
         """        guard UserDefaults.standard.integer(forKey: marker) < 3 else {
            return
        }
        UserDefaults.standard.set(3, forKey: marker)
        // AppNextClassicLaunchSeedV3: normal guests and the
        // built-in store still black-screened on 1.4.11; make
        // the reliable classic launch path the default again.
        print("AppNextClassicLaunchSeedV3")""", 1),
    ], '1412 classic launch seed v3')
    log('  1412: builtin container ID / nil-lock / classic seed fixes')


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--tree', required=True, help='upstream source tree')
    ap.add_argument('--assets', required=True, help='appnext/assets dir')
    ap.add_argument('--patch', required=True)
    ap.add_argument('--hostsign', required=True)
    ap.add_argument('--jithelper', required=True,
                    help='appnext/jithelper dir')
    ap.add_argument('--stikjit-xcframework', required=True,
                    help='pinned StikJIT.xcframework fetched by CI')
    ap.add_argument('--version', required=True)
    args = ap.parse_args()
    step_patch(args.tree, args.patch)
    step_multi_container(args.tree)
    step_builtin_stikdebug(args.tree)
    step_native_multitask(args.tree)
    step_multitask_bookmark_fix(args.tree)
    step_1411_fixes(args.tree)
    step_1412_fixes(args.tree)
    step_hostsign(args.tree, args.hostsign)
    step_jit(args.tree, args.jithelper, args.stikjit_xcframework,
             fail, log)
    step_notification(args.tree, args.hostsign)
    step_siriguard(args.tree, args.hostsign)
    step_display_names(args.tree)
    step_xcstrings(args.tree)
    step_infoplist_strings(args.tree)
    step_host_plist_and_settings(args.tree)
    step_tcc_usage_descriptions(args.tree)
    step_accent_and_icons(args.tree, args.assets)
    step_version(args.tree, args.version)
    log('TRANSFORM OK')


if __name__ == '__main__':
    main()
