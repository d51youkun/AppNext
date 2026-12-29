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
from share_transform import step_share_links  # noqa: E402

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
    LaunchPriorityLC(scheme: "appnext2", displayName: "AppNext",
                     aliases: ["livecontainer2"]),
    LaunchPriorityLC(scheme: "appnext3", displayName: "AppNext",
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
    replace_in_file(multi, [
        ('                Text(lcName)',
         '                AppNextSlotLabel(slot: String(lcName.suffix(1)))', 1),
        ('                    Text(item.displayName)',
         '                    AppNextSlotLabel(slot: String(item.scheme.suffix(1)))', 1),
        ('private struct LaunchPriorityLC:',
         """struct AppNextSlotLabel: View {
    let slot: String
    var body: some View {
        HStack {
            Image(uiImage: AppNextIconSource.hostIcon() ?? UIImage())
                .resizable().frame(width: 32, height: 32).cornerRadius(7)
                .overlay(alignment: .bottomTrailing) {
                    if slot == "2" || slot == "3" {
                        Text(slot).font(.caption2.bold()).foregroundColor(.white)
                            .frame(width: 15, height: 15).background(Color.blue, in: Circle())
                    }
                }
            Text("AppNext")
        }
    }
}

private struct LaunchPriorityLC:""", 1),
    ], 'multi-container install button label')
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
                newHomePath = [docPath stringByAppendingPathComponent:isBuiltinStikDebug ? @"StikDebug" : @"AppNextStore"];
            }
        } else {
            newHomePath = [docPath stringByAppendingPathComponent:isBuiltinStikDebug ? @"StikDebug" : @"AppNextStore"];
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

    // AppNext2 only: the built-in StikDebug takes the place the
    // built-in store has in the primary container. Primary and
    // AppNext3 never select it.
    if([selectedApp isEqualToString:@"builtinStikDebug"] && stikDebugExist) {
        NSString *hostScheme = isLiveProcess ? [lcUserDefaults stringForKey:@"hostUrlScheme"] : lcAppUrlScheme;
        if([hostScheme isEqualToString:@"appnext2"] || [hostScheme isEqualToString:@"livecontainer2"]) {
            isSideStore = true;
            isBuiltinStikDebug = true;
        }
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
                container.resolvedContainerURL = LCPath.docPath.appendingPathComponent("AppNextStore")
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

    // AppNext2 built-in StikDebug: available only in the second
    // container, where it takes the built-in store's slot.
    static var builtinStikDebugAvailable: Bool {
        guard UserDefaults.stikDebugExist() else {
            return false
        }
        let scheme = LCUtils.appUrlScheme()?.lowercased()
        return scheme == "appnext2" || scheme == "livecontainer2"
    }

    static func openStikDebug(delegate: LCAppModelDelegate? = nil, urlStr: String? = nil) {
        let stikDebugApp = LCAppModel(appInfo: BuiltInStikDebugAppInfo.shared, delegate: delegate)

        Task {
            try await stikDebugApp.runApp(bundleIdOverride: "builtinStikDebug", urlStr: urlStr)
        }
    }""", 1),
        # JIT enabler: no shared StikDebug guest installed, but
        # AppNext2 carries one built in -- route stikjit:// there.
        ("""                guard let appToLaunch else {
                    onServerMessage?("StikDebugがAppNextにインストールされていません。")
                    return false
                }""",
         """                guard let appToLaunch else {
                    // AppNext2 has StikDebug built in (the slot the
                    // built-in store has in the primary container).
                    if let appNext2URL = URL(string: "appnext2://open-url?url=\\(encodedStr)"),
                       UIApplication.shared.canOpenURL(appNext2URL) {
                        onServerMessage?("JITの取得はAppNextの内蔵StikDebugで続行されます。")
                        await UIApplication.shared.open(appNext2URL)
                        return false
                    }
                    onServerMessage?("StikDebugがAppNextにインストールされていません。右下に2のバッジがあるAppNextをインストールすると内蔵StikDebugが使えます。")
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
    log('  builtin stikdebug: AppNext2 toolbar/deep-link/JIT routing')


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
                    }
                    NavigationLink {
                        AppNextSignView(mode: .signing)
                    } label: {
                        Text("署名・インストール")
                    }
                } header: {
                    Text("AppNext")
                } footer: {
                    Text("JIT有効化は内蔵StikJITでこのAppNextへJITを付けます（LocalDevVPNとペアリングファイルが必要です）。Apple IDログインはAppNextStoreで行い、証明書は本体へ自動で配置されます。IPAインストールとリフレッシュは「署名・インストール」から行えます。")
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
    # 1.5.9 minimal footprint: a guest carrying its own
    # injection (frida-gadget / h5frida / H5GG, detected by
    # the host and recorded as AppNextExistingInjection in
    # LCAppInfo) must not get the non-essential TweakLoader
    # hooks. Essential container emulation (home/tmp paths,
    # NSUserDefaults, keychain, file-manager and dyld image
    # handling in LCBootstrap/Tweaks) is untouched; only the
    # URL/scene routing, document-picker and background-task
    # identifier hooks bail out here, notification forwarding
    # bails in our Notification.m, and SideStoreSupport
    # (brand strings etc.) is not loaded because the host
    # sets dontInjectTweakLoader/dontLoadTweakLoader for
    # such guests. SiriGuard stays: it only makes SiriKit
    # entry points fail soft instead of dying at launch.
    guard = ('    if ([NSUserDefaults.guestAppInfo'
             '[@\"AppNextExistingInjection\"] boolValue]) return;\n')
    for name, anchor in (
        ('UIKit+GuestHooks.m',
         'static void UIKitGuestHooksInit() {\n'
         '    if(!NSUserDefaults.lcGuestAppId) return;\n'),
        ('DocumentPicker.m',
         'static void NSFMGuestHooksInit() {\n'
         '    if(!NSUserDefaults.lcGuestAppId) return;\n'),
        ('BackgroundTasks.m',
         'static void BackgroundTasksGuestHooksInit(void) {\n'),
    ):
        path = os.path.join(tree, 'TweakLoader', name)
        text = open(path, encoding='utf-8').read()
        if text.count(anchor) != 1:
            fail(f'TweakLoader/{name} constructor anchor '
                 f'count {text.count(anchor)} != 1; '
                 're-check minimal-footprint guard')
        text = text.replace(anchor, anchor + guard, 1)
        open(path, 'w', encoding='utf-8').write(text)
    log('  minimal footprint: non-essential guest hooks '
        'skip existing-injection guests')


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
         [('LCContainer(folderName: "", name: "SideStore"',
           'LCContainer(folderName: "", name: "AppNextStore"', 1)]),
        (os.path.join(tree, 'ShareExtension',
                      'ShareExtensionViewModel.swift'),
         [('name: "SideStore",', 'name: "AppNextStore",', 1),
          ('displayName: "SideStore",',
           'displayName: "AppNextStore",', 1)]),
    ]

    # Brand/English sweep (2026-12-13): user-visible literals that
    # survived the earlier rebrand. Functional identifiers untouched.
    edits += [
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Views', 'Settings',
                      'LCSettingsView.swift'),
         [('case .StikJITLC: "StikDebug (Another LiveContainer/Multitask)"',
           'case .StikJITLC: "StikDebug（別のAppNext／マルチタスク）"', 1),
          ('case .StosDebugLC: "StosDebug (Another LiveContainer/Multitask)"',
           'case .StosDebugLC: "StosDebug（別のAppNext／マルチタスク）"', 1),
          ('case .SideJITServer: "SideJITServer/JITStreamer 2.0"',
           'case .SideJITServer: "NextJITServer/JITStreamer 2.0"', 1),
          ('Text("Ignore JIT on Launching App")',
           'Text("アプリ起動時のJITを無視")', 1),
          ('Text("Keep Selected App when Quit")',
           'Text("終了時に選択中のアプリを保持")', 1),
          ('Text("Wait For Debugger")', 'Text("デバッガを待つ")', 1),
          ('Text("Allow Private Data access from LiveProcess")',
           'Text("LiveProcessからのプライベートデータアクセスを許可")', 1),
          ('Text("Disable LiveProcess watchdog termination")',
           'Text("LiveProcessのウォッチドッグ終了を無効化")', 1),
          ('Text("Export Cert")', 'Text("証明書を書き出す")', 1),
          ('Text("Export Dyld")', 'Text("Dyldを書き出す")', 1),
          ('Text("Export Main Bundle")',
           'Text("メインバンドルを書き出す")', 1),
          ('Text("Reset Symbol Offsets")',
           'Text("シンボルオフセットをリセット")', 1),
          ('Text("Show FLEX Overlay")', 'Text("FLEXオーバーレイを表示")', 1),
          ('Text("Developer Settings")', 'Text("開発者設定")', 1)]),
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Views', 'AppList',
                      'LCAppListView.swift'),
         [('Button("Help", systemImage: "questionmark")',
           'Button("ヘルプ", systemImage: "questionmark")', 1),
          ('Picker("Sort by", selection:', 'Picker("並び替え", selection:', 1),
          ('Label("Sort by", systemImage:', 'Label("並び替え", systemImage:', 1)]),
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Views', 'AppList',
                      'AppSettings', 'LCAppSettingsView.swift'),
         [('Text("No file selected")', 'Text("ファイルが選択されていません")', 1)]),
        (os.path.join(tree, 'ShareExtension',
                      'ShareExtensionViews.swift'),
         [('.navigationTitle(Text("LiveContainer"))',
           '.navigationTitle(Text("AppNext"))', 1)]),
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Views', 'Settings',
                      'LCJITLessDiagnoseView.swift'),
         [('.navigationTitle(isLiveProcess ? "LiveProcess Entitlements" : "LiveContainer Entitlements")',
           '.navigationTitle(isLiveProcess ? "LiveProcessのエンタイトルメント" : "AppNextのエンタイトルメント")', 1),
          ('Text("LiveContainer Entitlements".loc)',
           'Text("AppNextのエンタイトルメント")', 1),
          ('Text("LiveProcess Entitlements".loc)',
           'Text("LiveProcessのエンタイトルメント")', 1)]),
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Views', 'Settings',
                      'DataManagement', 'LCDataManagementView.swift'),
         [('desc: "LiveContainer Bundle"', 'desc: "AppNextバンドル"', 1)]),
        (os.path.join(tree, 'LiveContainerSwiftUI', 'Utilities',
                      'LCUtilsExtensions.swift'),
         [('onServerMessage?("JIT acquisition will continue in StosDebug.")',
           'onServerMessage?("JITの取得はStosDebugで続行されます。")', 1),
          ('onServerMessage?("JIT acquisition will continue in StikDebug.")',
           'onServerMessage?("JITの取得はStikDebugで続行されます。")', 1),
          ('onServerMessage?("JIT acquisition will continue in the default browser.")',
           'onServerMessage?("JITの取得はデフォルトブラウザで続行されます。")', 1),
          ('onServerMessage?("Unable to get App Name, Please try again.")',
           'onServerMessage?("アプリ名を取得できませんでした。もう一度お試しください。")', 1),
          ('onServerMessage?("Checking mount status...")',
           'onServerMessage?("マウント状態を確認しています…")', 1),
          ('onServerMessage?("Your device is currently mounting the developer disk image. Leave your device on and connected. Once this finishes, you can run JitStreamer again.")',
           'onServerMessage?("デバイスは現在、開発者ディスクイメージをマウントしています。デバイスの電源を入れたまま接続し、完了したらJitStreamerを再度実行してください。")', 1)]),
    ]
    # Repeated / interpolated server messages.
    lcutils = os.path.join(tree, 'LiveContainerSwiftUI', 'Utilities',
                           'LCUtilsExtensions.swift')
    replace_in_file(lcutils, [
        ('onServerMessage?("Please make sure the VPN is connected if the server is not in your local network.")',
         'onServerMessage?("サーバーがローカルネットワーク内にない場合は、VPNが接続されていることを確認してください。")', 2),
        ('"Contacting SideJITServer at ', '"NextJITServerに接続しています: ', 1),
        ('"Failed to contact SideJITServer: ', '"NextJITServerへの接続に失敗しました: ', 1),
        ('"Contacting JitStreamer-EB server at ', '"JitStreamer-EBサーバーに接続しています: ', 1),
        ('"Failed to contact JitStreamer-EB server: ', '"JitStreamer-EBサーバーへの接続に失敗しました: ', 1),
        ('"Mounting failed with unknown error."', '"不明なエラーでマウントに失敗しました。"', 1),
        ('"Check \\(JITStresmerEBAddress)/mount_status for mounting status."',
         '"マウント状態は \\(JITStresmerEBAddress)/mount_status で確認してください。"', 1),
    ], 'display names server messages')
    # LaunchAppExtension shortcut description/errors (visible in
    # Shortcuts). Brand names replaced, text Japanese.
    launch = os.path.join(tree, 'LaunchAppExtension',
                          'LaunchAppIntent.swift')
    if os.path.exists(launch):
        text = open(launch, encoding='utf-8').read()
        pairs = [
            ('Not a livecontainer URL!', 'AppNextのURLではありません。'),
            ('Not a livecontainer launch URL!', 'AppNextの起動URLではありません。'),
            ('URLComponents failed to initialize.', '起動URLを読み取れません。'),
            ('No bundle-name parameter found.', '起動するアプリが指定されていません。'),
            ('Failed to find AppInfo!', 'アプリ情報が見つかりません。'),
            ('Failed to load AppInfo!', 'アプリ情報を読み込めません。'),
            ('unable to construct new url', '起動URLを作成できません。'),
            ('// sanitize url', 'let intentStart = ProcessInfo.processInfo.systemUptime'),
            ('let appInfoURL = appBundle.url(forResource: "LCAppInfo", withExtension: "plist")',
             """let direct = appBundle.bundleURL.appendingPathComponent("LCAppInfo.plist")
        let appInfoURL = FileManager.default.fileExists(atPath: direct.path)
            ? direct : appBundle.url(forResource: "LCAppInfo", withExtension: "plist")"""),
            ('lcSharedDefaults.set(schemeToLaunch, forKey: "LCLaunchExtensionScheme")',
             """lcSharedDefaults.set(intentStart, forKey: "AppNextIntentStart")
            NSLog("[AppNext] 起動準備 %.2f ms", (ProcessInfo.processInfo.systemUptime - intentStart) * 1000)
            lcSharedDefaults.set(schemeToLaunch, forKey: "LCLaunchExtensionScheme")"""),
            ('static var title: LocalizedStringResource { "Launch App" }',
             'static var title: LocalizedStringResource { "アプリを起動" }'),
            ('@Parameter(title: "Launch URL")',
             '@Parameter(title: "起動URL")'),
            ('This action directly launches an app in normal mode in LiveContainer. To get the launch URL, open LiveContainer, hold the app, tap \\"Add to Home Screen\\" -> \\"Copy Launch URL\\"',
             'このアクションは、AppNextで通常モードのアプリを直接起動します。起動URLを取得するには、AppNextを開いてアプリを長押しし、「ホーム画面に追加」→「起動URLをコピー」をタップしてください。'),
            ('Failed to start extension \\(error). To use the Launch App shortcut, reinstall LiveContainer with LaunchAppExtension and ShareExtension installed. If you use SideStore, choose \\"Keep App Extensions (Use Main Profile)\\". If you use Impactor, choose \\"Only Register Main Bundle\\". For other sideloaders, select keep all extensions, i.e. DO NOT Remove any extension.',
             '拡張の起動に失敗しました（\\(error)）。「アプリを起動」ショートカットを使うには、LaunchAppExtensionとShareExtensionを含めてAppNextを再インストールしてください。署名時はすべてのアプリ拡張を保持し、削除しないでください。'),
            ('lcSharedDefaults failed to initialize, because no app group was found. Did you sign LiveContainer correctly?',
             'アプリグループが見つからないため初期化に失敗しました。AppNextが正しく署名されているか確認してください。'),
        ]
        for old, new in pairs:
            if text.count(old) != 1:
                fail(f'LaunchAppIntent brand text count '
                     f'{text.count(old)} != 1 for {old[:40]!r}')
            text = text.replace(old, new)
        open(launch, 'w', encoding='utf-8').write(text)
        log('  display names: LaunchAppIntent shortcut text Japanese')
    for path, pairs in edits:
        replace_in_file(path, pairs, 'display names')


