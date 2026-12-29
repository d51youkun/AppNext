#!/usr/bin/env python3
"""Verify a packaged AppNext IPA. Exits non-zero on any failure so the
workflow never publishes a broken artifact."""
import argparse
import hashlib
import os
import re
import plistlib
import struct
import sys
import zipfile

CHECKS = []


def check(label, ok, detail=''):
    CHECKS.append((label, bool(ok), detail))
    print(f"{'PASS' if ok else 'FAIL'}  {label}  {detail}", flush=True)


def macho_deps_rpaths(data):
    """(deps, rpaths) from LC_LOAD*_DYLIB / LC_RPATH of the arm64 slice."""
    base = 0
    if data[:4] == b'\xca\xfe\xba\xbe':  # fat
        n = struct.unpack('>I', data[4:8])[0]
        off = 8
        for _ in range(n):
            cpu, _sub, offset, _size, _align = struct.unpack(
                '>IIIII', data[off:off + 20])
            off += 20
            if cpu == 0x0100000c:  # arm64
                base = offset
                break
    if data[base:base + 4] != b'\xcf\xfa\xed\xfe':
        return [], []
    ncmds = struct.unpack('<I', data[base + 16:base + 20])[0]
    deps, rpaths = [], []
    off = base + 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack('<II', data[off:off + 8])
        if cmd in (0xc, 0x80000018, 0x8000001f, 0x8000001c):
            stroff = struct.unpack('<I', data[off + 8:off + 12])[0]
            end = data.index(b'\x00', off + stroff)
            val = data[off + stroff:end].decode('utf-8', 'replace')
            (rpaths if cmd == 0x8000001c else deps).append(val)
        off += cmdsize
    return deps, rpaths


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--ipa', required=True)
    ap.add_argument('--version', required=True)
    args = ap.parse_args()
    z = zipfile.ZipFile(args.ipa)
    names = z.namelist()
    app = 'Payload/LiveContainer.app/'

    def plist(rel):
        return plistlib.loads(z.read(app + rel))

    def exists(rel):
        return app + rel in names

    def blob(rel):
        return z.read(app + rel)

    info = plist('Info.plist')
    check('host display name AppNext',
          info.get('CFBundleDisplayName') == 'AppNext')
    check('host version', info.get('CFBundleShortVersionString')
          == args.version, str(info.get('CFBundleShortVersionString')))
    check('host bundle ID unchanged',
          info.get('CFBundleIdentifier') == 'com.kdt.livecontainer')
    check('ALTAppGroups is SideStore group',
          info.get('ALTAppGroups') == ['group.com.SideStore.SideStore'])
    schemes = [s for t in info.get('CFBundleURLTypes', [])
               for s in t.get('CFBundleURLSchemes', [])]
    check('existing scheme kept', 'livecontainer' in schemes, str(schemes))
    check('sidestore schemes present',
          'sidestore' in schemes
          and 'sidestore-com.kdt.livecontainer' in schemes,
          str(schemes))
    check('refresh intents declared',
          'RefreshAllIntent' in info.get('INIntentsSupported', [])
          and 'ViewAppIntent' in info.get('NSUserActivityTypes', []))
    doc_utis = {t for entry in info.get('CFBundleDocumentTypes', [])
                for t in entry.get('LSItemContentTypes', [])}
    check('certificate document types declared',
          {'com.rsa.pkcs-12', 'com.apple.mobileprovision',
           'public.zip-archive'} <= doc_utis, str(sorted(doc_utis)))
    check('IPA document type declared',
          'com.apple.itunes.ipa' in doc_utis, str(sorted(doc_utis)))
    check('local network usage description present',
          bool(info.get('NSLocalNetworkUsageDescription')))
    check('remotepairing bonjour services declared',
          '_remotepairing._tcp' in info.get('NSBonjourServices', []),
          str(info.get('NSBonjourServices')))
    check('file sharing on (証明書 folder visible in Files)',
          info.get('UIFileSharingEnabled') is True and
          info.get('LSSupportsOpeningDocumentsInPlace') is True)

    # Every bundle's CFBundleExecutable must name a real file in the
    # IPA (host, appex and frameworks). External signers resolve the
    # executable through this key; a rebrand that rewrites it without
    # renaming the file breaks signing (isideload os error 2).
    name_set = set(names)
    exe_mismatch = []
    exe_bundles = 0
    for rel in names:
        if not rel.endswith('/Info.plist'):
            continue
        if not any(seg in rel for seg in ('.app/', '.appex/',
                                          '.framework/')):
            continue
        try:
            binfo = plistlib.loads(z.read(rel))
        except Exception:
            continue
        exe_name = binfo.get('CFBundleExecutable')
        if not exe_name:
            continue
        exe_bundles += 1
        exe_path = rel.rsplit('/', 1)[0] + '/' + exe_name
        if exe_path not in name_set:
            exe_mismatch.append(f'{rel}: CFBundleExecutable='
                                f'{exe_name!r} not in IPA')
    check('CFBundleExecutable matches real file (all bundles)',
          exe_bundles > 0 and not exe_mismatch,
          f'{exe_bundles} bundles; ' + '; '.join(exe_mismatch[:3]))

    # Every @rpath dependency of a host-side binary must resolve
    # inside the bundle. Regression (1.2.3/1.2.4 launch crash):
    # LiveContainerSwiftUI linked @rpath/OpenSSL.framework/OpenSSL
    # but it was only present nested inside SideStoreApp.framework,
    # outside the host framework's rpaths, so dyld aborted at launch.
    # Guest bundles resolve against their own container; excluded.
    host_binaries = ['LiveContainer']
    for rel in names:
        if not rel.startswith(app + 'Frameworks/'):
            continue
        rest = rel[len(app + 'Frameworks/'):]
        parts = rest.split('/')
        if len(parts) == 1 and parts[0].endswith('.dylib'):
            host_binaries.append('Frameworks/' + rest)
        elif len(parts) == 2 and parts[0].endswith('.framework') and \
                parts[0] not in ('SideStoreApp.framework',
                                 'StikDebugApp.framework') and \
                parts[1] == 'Info.plist':
            try:
                exe = plistlib.loads(z.read(rel)).get(
                    'CFBundleExecutable')
            except Exception:
                exe = None
            if exe:
                host_binaries.append(f'Frameworks/{parts[0]}/{exe}')
    for rel in names:
        if not rel.startswith(app + 'PlugIns/'):
            continue
        parts = rel[len(app + 'PlugIns/'):].split('/')
        if len(parts) == 2 and parts[0].endswith('.appex') and \
                parts[0] != 'LiveWidgetExtension.appex' and \
                parts[1] == 'Info.plist':
            try:
                exe = plistlib.loads(z.read(rel)).get(
                    'CFBundleExecutable')
            except Exception:
                exe = None
            if exe:
                host_binaries.append(f'PlugIns/{parts[0]}/{exe}')
    dep_missing = []
    for rel in host_binaries:
        if not exists(rel):
            continue
        deps, rpaths = macho_deps_rpaths(blob(rel))
        for dep in deps:
            if not dep.startswith('@rpath/'):
                continue
            dep_rel = dep[len('@rpath/'):]
            if dep_rel.startswith('libswift') and \
                    '/usr/lib/swift' in rpaths:
                continue  # system Swift runtime
            found = False
            for rpath in rpaths:
                # @executable_path is the app dir for host binaries
                # but the appex dir in appex rpaths; try both.
                for exec_base in ('', os.path.dirname(rel)):
                    cand = rpath.replace('@executable_path', exec_base)
                    cand = cand.replace(
                        '@loader_path', os.path.dirname(rel))
                    full = os.path.normpath(
                        os.path.join(cand, dep_rel)).lstrip('/')
                    if exists(full):
                        found = True
                        break
                if found:
                    break
            if not found:
                dep_missing.append(f'{rel} -> {dep}')
    check('@rpath deps of host binaries resolve in bundle',
          not dep_missing, '; '.join(dep_missing[:3]))
    check('OpenSSL.framework embedded at host level',
          exists('Frameworks/OpenSSL.framework/OpenSSL'))

    # Built-in StikJIT: framework embedded at host level, linked
    # (weakly) only from the existing LiveProcess appex. No new
    # appex means no new App ID; the appex inventory below is the
    # App ID accounting (host + these four).
    check('StikJIT.framework embedded at host level',
          exists('Frameworks/StikJIT.framework/StikJIT')
          and exists('Frameworks/StikJIT.framework/universal.js'))
    stik = plist('Frameworks/StikJIT.framework/Info.plist')
    check('StikJIT bundle ID/version',
          stik.get('CFBundleIdentifier') == 'com.stik.StikJIT'
          and stik.get('CFBundleShortVersionString') == '2.0.1',
          str(stik.get('CFBundleShortVersionString')))
    check('StikJIT minimum OS 17.4',
          stik.get('MinimumOSVersion') == '17.4',
          str(stik.get('MinimumOSVersion')))
    lp_deps, _ = macho_deps_rpaths(
        blob('PlugIns/LiveProcess.appex/LiveProcess'))
    check('LiveProcess links StikJIT',
          '@rpath/StikJIT.framework/StikJIT' in lp_deps,
          str([d for d in lp_deps if 'StikJIT' in d]))
    host_deps, _ = macho_deps_rpaths(blob('LiveContainer'))
    check('host binary does not link StikJIT',
          not any('StikJIT' in d for d in host_deps))
    appex_ids = {}
    for rel in names:
        if not rel.startswith(app + 'PlugIns/'):
            continue
        parts = rel[len(app + 'PlugIns/'):].split('/')
        if len(parts) == 2 and parts[0].endswith('.appex') \
                and parts[1] == 'Info.plist':
            appex_ids[parts[0]] = plist(
                'PlugIns/' + rel[len(app + 'PlugIns/'):]).get(
                    'CFBundleIdentifier')
    check('appex inventory unchanged (4, no new App ID)',
          appex_ids == {
              'LiveProcess.appex':
                  'com.kdt.livecontainer.LiveProcess',
              'ShareExtension.appex':
                  'com.kdt.livecontainer.ShareExtension',
              'LaunchAppExtension.appex':
                  'com.kdt.livecontainer.LaunchAppExtension',
              'LiveWidgetExtension.appex':
                  'com.kdt.livecontainer.LiveWidget',
          }, str(appex_ids))

    ja = plist('ja.lproj/Localizable.strings')
    en = plist('en.lproj/Localizable.strings')
    check('host ja keys >= en keys - 5', len(ja) >= len(en) - 5,
          f'ja={len(ja)} en={len(en)}')
    # AppNextStore name; old brand names must not remain in
    # user-visible values (identifiers/URLs excluded).
    def _brand_residue(v):
        t = re.sub(r'https?://\S+', '', v)
        t = t.replace('group.com.SideStore.SideStore', '')
        t = t.replace('com.SideStore.SideStore', '')
        t = t.replace('SideStore.conf', '')
        return any(b in t for b in ('LiveContainer', 'AltStore',
                                    'SideStore', 'Sidestore'))
    brand = [k for k, v in ja.items()
             if isinstance(v, str) and _brand_residue(v)]
    check('host ja brand residue zero', not brand, str(brand[:3]))

    for rel in ('Frameworks/SideStoreApp.framework/Info.plist',
                'Frameworks/SideStoreSupport.framework/Info.plist',
                'Frameworks/LiveContainerSwiftUI.framework/Info.plist',
                'Frameworks/StikDebugApp.framework/Info.plist',
                'PlugIns/LiveWidgetExtension.appex/Info.plist'):
        check(f'bundled {rel.split("/")[1]}', exists(rel))

    store = plist('Frameworks/SideStoreApp.framework/Info.plist')
    check('store name AppNextStore',
          store.get('CFBundleDisplayName') == 'AppNextStore'
          and store.get('CFBundleName') == 'AppNextStore')
    check('store bundle ID SideStore',
          store.get('CFBundleIdentifier') == 'com.SideStore.SideStore')
    check('store is SideStore Beta nightly',
          str(store.get('CFBundleShortVersionString', ''))
          .startswith('0.7.0-'),
          str(store.get('CFBundleShortVersionString')))
    check('store anisette URL',
          store.get('ALTAnisetteURL') == 'https://ani.sidestore.io')
    store_schemes = [sc for t in store.get('CFBundleURLTypes', [])
                     for sc in t.get('CFBundleURLSchemes', [])]
    check('store sidestore schemes',
          'sidestore' in store_schemes
          and 'sidestore-com.SideStore.SideStore' in store_schemes,
          str(store_schemes))
    check('store executable SideStore',
          store.get('CFBundleExecutable') == 'SideStore'
          and exists('Frameworks/SideStoreApp.framework/SideStore'))
    check('no AltStoreCore.framework (SideStore is static)',
          not exists('Frameworks/SideStoreApp.framework/Frameworks/'
                     'AltStoreCore.framework/Info.plist'))
    ja_rel = ('Frameworks/SideStoreApp.framework/ja.lproj/'
              'Localizable.strings')
    check('store ja asset present', exists(ja_rel))
    ja_store = blob(ja_rel).decode('utf-8', 'replace')
    check('store ja has Japanese', 'マイアプリ' in ja_store
          or '見つける' in ja_store or 'ニュース' in ja_store)
    check('store ja entry count >= 900',
          ja_store.count('" = "') >= 900,
          str(ja_store.count('" = "')))
    ja_values = re.findall(r'" = "((?:[^"\\]|\\.)*)";', ja_store)
    check('store ja AppNextStore name, no SideStore residue',
          'AppNextStore' in ja_store
          and not any('SideStore' in v.replace('SideStore.conf', '')
                      or 'AltStore' in v for v in ja_values),
          str([v for v in ja_values if 'SideStore' in v][:3]))
    check('store ja tab/login keys',
          all(k in ja_store for k in
              ('"News" = "ニュース"', '"Settings" = "設定"',
               '"Welcome to SideStore." = "AppNextStoreへようこそ。"')))
    # Default color blue: #007AFF present, stock purple/teal gone.
    car = blob('Frameworks/SideStoreApp.framework/Assets.car')
    blue = struct.pack('<4d', 0 / 255, 122 / 255, 255 / 255, 1.0)
    purple = struct.pack('<4d', 164 / 255, 5 / 255, 250 / 255, 1.0)
    teal = struct.pack('<4d', 1 / 255, 128 / 255, 132 / 255, 1.0)
    check('store default color blue', blue in car)
    check('store stock purple/teal gone',
          purple not in car and teal not in car
          and struct.pack('<4d', 115/255, 4/255, 175/255, 1.0) not in car
          and struct.pack('<4d', 99/255, 3/255, 150/255, 1.0) not in car)
    # Nib-baked purple named-color fallbacks and English tab/login
    # strings must be gone; Japanese replacements present.
    nib_blob = b''
    for name in z.namelist():
        if name.startswith(app + 'Frameworks/SideStoreApp.framework/') \
                and name.endswith('.nib'):
            nib_blob += z.read(name)
    check('store nib purple fallbacks gone',
          b'0.643 0.0196 0.98' not in nib_blob
          and b'0.451 0.0157 0.686' not in nib_blob
          and b'0.388 0.0118 0.588' not in nib_blob)
    check('store nib Japanese tabs/login',
          'ニュース'.encode() in nib_blob
          and 'マイアプリ'.encode() in nib_blob
          and 'AppNextStoreへようこそ。'.encode() in nib_blob
          and b'Welcome to SideStore.' not in nib_blob)
    # Store icon is the AppNext icon (same bytes as host icon).
    check('store icon is AppNext icon',
          blob('Frameworks/SideStoreApp.framework/AppIcon60x60@2x.png')
          == blob('AppIcon60x60@2x.png')
          and blob('Frameworks/SideStoreApp.framework/'
                   'AppIcon76x76@2x~ipad.png')
          == blob('AppIcon76x76@2x~ipad.png'))

    widget = plist('PlugIns/LiveWidgetExtension.appex/Info.plist')
    check('widget ID/executable unchanged',
          widget.get('CFBundleIdentifier')
          == 'com.kdt.livecontainer.LiveWidget'
          and widget.get('CFBundleExecutable') == 'LiveWidgetExtension')
    check('widget name AppNext',
          widget.get('CFBundleDisplayName') == 'AppNext')
    if exists('Metadata.appintents/extract.actionsdata'):
        actions = blob('Metadata.appintents/extract.actionsdata')
        check('app-intent types moved to SideStoreSupport',
              b'16SideStoreSupport20RefreshAllAppsIntentV' in actions
              and b'16SideStoreSupport26RefreshAllAppsWidgetIntentV'
              in actions
              and b'9SideStore20RefreshAllAppsIntentV' not in actions)
    else:
        check('app-intent metadata present', False)

    # Shortcuts/Siri display strings are Japanese with brand names
    # replaced (2026-12-13). Functional type names may still carry
    # the old module names; display titles must not.
    intent_blob = b''
    for name in z.namelist():
        if name.endswith('.intentdefinition') or \
                name.endswith('extract.actionsdata'):
            intent_blob += z.read(name)
    check('shortcuts Japanese titles',
          'IPAをインストール'.encode() in intent_blob
          and 'アプリを表示'.encode() in intent_blob
          and 'すべてのアプリをリフレッシュ'.encode() in intent_blob
          and 'アプリを起動'.encode() in intent_blob
          and 'AppNextStoreでIPAファイルをインストールします。'.encode()
          in intent_blob)
    check('shortcuts no English/brand display titles',
          b'"Install IPA"' not in intent_blob
          and b'>View App<' not in intent_blob
          and b'Installs an IPA file with SideStore.' not in intent_blob
          and b'normal mode in LiveContainer' not in intent_blob
          and b'Refresh All Apps' not in intent_blob)
    _usage = [v for k, v in plist('Info.plist').items()
              if 'UsageDescription' in k and isinstance(v, str)]
    check('usage descriptions Japanese',
          len(_usage) >= 10
          and not any('The guest app is requesting' in v for v in _usage)
          and any('ゲストアプリがこの許可' in v for v in _usage))

    support = blob('Frameworks/SideStoreSupport.framework/SideStoreSupport')
    for needle in (b'group.com.SideStore.SideStore',
                   b'PairingFile_RemoteRP.plist',
                   b'PairingFile_Lockdown.plist',
                   b'appnext-mods-source.by-youhei.workers.dev',
                   b'signingCertificate',
                   b'signingCertificatePassword',
                   b'LCCertificateData',
                   b'LCCertificatePassword',
                   b'SideStoreSigningCertificate.p12'):
        check(f'hook trace {needle.decode()}', needle in support)
    check('certificate folder name in hooks',
          '証明書'.encode('utf-8') in support or
          '証明書'.encode('utf-16-le') in support)
    check('no store color hook', b'hook_colorNamed' not in support)
    # 1.5.5: store start-wizard AppNextVPN button hook.
    check('store wizard appnextvpn trace',
          (b'appnextVPNWizardTapped' in support
           or 'AppNextVPNを設定'.encode() in support
           or 'AppNextVPNを設定'.encode('utf-16-le') in support)
          and (b'AppNextVPN.conf' in support
               or b'dns.adguard-dns.com' in support))
    check('updates tab trace',
          'アップデート'.encode() in blob('Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI')
          if exists('Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI') else False)
    # Both default sources seeded host-side: AppNextStore (public,
    # AppNext only) and 洋平のアプリソース (everything else).
    swiftui = (blob('Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI')
               if exists('Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI')
               else b'')
    check('AppNextStore source trace',
          b'raw.githubusercontent.com/d51youkun/AppNext/main/source/apps.json'
          in swiftui)
    check('yohei app source trace',
          b'appnext-mods-source.by-youhei.workers.dev' in swiftui)
    # 1.5.0 extras: icon export / notification / widget /
    # permissions screens, one-tap update, own widget binary.
    check('extras screens trace',
          'アイコンの書き出し'.encode() in swiftui
          and '権限を全部許可する'.encode() in swiftui
          and 'ウィジェットに表示するアプリ'.encode() in swiftui
          and 'テスト通知を送る'.encode() in swiftui)
    check('one-tap update trace',
          b'InstallAppNotification' in swiftui
          or 'アップデート'.encode() in swiftui)
    check('own widget trace',
          (widget.get('NSExtension') or {}).get(
              'NSExtensionPointIdentifier')
          == 'com.apple.widgetkit-extension')
    check('notification forward trace',
          b'AppNextNotificationForward.txt' in swiftui
          and 'ゲストの通知を転送'.encode() in swiftui)
    # 1.5.1: guest notification forwarding hardening + widget fix.
    # TweakLoader must carry the always-installed hooks and the
    # diagnostic log; the widget binary must adopt
    # containerBackground and read its real (team-suffixed)
    # app groups from its own entitlements.
    tweakloader_bin = (blob('Frameworks/TweakLoader.dylib')
                       if exists('Frameworks/TweakLoader.dylib') else b'')
    check('notification hook hardening trace',
          b'AppNextNotificationLog.txt' in tweakloader_bin
          and b'appnextGuestBundleId' in tweakloader_bin
          and ('転送フック設置'.encode() in tweakloader_bin
               or '転送フック設置'.encode('utf-16-le') in tweakloader_bin))
    check('notification log ui trace',
          b'AppNextNotificationLog.txt' in swiftui
          and '転送ログ'.encode() in swiftui)
    widget_bin = (blob('PlugIns/LiveWidgetExtension.appex/LiveWidgetExtension')
                  if exists('PlugIns/LiveWidgetExtension.appex/LiveWidgetExtension')
                  else b'')
    check('widget containerBackground trace',
          b'containerBackground' in widget_bin)
    check('widget app group entitlement trace',
          b'com.apple.security.application-groups' in widget_bin
          and b'AppNextWidget' in widget_bin)
    # 1.5.2: updates tab source recognition. The tab must show
    # per-source status (recognized count / error + retry)
    # instead of silently looking like "no updates", and the
    # source loader must bypass the local URL cache.
    check('updates source status trace',
          ('件のアプリを認識'.encode() in swiftui
           or '件のアプリを認識'.encode('utf-16-le') in swiftui)
          and ('ソースを取得できませんでした'.encode() in swiftui
               or 'ソースを取得できませんでした'.encode('utf-16-le') in swiftui)
          and ('再読み込み'.encode() in swiftui
               or '再読み込み'.encode('utf-16-le') in swiftui))
    # 1.5.3: JIT failure must surface instead of hanging.
    # Diagnostic log in settings, modal escape buttons, and
    # reason-specific loop failure (NotConnected vs registers).
    check('jit diagnostic log trace',
          b'AppNextJITLog.txt' in swiftui
          and ('診断ログ（JIT・直近）'.encode() in swiftui
               or '診断ログ（JIT・直近）'.encode('utf-16-le') in swiftui))
    check('jit modal escape trace',
          ('JITを待たずに起動'.encode() in swiftui
           or 'JITを待たずに起動'.encode('utf-16-le') in swiftui)
          and ('60秒待ってもJITが成立'.encode() in swiftui
               or '60秒待ってもJITが成立'.encode('utf-16-le') in swiftui))
    check('jit loop reason trace',
          ('デバッグ接続が切れました'.encode() in swiftui
           or 'デバッグ接続が切れました'.encode('utf-16-le') in swiftui)
          and ('応答しませんでした'.encode() in swiftui
               or '応答しませんでした'.encode('utf-16-le') in swiftui))
    # 1.5.4: explicit per-app JIT OFF must win over the global
    # auto flag (YouTube toggle flipped back ON + black screen).
    # Short Japanese literals may be Swift small-string
    # immediates with no contiguous trace; the long defaults
    # key is the reliable binary trace.
    check('jit explicit off trace',
          b'AppNextJITExplicitOff' in swiftui)
    check('source loader no-cache trace',
          b'reloadIgnoringLocalCacheData' in swiftui
          or b'setCachePolicy' in swiftui
          or b'cachePolicy' in swiftui)
    # Guest SiriKit guard: host signature cannot carry
    # com.apple.developer.siri on free/imported signing, so
    # TweakLoader must contain the fail-soft guard.
    tweakloader = (blob('Frameworks/TweakLoader.dylib')
                   if exists('Frameworks/TweakLoader.dylib') else b'')
    check('siri guard trace',
          b'AppNextSiriGuard' in tweakloader
          and b'AppNextIconGuard' in tweakloader
          and b'com.apple.developer.siri' in tweakloader
          and b'INVocabulary' in tweakloader)
    # Built-in JIT: the packaged host binary must carry
    # get-task-allow in its (ad-hoc) signature entitlements, and
    # the JIT UI must include the fixed detection / VPN probe
    # (10.7.1.x tunnel range) traces.
    host_bin = blob('LiveContainer') if exists('LiveContainer') else b''
    check('host get-task-allow entitlement',
          b'<key>get-task-allow</key>' in host_bin)
    check('jit ui trace',
          'JITを有効化'.encode() in swiftui
          and b'10.7.1.1' in swiftui
          and ('VPN到達確認'.encode() in swiftui
               or 'VPN到達確認'.encode('utf-16-le') in swiftui))
    # 1.5.4: AppNextVPN (WireGuard loopback replacing
    # LocalDevVPN). Config export + EMProxy answering server
    # traces; the conf itself is generated on device.
    check('appnextvpn trace',
          b'10.7.0.10/32' in swiftui
          and b'AllowedIPs = 10.7.0.1/32' in swiftui
          and b'Endpoint = 127.0.0.1:51820' in swiftui
          and ('AppNextVPN.confを書き出す'.encode() in swiftui
               or 'AppNextVPN.confを書き出す'.encode('utf-16-le')
               in swiftui))
    # 1.5.5: AdGuard coexistence via DNS. iOS allows one VPN
    # at a time, so AppNextVPN.conf carries AdGuard DNS and
    # an encrypted-DNS (DoH) profile export coexists with
    # the WireGuard tunnel.
    check('appnextdns trace',
          b'DNS = 94.140.14.14, 94.140.15.15' in swiftui
          and b'https://dns.adguard-dns.com/dns-query' in swiftui
          and b'com.apple.dnsSettings.managed' in swiftui
          and ('AppNextDNSプロファイルを書き出す'.encode() in swiftui
               or 'AppNextDNSプロファイルを書き出す'.encode('utf-16-le')
               in swiftui)
          and b'AppNextVPNView' in swiftui)
    # 1.6.0: VPN-free direct mode (ldprobe technique,
    # implemented from its public description). QueryType
    # probe + 127.0.0.1 relay to RemotePairing, minimuxer
    # remote-server binding and StikJIT Configuration
    # override. Long Japanese literals / keys are traces.
    check('vpn-free direct mode trace',
          ('VPN不要モード（直接接続）'.encode() in swiftui
           or 'VPN不要モード（直接接続）'.encode('utf-16-le')
           in swiftui)
          and b'com.apple.mobile.lockdown' in swiftui
          and b'AppNextDirect' in swiftui)
    # 1.6.1: container folders named after the app +
    # ProfileInstall retry with route switching.
    check('container app-name folder trace',
          b'AppNextContainerNames' in swiftui
          and ('コンテナ改名'.encode() in swiftui
               or 'コンテナ改名'.encode('utf-16-le') in swiftui))
    check('profileinstall retry trace',
          ('経路を切り替えて再試行します'.encode() in swiftui
           or '経路を切り替えて再試行します'.encode('utf-16-le')
           in swiftui)
          and ('プロファイルの配置で失敗しました'.encode() in swiftui
               or 'プロファイルの配置で失敗しました'.encode('utf-16-le')
               in swiftui))
    # 1.6.2: ProfileInstall repair in the host engine. The
    # store refresh rejection is a negative misagent Status
    # (profile rejected); repair fetches fresh profiles for
    # every registered App ID and installs them with remove +
    # retry, route switching, and certificate re-creation as
    # a last resort (never revoking).
    check('profileinstall repair trace',
          ('リフレッシュ修復（ProfileInstall対策）'.encode()
           in swiftui
           or 'リフレッシュ修復（ProfileInstall対策）'
           .encode('utf-16-le') in swiftui)
          and ('プロファイル再配置OK'.encode() in swiftui
               or 'プロファイル再配置OK'.encode('utf-16-le')
               in swiftui)
          and ('証明書を作り直して再試行します'.encode() in swiftui
               or '証明書を作り直して再試行します'
               .encode('utf-16-le') in swiftui))
    check('jit menu trace',
          'JIT有効化'.encode() in swiftui
          and '署名・インストール'.encode() in swiftui
          and 'AppNextストア（署名・インストール）'.encode()
          not in swiftui)
    # Guest-launch built-in JIT enabler (2026-12-13): the script
    # must start with the guest, and a script loop must not turn
    # auto-enable off permanently.
    check('jit guest-launch enabler trace',
          'ゲスト起動時のJIT取得'.encode() in swiftui
          and '自動有効化はそのままです'.encode() in swiftui
          and 'スクリプト完了'.encode() in swiftui)
    check('appnext2 recognition trace',
          b'com.kdt.livecontainer2' in swiftui
          and 'AppNextStoreで更新'.encode() in swiftui)
    # AppNext2/3 containers are created with appnext2/appnext3 URL
    # schemes (derived from the name); recognition must probe
    # those, keep livecontainer2/3 as legacy aliases, and declare
    # the schemes in LSApplicationQueriesSchemes or canOpenURL
    # always answers NO.
    check('appnext2/3 scheme recognition trace',
          b'appnext2' in swiftui and b'appnext3' in swiftui
          and b'livecontainer2' in swiftui
          and b'livecontainer3' in swiftui)
    host_info = info if isinstance(info, dict) else {}
    queries = host_info.get('LSApplicationQueriesSchemes') or []
    check('appnext2/3 query schemes declared',
          'appnext2' in queries and 'appnext3' in queries
          and 'livecontainer2' in queries
          and 'livecontainer3' in queries)
    # AppNext2 built-in StikDebug (2026-12-13): the second
    # container carries StikDebug in the built-in store's slot.
    # The guest framework + LCAppInfo must be bundled, and both
    # the Swift UI and the host bootstrap must know the
    # builtinStikDebug guest (gated to appnext2 in transform).
    check('builtin stikdebug framework bundled',
          exists('Frameworks/StikDebugApp.framework/StikDebug')
          and exists('Frameworks/StikDebugApp.framework/LCAppInfo.plist'))
    # 'builtinStikDebug' is a Swift small string in the SwiftUI
    # binary (immediate-encoded, no __cstring trace); the long
    # framework path + accessibility label are the reliable traces
    # there, the ObjC bootstrap string traces in the host binary.
    # LCBootstrap.m compiles into LiveContainerShared.framework,
    # not the host executable.
    shared_bin = (blob('Frameworks/LiveContainerShared.framework/'
                       'LiveContainerShared')
                  if exists('Frameworks/LiveContainerShared.framework/'
                            'LiveContainerShared') else b'')
    # StikDebug Japanese localization (2026-12-13): full ja table
    # for the bundled StikDebug (en table has 333 keys).
    ja_stik_rel = ('Frameworks/StikDebugApp.framework/ja.lproj/'
                   'Localizable.strings')
    ja_stik = (blob(ja_stik_rel).decode('utf-8', 'replace')
               if exists(ja_stik_rel) else '')
    check('stikdebug ja localization bundled',
          ja_stik.count('" = "') >= 333
          and 'JITを有効化' in ja_stik
          and 'ペアリングファイル' in ja_stik
          and '設定' in ja_stik
          and exists('Frameworks/StikDebugApp.framework/ja.lproj/'
                     'InfoPlist.strings'),
          str(ja_stik.count('" = "')))
    check('builtin stikdebug trace',
          b'StikDebugApp.framework' in swiftui
          and ('内蔵StikDebug'.encode() in swiftui
               or '内蔵StikDebug'.encode('utf-16-le') in swiftui)
          and b'builtinStikDebug' in shared_bin
          and b'StikDebugApp.framework' in shared_bin)
    # AppNext2 built-in JIT + auto guest launch + auto script
    # placement (2026-12-13). Long Japanese UI strings and the
    # app-group keys are the reliable binary traces.
    check('appnext2 builtin jit auto trace',
          b'AppNextJITAutoGuestLaunch' in swiftui
          and b'AppNextJITScriptAutoPlaced' in swiftui
          and ('JIT有効化（内蔵JIT）'.encode() in swiftui
               or 'JIT有効化（内蔵JIT）'.encode('utf-16-le') in swiftui)
          and ('JITで起動をONにしたアプリだけ'.encode() in swiftui
               or 'JITで起動をONにしたアプリだけ'.encode('utf-16-le')
               in swiftui))
    # 1.5.7: a freshly installed guest with the JIT option
    # untouched must launch normally (no JIT menu). The long
    # diagnostic reason literal is the binary trace that the
    # global auto flag no longer forces unset guests into JIT.
    # 1.5.7: share-sheet URL conversion table in the share
    # extension (YouTube URL -> LINE must become share text,
    # not a raw https URL LINE cannot open).
    share_bin = (blob('PlugIns/ShareExtension.appex/ShareExtension')
                 if exists('PlugIns/ShareExtension.appex/ShareExtension')
                 else b'')
    check('share link conversion trace',
          b'line://msg/text/' in share_bin
          and b'youtube://www.youtube.com/watch?v=' in share_bin
          and b'twitter://status?id=' in share_bin
          and b'discord://invite/' in share_bin
          and b'tg://resolve?domain=' in share_bin
          and b'whatsapp://send?text=' in share_bin)
    check('jit unset guest normal launch trace',
          '通常（JITオプション未設定のためメニューなし）'.encode()
          in swiftui
          or '通常（JITオプション未設定のためメニューなし）'
          .encode('utf-16-le') in swiftui)
    # 1.5.8: guests carrying their own injection
    # (frida-gadget / h5frida / H5GG) stay out of automatic
    # JIT, past automatic settings migrate off, multitask
    # launch is preferred, and launch/exit diagnostics are
    # recorded. Long keys / diagnostic literals are traces.
    check('existing injection guest jit trace',
          b'AppNextJITExplicitOn' in swiftui
          and b'AppNextExistingInjection' in swiftui
          and ('既存注入のため自動JITなし'.encode() in swiftui
               or '既存注入のため自動JITなし'
               .encode('utf-16-le') in swiftui)
          and ('ゲスト起動記録'.encode() in swiftui
               or 'ゲスト起動記録'.encode('utf-16-le') in swiftui)
          and ('ゲスト終了確認（推定）'.encode() in swiftui
               or 'ゲスト終了確認（推定）'
               .encode('utf-16-le') in swiftui))
    # 1.5.9: synchronous launch record (the 1.5.8 async record
    # never landed: 「ログなし」), forced multitask, port
    # conflict guard, and minimal-footprint hook guards in
    # TweakLoader.
    check('existing injection minimal footprint trace',
          ('既存注入のためマルチタスク強制'.encode() in swiftui
           or '既存注入のためマルチタスク強制'
           .encode('utf-16-le') in swiftui)
          and ('ゲスト起動中止'.encode() in swiftui
               or 'ゲスト起動中止'.encode('utf-16-le')
               in swiftui)
          and b'AppNextExistingInjection' in tweakloader_bin
          and b'AppNextGuestMemoryWarningAt' in swiftui)
    check('NextJITServer display trace',
          'NextJITServer'.encode() in support
          and 'NextJITServer' in ja_store
          and not any('SideJITServer' in v for v in ja_values))
    check('View App IDs japanese trace',
          'App IDを表示'.encode('utf-8') in support
          or 'App IDを表示'.encode('utf-16-le') in support)
    check('credits name trace',
          '夏村洋平'.encode('utf-8') in support
          or '夏村洋平'.encode('utf-16-le') in support)
    check('settings blue lightened',
          struct.pack('<4d', 120/255, 180/255, 1.0, 1.0) in car
          and struct.pack('<4d', 80/255, 150/255, 1.0, 1.0) in car)
    for banned in (b'prefersRemoteAltServer', b'devicePairingFile',
                   b'AppNextSourceRedirectProtocol',
                   b'AltStoreSigningCertificate.p12'):
        check(f'AltStore-era trace absent {banned.decode()}',
              banned not in support)
    check('layout insets hook trace',
          b'hook_setContentInsets' in support)
    # Anisette login seed: remote SideStore (New) + synced 10.12.6
    # client-info overrides + one-time adi.pb reset marker, and the
    # AppNextStore title hook.
    for needle in (b'AppNextAnisetteSeedVersion',
                   b'https://new.ani.sidestore.io',
                   b'useOnDeviceAnisette',
                   b'disableAnisetteRotation',
                   b'customAnisetteClientInfo',
                   b'customAnisetteSerialNumber',
                   b'C02000000000',
                   b'adiPb',
                   b'AppNextStore',
                   b'hook_setTitle',
                   # 1.3.9: no-auto-update seed + Sources title JA.
                   b'AppNextNoAutoUpdateSeedVersion',
                   b'isBackgroundRefreshEnabled'):
        check(f'anisette/title trace {needle.decode()}',
              needle in support)
    check('Sources title JA trace',
          'ソース'.encode('utf-8') in support
          or 'ソース'.encode('utf-16-le') in support)

    # 1.4.8 session-expired / 503 friendly auth error trace.
    check('friendly auth error trace',
          ('セッションが切れました'.encode('utf-8') in support
           or 'セッションが切れました'.encode('utf-16-le') in support)
          and b'hook_alertControllerWithTitle' in support)
    # 1.6.3: GrandSlam client-identity injection in the store
    # process (headers + capp) and -20970/-29004 guidance.
    for needle in (b'X-Apple-Client-App-Name',
                   b'X-Apple-I-Client-Bundle-Id',
                   b'gsa.apple.com',
                   b'capp',
                   b'AppNextGrandSlamResetAt',
                   b'hook_dataTaskWithRequest'):
        check(f'grandslam identity trace {needle.decode()}',
              needle in support)
    check('grandslam -20970 guidance trace',
          'サインインに失敗しました（-20970）'.encode('utf-8') in support
          or 'サインインに失敗しました（-20970）'.encode('utf-16-le')
          in support)
    # 1.6.5: -29004 identity rebuild (adi.pb + identifier)
    # with serial-seeded provisioning.
    for needle in (b'AppNextGrandSlamEnvResetCount',
                   b'SSGrandSlamEnvironmentReset',
                   b'identity-reset=yes',
                   b'serial=placeholder'):
        check(f'grandslam 1.6.5 trace {needle.decode()}',
              needle in support)
    # 1.6.5: every known Apple ID sign-in/session error
    # gets auto-repair + Japanese guidance.
    for needle in (b'SSGrandSlamAuthRepair',
                   b'AppNextAuthRepairCount-',
                   b'token-cleared+reseed',
                   b'anisette-rotate',
                   b'guidance-only'):
        check(f'auth repair trace {needle.decode()}',
              needle in support)
    for text in ('-45063', 'ロック', '2ファクタ認証',
                 '401', 'anisette'):
        check(f'auth guidance trace {text}',
              text.encode('utf-8') in support
              or text.encode('utf-16-le') in support)
    # 1.6.4: NSURLProtocol interception with the complete
    # Xcode identity, modernised client-info and the
    # diagnostic log in the store process.
    for needle in (b'AppNextGrandSlamProtocol',
                   b'AppNextGrandSlam.log',
                   b'com.apple.dt.Xcode',
                   b'com.apple.gs.xcode.auth',
                   b'MacBookPro17,1'):
        check(f'grandslam 1.6.4 trace {needle.decode()}',
              needle in support)
    # 1.6.6: provisioning/lookup passthrough (identity only
    # on SRP GsService2), invalid-response repair, response
    # shape logging; builtin store folder is AppNextStore.
    for needle in (b'passthrough=',
                   b'invalid-response-repair',
                   b'respkeys='):
        check(f'grandslam 1.6.6 trace {needle.decode()}',
              needle in support)
    # 1.6.7: anisette server down (502) falls back to the
    # next known server inside the same sign-in attempt;
    # dead hosts are remembered and reseeding never
    # returns to a freshly-dead server.
    for needle in (b'anisette-fallback',
                   b'AppNextAnisetteDeadHosts',
                   b'fallback='):
        check(f'anisette 1.6.7 trace {needle.decode()}',
              needle in support)
    # 1.6.8: provisioning WebSocket is never intercepted
    # (101 upgrade cannot pass through NSURLProtocol);
    # stored anisette server is health-probed at launch.
    for needle in (b'anisette-ws',
                   b'websocket-passthrough=native',
                   b'anisette-probe',
                   b'provisioning_session'):
        check(f'anisette 1.6.8 trace {needle.decode()}',
              needle in support)
    for needle in (b'anisette-get-headers transport=native',
                   b'/v3/get_headers', b'anisette-error kind=invalid-json'):
        check(f'anisette 1.6.9 trace {needle.decode()}', needle in support)
    check('grandslam 1.6.6 invalid response guidance trace',
          '想定と違う応答'.encode('utf-8') in support
          or '想定と違う応答'.encode('utf-16-le') in support)
    check('builtin store folder AppNextStore trace',
          b'AppNextStore/Documents/PairingFile_RemoteRP.plist'
              in swiftui
          and ('内蔵ストアフォルダ改名'.encode('utf-8') in swiftui
               or '内蔵ストアフォルダ改名'.encode('utf-16-le')
               in swiftui))
    # Rollback seed trace (back to working 1.4.4 defaults).
    check('rollback seed trace',
          b'AppNextRollbackSeed' in swiftui
          and b'LCLaunchInMultitaskMode' in swiftui)

    lcsui = blob('Frameworks/LiveContainerSwiftUI.framework/'
                 'LiveContainerSwiftUI')
    check('developer link is d51youkun/AppNext',
          b'd51youkun/AppNext' in lcsui
          and b'khanhduytran0' not in lcsui
          and b'Huge_Black' not in lcsui)
    # Display-name literals are Swift small strings and may be
    # encoded as immediates with no __cstring trace; the scheme
    # literals are the reliable binary trace of the container
    # slots (see 'appnext2/3 scheme recognition trace' above).
    check('AppNext2/3 container names',
          (b'AppNext2' in lcsui or b'appnext2' in lcsui)
          and (b'AppNext3' in lcsui or b'appnext3' in lcsui))
    # 1.5.6: generated AppNext2/3 display name is plain
    # "AppNext" everywhere (status bar / home screen); the
    # archive code rewrites Info.plist + InfoPlist.strings,
    # and settings distinguish slots as AppNext（2）/（3）.
    # (AppNext（2）/（3） literals are Swift small strings and
    # may leave no __cstring trace; the ObjC archive code's
    # InfoPlist.strings/CFBundleDisplayName literals are the
    # reliable trace.)
    check('container display name AppNext trace',
          (b'InfoPlist.strings' in lcsui or b'InfoPlist.strings' in swiftui)
          and (b'CFBundleDisplayName' in lcsui
               or b'CFBundleDisplayName' in swiftui))
    # Host-side signing engine traces (AppNextSign).
    for needle in (b'AppNextSignEngine', b'ani.sidestore.io',
                   b'AppNextSigningCertificate.p12',
                   b'signingCertificate', b'appleIDEmailAddress',
                   b'appleIDXcodeToken', b'PairingFile_RemoteRP.plist',
                   b'PairingFile_Lockdown.plist'):
        check(f'hostsign trace {needle.decode()}', needle in lcsui)
    check('hostsign Japanese UI trace',
          '署名・インストール'.encode('utf-8') in lcsui
          or '署名・インストール'.encode('utf-16-le') in lcsui)
    check('hostsign AppNextStore login UI trace',
          'AppNextStoreを開いてApple IDにログイン'.encode('utf-8') in lcsui
          or 'AppNextStoreを開いてApple IDにログイン'.encode('utf-16-le')
          in lcsui)
    check('hostsign AppNextStore cert sync trace',
          'AppNextStoreの証明書を取り込みました'.encode('utf-8') in lcsui
          or 'AppNextStoreの証明書を取り込みました'.encode('utf-16-le')
          in lcsui)
    # Anisette key casing: the server returns X-MMe-Client-Info
    # (capital MMe); the wrong-case lookup X-Mme-Client-Info must
    # not come back (AltSign itself only uses the correct case).
    check('anisette client-info key casing',
          b'X-MMe-Client-Info' in lcsui
          and b'X-Mme-Client-Info' not in lcsui)
    # 1.6.3: host-side GrandSlam identity + anisette fallback.
    check('grandslam host identity trace',
          b'X-Apple-Client-App-Name' in lcsui
          and b'X-Apple-I-Client-Bundle-Id' in lcsui
          and b'mac-ani.jkcoxson.com' in lcsui)
    # Certificate import as-is (picker .p12/.mobileprovision/.zip,
    # keychain persistence, cert-limit guidance to import instead
    # of revoking).
    check('certificate import UI trace',
          '証明書をインポート'.encode('utf-8') in lcsui
          or '証明書をインポート'.encode('utf-16-le') in lcsui)
    check('certificate import log trace',
          '証明書を取り込みました'.encode('utf-8') in lcsui
          or '証明書を取り込みました'.encode('utf-16-le') in lcsui)
    check('install progress bar trace',
          'インストール完了'.encode('utf-8') in lcsui
          or 'インストール完了'.encode('utf-16-le') in lcsui)
    check('rebuilt store UI trace',
          '新規インストール'.encode('utf-8') in lcsui
          or '新規インストール'.encode('utf-16-le') in lcsui)
    check('jitless one-tap placement trace',
          'JITレスに1タップで配置'.encode('utf-8') in lcsui
          or 'JITレスに1タップで配置'.encode('utf-16-le') in lcsui)
    check('built-in JIT one-tap UI trace',
          'JITを有効化（デバッガ接続・ゲスト起動待ち）'.encode('utf-8')
          in lcsui
          or 'JITを有効化（デバッガ接続・ゲスト起動待ち）'
          .encode('utf-16-le') in lcsui)
    check('JIT auto-enable trace',
          '1度有効化したら次から自動'.encode('utf-8') in lcsui
          or '1度有効化したら次から自動'.encode('utf-16-le')
          in lcsui)
    check('JIT settings-menu target trace',
          '対象ゲスト'.encode('utf-8') in lcsui
          or '対象ゲスト'.encode('utf-16-le') in lcsui)
    check('JIT script assignment trace',
          '対象ゲストに割り当て'.encode('utf-8') in lcsui
          or '対象ゲストに割り当て'.encode('utf-16-le') in lcsui)
    check('JIT signed-only target trace',
          '署名して入れたアプリ'.encode('utf-8') in lcsui
          or '署名して入れたアプリ'.encode('utf-16-le') in lcsui)
    check('JIT trust guidance trace',
          '信頼の通知が来ないとき'.encode('utf-8') in lcsui
          or '信頼の通知が来ないとき'.encode('utf-16-le') in lcsui)
    check('JIT no installed-guest target trace',
          '対象ゲスト: インストール済み'.encode('utf-8') not in lcsui
          and '対象ゲスト: インストール済み'.encode('utf-16-le')
          not in lcsui)
    check('JIT Mac companion guidance trace',
          'MacのAppNext Loader'.encode('utf-8') in lcsui
          or 'MacのAppNext Loader'.encode('utf-16-le') in lcsui)
    check('pairing export trace',
          'ペアリングファイルを取り出す'.encode('utf-8') in lcsui
          or 'ペアリングファイルを取り出す'.encode('utf-16-le') in lcsui)
    # Revocation must never happen: the revoke toggle/log strings
    # are gone from the host binary entirely.
    check('no certificate revoke UI/log trace',
          '最も古い証明書を失効'.encode('utf-8') not in lcsui
          and '最も古い証明書を失効'.encode('utf-16-le') not in lcsui)
    # SideStore session handover log (adsid + Xcode token reuse).
    check('AppNextStore session handover trace',
          'AppNextStoreのログイン情報でセッションを引き継ぎました'
          .encode('utf-8') in lcsui
          or 'AppNextStoreのログイン情報でセッションを引き継ぎました'
          .encode('utf-16-le') in lcsui)
    check('cert-limit import guidance trace',
          '既存の証明書をインポートしてください'.encode('utf-8') in lcsui
          or '既存の証明書をインポートしてください'.encode('utf-16-le') in lcsui)

    # Executable bits + CodeResources hash integrity for host/store.
    for rel in ('LiveContainer',
                'Frameworks/SideStoreApp.framework/SideStore',
                'Frameworks/StikDebugApp.framework/StikDebug'):
        zi = z.getinfo(app + rel)
        mode = (zi.external_attr >> 16) & 0o777
        check(f'executable bit {rel}', bool(mode & 0o111), oct(mode))

    def cr_ok(root_rel, label):
        cr = plist(root_rel + '_CodeSignature/CodeResources')
        bad = []
        for rel, entry in cr.get('files2', {}).items():
            full = app + root_rel + rel
            if full not in names:
                if isinstance(entry, dict) and entry.get('optional'):
                    continue
                bad.append(rel + ' (missing)')
                continue
            digest = hashlib.sha256(z.read(full)).digest()
            if entry.get('hash2') != digest:
                bad.append(rel)
        check(f'CodeResources integrity {label}', not bad, str(bad[:3]))

    cr_ok('', 'host')
    cr_ok('Frameworks/SideStoreApp.framework/', 'store')

    size = os.path.getsize(args.ipa)
    check('IPA size sane (>30MB)', size > 30_000_000, str(size))

    failed = [c for c in CHECKS if not c[1]]
    print(f'\n{len(CHECKS) - len(failed)}/{len(CHECKS)} checks passed')
    if failed:
        sys.exit(1)


if __name__ == '__main__':
    main()