JA_OVERRIDE = {
    'lc.helpView.title': 'AppNextの使いかた',
    'lc.helpView.text1': '設定でJITレスモードを設定して、JITなしでAppNextを使用します。\n\n**JITレスモードを有効化する際に問題がある場合は、設定内のJITレス診断ページを確認してください。**\n\nアプリをインストールするには、｢＋｣ ボタンを押してください。\n\nアプリ固有の設定、修正、ホーム画面にアプリを追加するには、アプリを長押ししてください。',
    'lc.helpView.text2': '一般的な問題は[AppNext FAQ](https://appnext.by-youhei.workers.dev/faq/)を確認してください。\n\nバグや互換性の問題が発生した場合は[GitHub Issues](https://github.com/d51youkun/AppNext/issues)に報告してください。',
}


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
        if key in JA_OVERRIDE:
            locs['ja'] = {'stringUnit': {'state': 'translated',
                                         'value': JA_OVERRIDE[key]}}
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

    # Permission usage descriptions -> Japanese (host + LiveProcess).
    # The guest-app wording is kept, just in Japanese.
    for rel in (('LiveContainer', 'Info.plist'),
                ('LiveContainer.xcodeproj', 'project.pbxproj'),
                ('LiveProcess', 'Info.plist')):
        pp = os.path.join(tree, *rel)
        if not os.path.exists(pp):
            continue
        text = open(pp, encoding='utf-8').read()
        n = text.count('The guest app is requesting for this permission.')
        if n < 3:
            fail(f'{pp}: usage description count {n} < 3 (drift?)')
        text = text.replace(
            'The guest app is requesting for this permission.',
            'ゲストアプリがこの許可をリクエストしています。')
        open(pp, 'w', encoding='utf-8').write(text)
        log(f'  usage descriptions Japanese in {"/".join(rel)} x{n}')
    root = os.path.join(tree, 'Resources', 'Settings.bundle', 'Root.plist')
    if os.path.exists(root):
        text = open(root, encoding='utf-8').read()
        new = text.replace('LiveContainer', NEW_NAME)
        new = new.replace('SideStore', 'AppNextStore')
        if new != text:
            open(root, 'w', encoding='utf-8').write(new)
            log('  Settings.bundle Root.plist rebranded')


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



def step_rollback_seed(tree):
    """Rollback to the working 1.4.4 launch behaviour (user:
    「まだダメ。動いてた時に戻して」 2026-12-13).

    1.4.5+ seeded native-window multitask + multitask-by-default
    into device defaults; reverting the code alone would leave
    those values behind. On first launch of the rollback build,
    reset them to the 1.4.4 defaults (virtual window, classic
    launch) and drop the stale container lock left by the
    1.4.11/1.4.12 black-window launches. Runs once (marker);
    Settings > マルチタスク can change both afterwards.
    """
    tabview = os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                           'LCTabView.swift')
    replace_in_file(tabview, [
        ('        .task { AppNextJITCoordinator.shared.autoEnableIfNeeded() }',
         '        .task { AppNextRollbackSeed.runOnce() }\n'
         '        .task { AppNextJITCoordinator.shared.autoEnableIfNeeded() }',
         1),
    ], 'rollback seed launch hook')
    shared = os.path.join(tree, 'LiveContainerSwiftUI',
                          'Utilities', 'Shared.swift')
    text = open(shared, encoding='utf-8').read()
    if 'AppNextRollbackSeed' in text:
        fail('AppNextRollbackSeed already present; drift?')
    text += """

// AppNext rollback seed (2026-12-13): back to the working 1.4.4
// defaults -- virtual-window multitask, classic (non-multitask)
// guest launch -- and drop the stale container lock.
enum AppNextRollbackSeed {
    static func runOnce() {
        let marker = "AppNextRollbackSeedVersion"
        guard UserDefaults.standard.integer(forKey: marker) < 1 else {
            return
        }
        UserDefaults.standard.set(1, forKey: marker)
        print("AppNextRollbackSeed")
        LCUtils.appGroupUserDefault.set(0, forKey: "LCMultitaskMode")
        UserDefaults.standard.set(false, forKey: "LCLaunchInMultitaskMode")
        if let group = LCSharedUtils.appGroupPath() {
            let lock = group.appendingPathComponent(
                "LiveContainer/containerLock.plist")
            try? FileManager.default.removeItem(at: lock)
        }
    }
}
"""
    open(shared, 'w', encoding='utf-8').write(text)
    log('  rollback seed: virtual window + classic launch defaults')


def step_extras(tree, hostsign_dir):
    """1.5.0: アイコン書き出し / 通知 / ウィジェット / 権限画面と、
    ショートカット起動の高速化、アップデート1タップ化。

    - 設定に4画面へのリンク（実体は hostsign/AppNextExtras.swift、
      step_hostsign がコピー済み）。
    - 通知: 起動時に許可リクエスト＋前面表示/タップ起動
      （従来はトグル操作時だけ許可を求めていたため、既定ONでも
      許可が無く転送通知が捨てられていた）。
    - ショートカット高速化: 起動直後の各種チェックを深リンク
      起動の後ろへ回す（0.6秒遅延）。起動経路自体は不変。
    - アップデート1タップ: アップデートタブからの更新は
      isUpdate フラグ付きで渡し、同一Bundle IDの既存アプリを
      自動で置き換える（「新規インストール／置き換え」選択
      アラートを出さない）。新規インストールは従来通り。
    """
    settings = os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                            'Settings', 'LCSettingsView.swift')
    anchor = """                    NavigationLink {
                        AppNextSignView(mode: .signing)
                    } label: {
                        Text("署名・インストール")
                    }"""
    links = anchor + """
                    NavigationLink {
                        AppNextIconExportView()
                    } label: {
                        Text("アイコンの書き出し")
                    }
                    NavigationLink {
                        AppNextNotificationView()
                    } label: {
                        Text("通知")
                    }
                    NavigationLink {
                        AppNextWidgetSettingsView()
                    } label: {
                        Text("ウィジェット")
                    }
                    NavigationLink {
                        AppNextPermissionsView()
                    } label: {
                        Text("権限")
                    }"""
    replace_in_file(settings, [(anchor, links, 1)], 'settings extras links')

    tabview = os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                           'LCTabView.swift')
    replace_in_file(tabview, [
        ("""        .task {
            closeDuplicatedWindow()
            checkLastLaunchError()
            checkTeamId()
            checkAndSaveBundleId()
            checkGetTaskAllow()
            checkPrivateContainerBookmark()
        }""",
         """        .task {
            closeDuplicatedWindow()
            checkLastLaunchError()
            AppNextNotificationSetup.setup()
            // ショートカット/深リンク起動を先に通すため、起動時
            // チェックは少し遅らせる（起動経路自体は不変）。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                // AppNextVPN answering server: start early in
                // the background so WireGuard handshake works
                // whenever it is turned on (retry loop inside,
                // never blocks the UI).
                AppNextJITCoordinator.shared
                    .startAppNextVPNServerIfNeeded()
                checkTeamId()
                checkAndSaveBundleId()
                checkGetTaskAllow()
                checkPrivateContainerBookmark()
            }
        }""", 1),
    ], 'tabview notification setup + deferred checks')

    # アップデートタブ: 更新フラグ付き・遅延なしで渡す。
    updates = os.path.join(tree, 'LiveContainerSwiftUI', 'AppNextSign',
                           'AppNextUpdatesView.swift')
    replace_in_file(updates, [
        ("""        withAnimation { sharedModel.selectedTab = .apps }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NotificationCenter.default.post(
                name: NSNotification.InstallAppNotification,
                object: ["url": downloadURL])
        }""",
         """        withAnimation { sharedModel.selectedTab = .apps }
        // アップデートは1タップ: 既存アプリを自動で置き換える
        // フラグ付きで即渡す（選択UIなし）。
        NotificationCenter.default.post(
            name: NSNotification.InstallAppNotification,
            object: ["url": downloadURL, "isUpdate": true])""", 1),
    ], 'updates tab one-tap')

    applist = os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                           'AppList', 'LCAppListView.swift')
    replace_in_file(applist, [
        ("""            if let obj2 = obj.object as? [String: Any], let installUrl = obj2["url"] as? URL {
                Task { await installFromUrl(urlStr: installUrl.absoluteString) }
            }""",
         """            if let obj2 = obj.object as? [String: Any], let installUrl = obj2["url"] as? URL {
                let isUpdate = obj2["isUpdate"] as? Bool ?? false
                Task { await installFromUrl(urlStr: installUrl.absoluteString, isUpdate: isUpdate) }
            }""", 1),
        ('    func installFromUrl(urlStr: String) async {',
         '    func installFromUrl(urlStr: String, isUpdate: Bool = false) async {', 1),
        ('                try await installIpaFile(installUrl)',
         '                try await installIpaFile(installUrl, isUpdate: isUpdate)', 1),
        ('            try await installIpaFile(destinationURL)',
         '            try await installIpaFile(destinationURL, isUpdate: isUpdate)', 1),
        ('    func installIpaFile(_ url:URL) async throws {',
         '    func installIpaFile(_ url:URL, isUpdate: Bool = false) async throws {', 1),
        # 更新時は同一Bundle IDの既存アプリを自動置き換えし、
        # 「新規／置き換え」選択アラートを出さない。
        ("""            guard let installOptionChosen = await installReplaceAlert.open() else {""",
         """            let installOptionChosen: AppReplaceOption?
            if isUpdate, let existing = sameBundleIdApp.first {
                // アップデートは1タップ: 既存のインストール先
                // （同じApp ID/コンテナ）を自動で置き換える。
                installOptionChosen = AppReplaceOption(
                    isReplace: true,
                    nameOfFolderToInstall: existing.appInfo.relativeBundlePath,
                    appToReplace: existing)
            } else {
                installOptionChosen = await installReplaceAlert.open()
            }
            guard let installOptionChosen else {""", 1),
    ], 'applist one-tap update')
    # AppNext2/3生成アイコン: 右下に2/3バッジ。生成時に本体
    # アイコンへ描いてloose PNGとして入れ、IconFilesを差し替える。
    lcutils = os.path.join(tree, 'LiveContainerSwiftUI', 'Utilities',
                           'LCUtils.m')
    badge_anchor = """    [infoDict addEntriesFromDictionary:extraInfoDict];"""
    badge_code = """    // AppNext2/3: badge the icon with 2/3 at bottom-right.
    {
        NSString *badgeText = nil;
        if ([newBundleName hasSuffix:@"2"]) badgeText = @"2";
        if ([newBundleName hasSuffix:@"3"]) badgeText = @"3";
        UIImage *baseIcon = [UIImage imageNamed:@"AppIcon"];
        if (badgeText && baseIcon) {
            CGSize size = CGSizeMake(1024, 1024);
            UIGraphicsImageRenderer *renderer =
                [[UIGraphicsImageRenderer alloc] initWithSize:size];
            UIImage *badged = [renderer imageWithActions:
                ^(UIGraphicsImageRendererContext *ctx) {
                [baseIcon drawInRect:CGRectMake(0, 0, size.width, size.height)];
                CGFloat d = 360;
                CGRect rect = CGRectMake(size.width - d - 40,
                                         size.height - d - 40, d, d);
                [UIColor.whiteColor setFill];
                [[UIBezierPath bezierPathWithOvalInRect:
                    CGRectInset(rect, -18, -18)] fill];
                [[UIColor colorWithRed:0 green:122.0/255.0 blue:1 alpha:1]
                    setFill];
                [[UIBezierPath bezierPathWithOvalInRect:rect] fill];
                NSDictionary *attrs = @{
                    NSFontAttributeName:
                        [UIFont systemFontOfSize:240 weight:UIFontWeightBold],
                    NSForegroundColorAttributeName: UIColor.whiteColor,
                };
                CGSize ts = [badgeText sizeWithAttributes:attrs];
                [badgeText drawAtPoint:CGPointMake(rect.origin.x + (d - ts.width) / 2,
                                                   rect.origin.y + (d - ts.height) / 2)
                        withAttributes:attrs];
            }];
            NSData *png = UIImagePNGRepresentation(badged);
            NSURL *appDir = [tmpPayloadPath URLByAppendingPathComponent:@"App.app"];
            for (NSString *name in @[@"AppNextBadgeIcon@2x.png",
                                     @"AppNextBadgeIcon@3x.png",
                                     @"AppNextBadgeIcon.png"]) {
                [png writeToURL:[appDir URLByAppendingPathComponent:name]
                     atomically:YES];
            }
            [infoDict removeObjectForKey:@"CFBundleIconName"];
            infoDict[@"CFBundleIcons"] = @{@"CFBundlePrimaryIcon": @{
                @"CFBundleIconFiles": @[@"AppNextBadgeIcon"]}};
            infoDict[@"CFBundleIcons~ipad"] = @{@"CFBundlePrimaryIcon": @{
                @"CFBundleIconFiles": @[@"AppNextBadgeIcon"]}};
        }
    }
""" + badge_anchor + """    // AppNext2/3でも表示名は全部「AppNext」（2026-12-18指示）。
    // ステータスバー・ホーム画面・Appスイッチャー・設定・通知に
    // 出る名前を統一し、区別はアイコン右下の2/3バッジだけにする。
    // バンドルID・URLスキーム・実行ファイル名（内部識別）は不変。
    infoDict[@"CFBundleDisplayName"] = @"AppNext";
    infoDict[@"CFBundleName"] = @"AppNext";
    {
        NSURL *appDir2 = [tmpPayloadPath URLByAppendingPathComponent:@"App.app"];
        NSArray<NSString *> *entries =
            [NSFileManager.defaultManager contentsOfDirectoryAtPath:appDir2.path
                                                              error:nil];
        for (NSString *entry in entries) {
            if (![entry hasSuffix:@".lproj"]) continue;
            NSURL *stringsURL = [[appDir2 URLByAppendingPathComponent:entry]
                URLByAppendingPathComponent:@"InfoPlist.strings"];
            NSMutableDictionary *strings =
                [NSMutableDictionary dictionaryWithContentsOfURL:stringsURL];
            if (!strings) continue;
            strings[@"CFBundleDisplayName"] = @"AppNext";
            strings[@"CFBundleName"] = @"AppNext";
            [strings writeToURL:stringsURL atomically:YES];
        }
    }
"""
    replace_in_file(lcutils, [(badge_anchor, badge_code, 1)],
                    'container badge icon + display name AppNext')
    # 1.5.5: AppNextVPN entry at the very bottom of Settings
    # (below About, above the version label) plus the store
    # start-wizard button hook.
    version_anchor = """                VStack{
                    Text(LCUtils.getVersionInfo())"""
    vpn_section = """                Section {
                    NavigationLink {
                        AppNextVPNView()
                    } label: {
                        Text("AppNextVPN")
                    }
                } header: {
                    Text("AppNextVPN")
                } footer: {
                    Text("WireGuard用AppNextVPN.confとAdGuard DNSプロファイル（AppNextDNS）の書き出し・手順。設定→JIT有効化からも開けます。")
                }

""" + version_anchor
    replace_in_file(settings, [(version_anchor, vpn_section, 1)],
                    'settings bottom AppNextVPN link')

    hooks_path = os.path.join(tree, 'SideStoreSupport',
                              'SideStoreHooks.m')
    wizard = open(os.path.join(hostsign_dir,
                               'AppNextVPNWizard.m'),
                  encoding='utf-8').read()
    hooks = open(hooks_path, encoding='utf-8').read()
    if 'SSInstallAppNextVPNWizardHook' in hooks:
        fail('AppNextVPN wizard hook already present')
    hooks += '\n' + wizard + '\n'
    open(hooks_path, 'w', encoding='utf-8').write(hooks)
    replace_in_file(hooks_path, [
        ('void installSideStoreHooks(void) {',
         'void SSInstallAppNextVPNWizardHook(void);\n'
         'void installSideStoreHooks(void) {\n'
         '    SSInstallAppNextVPNWizardHook();', 1),
    ], 'store wizard AppNextVPN hook install')
    # Device-endpoint error (VPN tunnel up but peer IP
    # unreachable) in Japanese with the remedy.
    replace_in_file(hooks_path, [
        ('    if ([lower containsString:@"-1001"] ||',
         '    if ([lower containsString:@"deviceendpoint"] ||\n'
         '        [lower containsString:@"tunnel peer ip"]) {\n'
         '        return @"VPNトンネルは上がっていますが、端末へ届いていません。WireGuardでAppNextVPNがオンか、AppNextを開いたままか確認して、少し待ってからもう一度試してください（AppNextがVPNの応答をします）。";\n'
         '    }\n'
         '    if ([lower containsString:@"-1001"] ||', 1),
    ], 'device endpoint error Japanese')
    log('  extras: icon export/notification/widget/permissions, '
        'shortcut speed, one-tap update, AppNext2/3 badge icons, '
        'AppNextVPN settings-bottom + store wizard entry')


def step_grandslam_identity(tree, hostsign_dir):
    """1.6.4: サインイン失敗 -20970 対策。

    2026-12-25 の Apple GrandSlam 変更で、SRP init が認められた
    クライアント identity なしだとパスワード確認前に -20970 で
    弾かれるようになった。1.6.3 の最小 identity（SideStore 名 /
    bundle id + capp=SideStore）を dataTaskWithRequest: 系
    swizzle で注入しても実機で依然 -20970 だった。SideSign は
    Swift concurrency の session.data(for:) で送信し公開 ObjC
    入口を確実には通らないため、1.6.4 は NSURLProtocol で
    gsa.apple.com 宛てだけを intercept し、上流検証済みの完全
    Xcode identity（SideStore/SideSign#13、isideload 476ca113：
    Xcode / com.apple.dt.Xcode / com.apple.gs.xcode.auth /
    X-Xcode-Version / SRL-NO、cpd の capp/cbid/SRL-NO）を常時
    上書き注入する。旧 client-info は GSA リクエストだけ現代化
    し、anisette provisioning 側の種まき値は変えない。診断
    ログ（日時・method・path・Request.o・capp 有無・現代化
    有無・HTTP status・Status.ec・error 説明のみ、秘密情報は
    記録しない）を Documents/AppNextGrandSlam.log へ残す。
    あわせて anisette 種まきを marker 3 で再適用（ドリフト検知
    拡張、adi.pb は消さない）と、-20970 / -29004 の日本語案内
    ＋1日1回までの修復リセット（種まき再適用のみ、adi.pb は
    保持）を入れる。証明書・ログイン状態は壊さない。

    1.6.5: 実機で -20970 が消え -29004（environment mismatch）
    になった。これは identity 注入が届いた上で、anisette
    identity 自体が Apple に拒否されている状態（上流
    SideStore#1862、iloader#1648、SideInstaller 2.7.3）。
    2026-12-20 以降、シリアル番号なしで provisioning された
    新規 identity は大半が拒否され、一度拒否された identity は
    二度と通らない。provisioning 側の種まきが旧 client-info
    （MacBookPro13,3 / 10.12.6、シリアルなし）のままで、GSA
    側だけ現代化していた不整合が候補。marker 4 で種まきを
    現代 client-info（MacBookPro17,1 / 26.2.2;25C56）＋対応
    UA＋customAnisetteSerialNumber=C02000000000 へ揃え、
    未ログイン時は adi.pb と identifier を一緒に消して
    シリアル付きで再 provisioning させる。-29004 時も同じ
    identity 作り直しを1日最大5回まで行う。ログイン済み
    （トークンあり）の identity・証明書は壊さない。
    """
    hooks_path = os.path.join(tree, 'SideStoreSupport',
                              'SideStoreHooks.m')
    # 種まき marker 2 -> 4（再適用）とドリフト検知拡張。
    # 1.6.5: provisioning 側も現代 client-info＋シリアルへ。
    replace_in_file(hooks_path, [
        ("""    NSString *clientInfo = [defaults stringForKey:@"customAnisetteClientInfo"];
    BOOL drifted = [defaults boolForKey:@"useOnDeviceAnisette"] ||
        [clientInfo containsString:@"com.apple.dt.Xcode"] ||
        [clientInfo containsString:@"<macOS;"];
    if ([defaults integerForKey:@"AppNextAnisetteSeedVersion"] >= 2 &&
        !drifted) return;""",
         """    NSString *clientInfo = [defaults stringForKey:@"customAnisetteClientInfo"];
    NSString *userAgent = [defaults stringForKey:@"customAnisetteUserAgent"];
    NSString *anisetteURL = [defaults stringForKey:@"menuAnisetteURL"];
    NSString *serialNumber = [defaults stringForKey:@"customAnisetteSerialNumber"];
    BOOL drifted = [defaults boolForKey:@"useOnDeviceAnisette"] ||
        ![defaults boolForKey:@"disableAnisetteRotation"] ||
        (![anisetteURL isEqualToString:@"https://new.ani.sidestore.io"] &&
         ![anisetteURL isEqualToString:@"https://mac-ani.jkcoxson.com"] &&
         ![anisetteURL isEqualToString:@"https://ani.sidestore.io"]) ||
        ![clientInfo isEqualToString:@"<MacBookPro17,1> <Mac OS X;26.2.2;25C56> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"] ||
        ![userAgent isEqualToString:@"akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0"] ||
        ![serialNumber isEqualToString:@"C02000000000"];
    if ([defaults integerForKey:@"AppNextAnisetteSeedVersion"] >= 4 &&
        !drifted) return;""", 1),
        # 1.6.8: 種まき先は生きているサーバーを先に
        # （provisioning WebSocket は同一試行内で切替不可）。
        ('    [defaults setObject:@"https://new.ani.sidestore.io"',
         '    [defaults setObject:@"https://mac-ani.jkcoxson.com"',
         1),
        ('    [defaults setInteger:2 forKey:@"AppNextAnisetteSeedVersion"];',
         '    [defaults setInteger:4 forKey:@"AppNextAnisetteSeedVersion"];',
         1),
        # 種まき本体の値も現代化＋シリアル追加。
        ("""    [defaults setObject:@"<MacBookPro13,3> <Mac OS X;10.12.6;16G29> "
                         "<com.apple.AuthKit/1 (com.apple.akd/1.0)>"
                 forKey:@"customAnisetteClientInfo"];
    [defaults setObject:@"akd/1.0 CFNetwork/811.5.4 Darwin/16.7.0"
                 forKey:@"customAnisetteUserAgent"];""",
         """    [defaults setObject:@"<MacBookPro17,1> <Mac OS X;26.2.2;25C56> "
                         "<com.apple.AuthKit/1 (com.apple.akd/1.0)>"
                 forKey:@"customAnisetteClientInfo"];
    [defaults setObject:@"akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0"
                 forKey:@"customAnisetteUserAgent"];
    [defaults setObject:@"C02000000000"
                 forKey:@"customAnisetteSerialNumber"];""", 1),
        # ログイン済み（トークンあり）なら identity は消さない。
        # 未ログイン時は拒否済み identity を identifier ごと消し、
        # シリアル付きで再 provisioning させる。
        ('    SSKeychainWrite(@"adiPb", nil);',
         '    if (!SSKeychainRead(@"appleIDXcodeToken").length) {\n'
         '        SSKeychainWrite(@"adiPb", nil);\n'
         '        SSKeychainWrite(@"identifier", nil);\n'
         '        [defaults removeObjectForKey:@"identifier"];\n'
         '        [defaults removeObjectForKey:@"customAnisetteDeviceID"];\n'
         '        [defaults removeObjectForKey:@"customDeviceID"];\n'
         '    }', 1),
    ], 'anisette seed marker 4 + serial + identity reset')
    # -20970 / -29004 日本語案内＋修復リセット（宣言＋分岐）。
    replace_in_file(hooks_path, [
        ('static NSString *SSFriendlyAuthError(NSString *text) {',
         'void SSGrandSlamFailureResetOnce(void);\n'
         'void SSGrandSlamEnvironmentReset(void);\n'
         'void SSGrandSlamAuthRepair(NSString *kind);\n'
         'static NSString *SSFriendlyAuthError(NSString *text) {', 1),
        ('    if ([lower containsString:@"-1001"] ||',
         '    if ([lower containsString:@"-1005"] || [lower containsString:@"network connection was lost"] || [lower containsString:@"ネットワーク接続が切れ"]) {\n'
         '        return @"認証中に通信が切れました。パスワードを再入力せず、Wi-Fiを確認してください。接続が安定するまでサインインを繰り返さないでください。";\n'
         '    }\n'
         '    if ([lower containsString:@"-20970"]) {\n'
         '        SSGrandSlamFailureResetOnce();\n'
         '        return @"サインインに失敗しました（-20970）。パスワードが違う場合もありますが、Apple側の確認で弾かれることもあります。設定を修復したので、少し待ってからもう一度だけ試してください。繰り返し試さないでください（証明書はそのまま使われます）。";\n'
         '    }\n'
         '    if ([lower containsString:@"-29004"]) {\n'
         '        SSGrandSlamEnvironmentReset();\n'
         '        return @"Apple側の環境確認で弾かれました（-29004）。端末の識別情報を作り直したので、少し待ってからもう一度だけサインインを試してください。繰り返し試さないでください（証明書はそのまま使われます）。";\n'
         '    }\n'
         '    if ([lower containsString:@"-45063"] ||\n        [lower containsString:@"adi provisioning"] ||\n        [lower containsString:@"anisette data is invalid"]) {\n'
         '        SSGrandSlamAuthRepair(@"adi");\n'
         '        return @"Appleの端末確認（ADI）で弾かれました（-45063）。端末の識別情報を作り直したので、少し待ってからもう一度だけサインインを試してください。繰り返し試さないでください（証明書はそのまま使われます）。";\n'
         '    }\n'
         '    if ([lower containsString:@"account is locked"] ||\n        [lower containsString:@"account has been locked"] ||\n        [lower containsString:@"account is disabled"] ||\n        [lower containsString:@"account has been disabled"] ||\n        [lower containsString:@"locked for security"]) {\n'
         '        SSGrandSlamAuthRepair(@"locked");\n'
         '        return @"Apple IDがロックされている可能性があります。繰り返し試すと悪化するので、ここでは試さず、Apple公式の「パスワードをお忘れですか」（iforgot.apple.com）でロック解除してから、もう一度だけサインインしてください。";\n'
         '    }\n'
         '    if ([lower containsString:@"two-factor"] ||\n        [lower containsString:@"two factor"] ||\n        [lower containsString:@"verification code"] ||\n        [lower containsString:@"trusted device"] ||\n        [lower containsString:@"enter the code"]) {\n'
         '        SSGrandSlamAuthRepair(@"twofactor");\n'
         '        return @"2ファクタ認証が必要です。信頼済み端末に表示された6桁コードを入力してください。届かない場合は少し待ってから1回だけ再送し、コードを繰り返し入力しないでください。";\n'
         '    }\n'
         '    if ([lower containsString:@"401"] ||\n        [lower containsString:@"unauthorized"] ||\n        [lower containsString:@"ptm"] ||\n        [lower containsString:@"invalid token"]) {\n'
         '        SSGrandSlamAuthRepair(@"ptm401");\n'
         '        return @"Appleのセッションが古くなっていました（401）。古いセッションを消して修復したので、もう一度だけサインインを試してください（証明書はそのまま使われます）。";\n'
         '    }\n'
         '    if ([lower containsString:@"session has expired"] ||\n        [lower containsString:@"session expired"] ||\n        [lower containsString:@"token has expired"] ||\n        [lower containsString:@"token expired"] ||\n        [lower containsString:@"please sign in again"]) {\n'
         '        SSGrandSlamAuthRepair(@"session");\n'
         '        return @"セッションが切れました。古いセッションを消して修復したので、設定からApple IDでもう一度だけサインインしてください（証明書はそのまま使われます）。";\n'
         '    }\n'
         '    if ([lower containsString:@"spim"] ||\n        [lower containsString:@"502"] ||\n        [lower containsString:@"504"] ||\n        [lower containsString:@"429"] ||\n        [lower containsString:@"too many requests"] ||\n        [lower containsString:@"service unavailable"] ||\n        [lower containsString:@"internal server error"]) {\n'
         '        SSGrandSlamAuthRepair(@"spim503");\n'
         '        return @"Appleのサインインサーバーが混み合っているか応答していません。少し待ってから、もう一度だけ試してください。繰り返し試さないでください。";\n'
         '    }\n'
        '    if ([lower containsString:@"invalid response"] ||\n        [lower containsString:@"received an invalid"] ||\n        [lower containsString:@"不正な応答"]) {\n'
        '        SSGrandSlamAuthRepair(@"invalidresponse");\n'
        '        return [NSString stringWithFormat:@"Appleのサインインサーバーから想定と違う応答が返りました。認証補助サーバーを切り替えて修復したので、少し待ってからもう一度だけサインインを試してください。繰り返し試さないでください（証明書はそのまま使われます）。（原文：%@）", text];\n'
        '    }\n'
         '    if ([lower containsString:@"anisette"] ||\n        [lower containsString:@"ani.sidestore"] ||\n        [lower containsString:@"jkcoxson"]) {\n'
         '        SSGrandSlamAuthRepair(@"anisette");\n'
         '        return @"認証補助サーバー（anisette）に届きませんでした。別のサーバーへ切り替えたので、少し待ってからもう一度だけサインインを試してください。";\n'
         '    }\n'
         '    if ([lower containsString:@"-1009"] ||\n        [lower containsString:@"not connected to the internet"] ||\n        [lower containsString:@"offline"] ||\n        [lower containsString:@"-1003"] ||\n        [lower containsString:@"cannot find host"] ||\n        [lower containsString:@"-1004"] ||\n        [lower containsString:@"could not connect"] ||\n        [lower containsString:@"-1200"] ||\n        [lower containsString:@"secure connection"] ||\n        [lower containsString:@"ssl"] ||\n        [lower containsString:@"tls"]) {\n'
         '        SSGrandSlamAuthRepair(@"network");\n'
         '        return @"ネットワークに届きませんでした。Wi-Fi接続を確認して、少し待ってからもう一度だけ試してください。VPNがオンの場合はオフでも試せます。";\n'
         '    }\n'
         '    if ([lower containsString:@"-1001"] ||', 1),
    ], 'grandslam auth errors Japanese guidance + repair')
    # GrandSlam 注入コードを末尾に追加して install から呼ぶ。
    grandslam = open(os.path.join(hostsign_dir,
                                  'AppNextGrandSlam.m'),
                     encoding='utf-8').read()
    hooks = open(hooks_path, encoding='utf-8').read()
    if 'SSInstallGrandSlamIdentityHook' in hooks:
        fail('GrandSlam identity hook already present')
    hooks += '\n' + grandslam + '\n'
    open(hooks_path, 'w', encoding='utf-8').write(hooks)
    replace_in_file(hooks_path, [
        ('void installSideStoreHooks(void) {',
         'void SSInstallGrandSlamIdentityHook(void);\n'
         'void installSideStoreHooks(void) {\n'
         '    SSInstallGrandSlamIdentityHook();', 1),
    ], 'grandslam identity hook install')
    log('  grandslam: NSURLProtocol intercept + complete Xcode '
        'identity (capp/cbid/SRL, modern client-info, '
        'diagnostic log), anisette seed marker 4 (modern '
        'client-info + serial, identity reset when signed '
        'out), -20970/-29004 guidance')


def step_container_names(tree):
    """1.6.1: コンテナフォルダ名をアプリ名と同じにする。

    既存 UUID フォルダは起動時（アプリ一覧読込前）に
    AppNextContainerNames.migrateIfNeeded() がアプリ表示名へ
    改名し参照を追随させる。新規コンテナも UUID でなく
    アプリ名（重複は「名前 2」…）で作る。
    """
    app_main = os.path.join(tree, 'LiveContainerSwiftUI', 'App',
                            'LiveContainerSwiftUIApp.swift')
    replace_in_file(app_main, [
        ("""    init() {
        let fm = FileManager()
        var tempApps: [LCAppModel] = []""",
         """    init() {
        // AppNext 1.6.1: UUID名コンテナをアプリ名へ改名
        // （アプリ一覧の読込前に参照ごと移行）。
        AppNextContainerNames.migrateIfNeeded()
        let fm = FileManager()
        var tempApps: [LCAppModel] = []""", 1),
    ], 'container name migration hook')

    model = os.path.join(tree, 'LiveContainerSwiftUI', 'Models',
                         'LCAppModel.swift')
    replace_in_file(model, [
        ('            let newName = NSUUID().uuidString',
         '            let newName = AppNextContainerNames'
         '.newFolderName(appName: appInfo.displayName(), '
         'isShared: uiIsShared)', 1),
    ], 'new container folder name (runApp)')

    settings = os.path.join(
        tree, 'LiveContainerSwiftUI', 'Views', 'AppList',
        'AppSettings', 'LCAppSettingsView.swift')
    replace_in_file(settings, [
        ("""    func createFolder() async {
        let newName = NSUUID().uuidString
        guard let displayName = await renameFolderInput.open(initVal: newName), displayName != "" else {
            return
        }""",
         """    func createFolder() async {
        guard let displayName = await renameFolderInput.open(initVal: appInfo.displayName()), displayName != "" else {
            return
        }
        let newName = AppNextContainerNames.newFolderName(appName: displayName, isShared: model.uiIsShared)""", 1),
    ], 'new container folder name (settings)')
    log('  container names: migration + app-name folders installed')


def step_source_fix(tree):
    """1.5.2: アップデートタブにソースが出ない問題の修正。

    - refreshSource: 取得データがキャッシュと同一だと早期returnし、
      sourceが未設定（nil）のままになる経路があった（既定ソースを
      追加した直後など、キャッシュだけ残っている場合）。その場合
      アップデート照合から丸ごと外れ、「アップデートはありません」
      に見える。常にsourceへ代入するよう直す。
    - refreshAllSourcesの同時実行を防ぐ（loadSourcesIfNeededが
      裏で走らせた取得と、タブ表示時の取得が競合していた）。
    - ソース取得はローカルキャッシュを使わず毎回取り直す
      （古いJSONが張り付いて新版が出ない形を防ぐ）。
    - versions[].buildVersion のキー名を実JSONに合わせる
      （従来は buildNumber を読んでいたため常にnilだった）。
    """
    sources_view = os.path.join(tree, 'LiveContainerSwiftUI', 'Views',
                                'LCAltStoreSourcesView.swift')
    replace_in_file(sources_view, [
        ("""            if let previousData, previousData == data {
                sources[sourceIndex].isLoading = false
                return
            }
            sources[sourceIndex].source = source
            sources[sourceIndex].isLoading = false
            storeCache(data, for: url)""",
         """            // AppNext 1.5.2: always publish the decoded source.
            // The old early-return on cache equality left
            // `source` nil when only the cache file existed
            // (e.g. right after seeding a default source), so
            // the updates tab silently skipped the whole source.
            sources[sourceIndex].source = source
            sources[sourceIndex].error = nil
            sources[sourceIndex].isLoading = false
            if previousData != data {
                storeCache(data, for: url)
            }""", 1),
        ("""    func refreshAllSources() async {
        guard !sources.isEmpty else {
            return
        }""",
         """    func refreshAllSources() async {
        guard !sources.isEmpty, !isRefreshingAll else {
            return
        }""", 1),
        ("""        let (data, response) = try await URLSession.shared.data(from: url)""",
         """        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)""", 1),
        ('        case buildVersion = "buildNumber"',
         '        case buildVersion', 1),
    ], 'source fetch fix')
    log('  source fix: cache-equal source publish, refresh guard, '
        'no local cache, buildVersion key')


def step_widget(tree, hostsign_dir):
    """1.5.0: 自前ウィジェットappexを既存LiveWidget枠
    （com.kdt.livecontainer.LiveWidget）でビルドする。新規appex
    追加ではなく、従来パッケージ時に差し込んでいたストア側
    ウィジェットと同じバンドルIDなのでApp IDは増えない。
    ShareExtensionターゲットを複製して作る。"""
    src_dir = os.path.join(os.path.dirname(os.path.abspath(hostsign_dir)),
                           'widget')
    dest = os.path.join(tree, 'LiveWidgetExtension')
    os.makedirs(dest, exist_ok=True)
    for name in ('AppNextWidget.swift', 'Info.plist',
                 'LiveWidgetExtension.entitlements'):
        src = os.path.join(src_dir, name)
        if not os.path.exists(src):
            fail(f'widget source missing: {src}')
        shutil.copyfile(src, os.path.join(dest, name))
    with open(os.path.join(tree, 'xcconfigs',
                           'LiveWidgetExtension.xcconfig'), 'w',
              encoding='utf-8') as f:
        f.write('#include "Global.xcconfig"\n\n'
                'PRODUCT_BUNDLE_IDENTIFIER = '
                '$(LIVECONTAINER_BUNDLE_IDENTIFIER).LiveWidget\n')

    pbx_path = os.path.join(tree, 'LiveContainer.xcodeproj',
                            'project.pbxproj')
    pbx = open(pbx_path, encoding='utf-8').read()
    if 'LiveWidgetExtension' in pbx:
        fail('pbxproj already mentions LiveWidgetExtension; drift?')

    # ShareExtension の各ブロックを複製し、IDと名前を差し替える。
    id_map = {
        '17E23DDE2F443A9300C55733': 'AA1000000000000000000001',  # target
        '17E23DDB2F443A9300C55733': 'AA1000000000000000000002',  # sources
        '17E23DDC2F443A9300C55733': 'AA1000000000000000000003',  # frameworks
        '17E23DDD2F443A9300C55733': 'AA1000000000000000000004',  # resources
        '17E23DEA2F443A9300C55733': 'AA1000000000000000000005',  # config list
        '17E23DEB2F443A9300C55733': 'AA1000000000000000000006',  # debug cfg
        '17E23DEC2F443A9300C55733': 'AA1000000000000000000007',  # release cfg
        '17E23DE02F443A9300C55733': 'AA1000000000000000000008',  # group
        '17E23DED2F443A9300C55733': 'AA1000000000000000000009',  # exception
        '17E23DDF2F443A9300C55733': 'AA1000000000000000000010',  # appex ref
        '17E23DE92F443A9300C55733': 'AA1000000000000000000011',  # embed file
        '17E23DE72F443A9300C55733': 'AA1000000000000000000012',  # proxy
        '17E23DE82F443A9300C55733': 'AA1000000000000000000013',  # dependency
    }

    def clone_block(block_id):
        # "\t\t<id> /* ... */ = { ... };" または1行形式を抜き出す。
        # 1行形式（appex参照・Embed等）はその行だけ取る。
        pat1 = re.compile(r'(?m)^\t\t' + block_id + r' /\*[^\n]*\};\n')
        m = pat1.search(pbx)
        if not m:
            pat = re.compile(r'(?m)^\t\t' + block_id
                             + r' /\*[^*\n]*\*/ = \{\n.*?\n\t\t\};\n',
                             re.S)
            m = pat.search(pbx)
        if not m:
            fail(f'pbxproj block {block_id} not found; drift?')
        text = m.group(0)
        for old, new in id_map.items():
            text = text.replace(old, new)
        text = text.replace('ShareExtension', 'LiveWidgetExtension')
        return text

    clones = ''.join(clone_block(bid) for bid in id_map)
    # ウィジェットはLiveContainerShared依存・ブリッジングヘッダ不要。
    clones = clones.replace(
        '\t\t\tdependencies = (\n'
        '\t\t\t\t17E23DF22F443A9300C55733 /* PBXTargetDependency */,\n'
        '\t\t\t);',
        '\t\t\tdependencies = (\n\t\t\t);')
    clones = re.sub(r'\n\t\t\t\tSWIFT_OBJC_BRIDGING_HEADER = [^\n]*', '',
                    clones)
    clones = clones.replace('INFOPLIST_KEY_CFBundleDisplayName = '
                            'LiveWidgetExtension;',
                            'INFOPLIST_KEY_CFBundleDisplayName = AppNext;')
    # 複製フェーズの files は空にする（同期グループ方式で
    # ソースは自動収集。Frameworksの既存参照は不要）。
    clones = re.sub(r'(isa = PBX(?:Sources|Frameworks|Resources)BuildPhase;\n'
                    r'\t\t\tbuildActionMask = 2147483647;\n'
                    r'\t\t\tfiles = \()\n(?:\t\t\t\t[^\n]*\n)*?(\t\t\t\);)',
                    r'\1\n\2', clones)

    def insert_before(anchor, addition, label):
        nonlocal pbx
        if pbx.count(anchor) != 1:
            fail(f'pbxproj anchor {label} count {pbx.count(anchor)} != 1')
        pbx = pbx.replace(anchor, addition + anchor)

    insert_before('/* End PBXNativeTarget section */', clones,
                  'widget target clones')
    # メイングループ / Products / プロジェクトtargets / Embed /
    # メインターゲット依存へ登録。
    insert_before(
        '\t\t\t\t17CAE6182F230449008B1977 /* LaunchAppExtension */,\n'
        '\t\t\t\t17E23DE02F443A9300C55733 /* ShareExtension */,\n',
        '\t\t\t\tAA1000000000000000000008 /* LiveWidgetExtension */,\n',
        'main group widget')
    insert_before(
        '\t\t\t\t17E23DDF2F443A9300C55733 /* ShareExtension.appex */,\n',
        '\t\t\t\tAA1000000000000000000010 /* LiveWidgetExtension.appex */,\n',
        'products widget')
    insert_before(
        '\t\t\t\t17CAE6162F230449008B1977 /* LaunchAppExtension */,\n'
        '\t\t\t\t17E23DDE2F443A9300C55733 /* ShareExtension */,\n',
        '\t\t\t\tAA1000000000000000000001 /* LiveWidgetExtension */,\n',
        'project targets widget')
    insert_before(
        '\t\t\t\t17E23DE92F443A9300C55733 /* ShareExtension.appex in Embed Foundation Extensions */,\n',
        '\t\t\t\tAA1000000000000000000011 /* LiveWidgetExtension.appex in Embed Foundation Extensions */,\n',
        'embed widget')
    # メインターゲットの dependencies にある ShareExtension 依存行。
    dep_anchor = '\t\t\t\t17E23DE82F443A9300C55733 /* PBXTargetDependency */,\n'
    if pbx.count(dep_anchor) != 1:
        fail(f'main target dependency anchor count {pbx.count(dep_anchor)}')
    pbx = pbx.replace(
        dep_anchor,
        dep_anchor + '\t\t\t\tAA1000000000000000000013 '
                     '/* PBXTargetDependency */,\n')
    open(pbx_path, 'w', encoding='utf-8').write(pbx)
    log('  widget: LiveWidgetExtension target cloned from ShareExtension')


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
    step_hostsign(args.tree, args.hostsign)
    step_rollback_seed(args.tree)
    step_jit(args.tree, args.jithelper, args.stikjit_xcframework,
             fail, log)
    step_notification(args.tree, args.hostsign)
    step_extras(args.tree, args.hostsign)
    step_grandslam_identity(args.tree, args.hostsign)
    step_container_names(args.tree)
    step_source_fix(args.tree)
    step_widget(args.tree, args.hostsign)
    step_siriguard(args.tree, args.hostsign)
    step_share_links(args.tree, fail, log)
    replace_in_file(os.path.join(args.tree, 'LiveContainerSwiftUI', 'App', 'AppDelegate.swift'), [
        ('import UIKit', 'import UIKit\nimport UserNotifications', 1),
        ('        application.shortcutItems = nil',
         '        UNUserNotificationCenter.current().delegate = AppNextNotificationDelegate.shared\n        application.shortcutItems = nil', 1),
    ], 'early notification delegate')
    replace_in_file(os.path.join(args.tree, 'LiveContainer', 'LCBootstrap.m'), [
        ('static int (*appMain)', 'static double appNextIntentStart;\nstatic int (*appMain)', 1),
        ('        selectedApp = selectedAppFromLaunchExtension;',
         """        selectedApp = selectedAppFromLaunchExtension;
        if (![selectedApp isEqualToString:@"builtinSideStore"]) {
            appNextIntentStart = [lcSharedDefaults doubleForKey:@"AppNextIntentStart"];
        }
        [lcSharedDefaults removeObjectForKey:@"AppNextIntentStart"];""", 1),
        ('    NSLog(@"[LCBootstrap] jumping to main %p", appMain);',
         """    if (appNextIntentStart > 0) {
        double elapsed = NSProcessInfo.processInfo.systemUptime - appNextIntentStart;
        if (elapsed > 0 && elapsed < 120)
            NSLog(@"[AppNext] ショートカットからゲスト開始まで %.2f ms", elapsed * 1000);
    }
    NSLog(@"[LCBootstrap] jumping to main %p", appMain);""", 1),
    ], 'intent to guest main timing')
    step_display_names(args.tree)
    step_xcstrings(args.tree)
    step_infoplist_strings(args.tree)
    step_host_plist_and_settings(args.tree)
    step_accent_and_icons(args.tree, args.assets)
    step_version(args.tree, args.version)
    log('TRANSFORM OK')


if __name__ == '__main__':
    main()
