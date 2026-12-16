#!/usr/bin/env python3
"""Package AppNext: transformed LiveContainer host (full source build)
+ builtin SideStore (Beta) + StikDebug.

The builtin store is the official SideStore nightly (the Beta build
LiveContainer+SideStore ships) converted to SideStoreApp.framework
(dylibify). Its name and icon stay SideStore; the default color is
patched to blue in Assets.car and Japanese localization assets are
installed. Apple ID login is SideStore's own mechanism; the
certificate it extracts is bridged to the host (SideStoreSupport
hooks). Bundle IDs, group IDs and existing URL schemes are unchanged.
"""
import argparse
import glob
import hashlib
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from nibtool import process_nib  # noqa: E402

NEW_NAME = 'AppNext'
APP_GROUP = 'group.com.SideStore.SideStore'
URL_RE = re.compile(r'https?://[^\s)\]]+')


def log(msg):
    print(msg, flush=True)


def fail(msg):
    print(f'PACKAGE FAILED: {msg}', file=sys.stderr, flush=True)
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


def walk_strings(obj, fn):
    if isinstance(obj, dict):
        return {k: walk_strings(v, fn) for k, v in obj.items()}
    if isinstance(obj, list):
        return [walk_strings(v, fn) for v in obj]
    if isinstance(obj, str):
        return fn(obj)
    return obj


def load_plist(path):
    with open(path, 'rb') as f:
        return plistlib.load(f)


def save_plist(obj, path, fmt=plistlib.FMT_BINARY):
    with open(path, 'wb') as f:
        plistlib.dump(obj, f, fmt=fmt)


def png_size(path):
    with open(path, 'rb') as f:
        head = f.read(24)
    assert head[:8] == b'\x89PNG\r\n\x1a\n', path
    return struct.unpack('>II', head[16:24])


def icon_src(assets, px, grey=False):
    icons = os.path.join(assets, 'icons')
    prefix = 'Grey-Icon-' if grey else 'Icon-'
    for name in sorted(os.listdir(icons)):
        if name.startswith(prefix) and name.endswith('.png'):
            p = os.path.join(icons, name)
            if png_size(p) == (px, px):
                return p
    fail(f'no {px}px icon asset (grey={grey})')


# ------------------------------------------------------------- CodeResources
GUEST = ('Frameworks/SideStoreApp.framework/',
         'Frameworks/StikDebugApp.framework/',
         'PlugIns/LiveWidgetExtension.appex/')


def regenerate_cr_generic(root, label):
    cr_path = os.path.join(root, '_CodeSignature', 'CodeResources')
    orig = load_plist(cr_path) if os.path.exists(cr_path) else {}
    files, files2 = {}, {}
    for dirpath, _d, filenames in os.walk(root):
        for fn in filenames:
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root).replace(os.sep, '/')
            if rel.startswith('_CodeSignature/') or fn == '.DS_Store':
                continue
            data = open(full, 'rb').read()
            sha1 = hashlib.sha1(data).digest()
            sha2 = hashlib.sha256(data).digest()
            if rel in ('Info.plist', 'PkgInfo'):
                files[rel] = sha1
                continue
            optional = '.lproj/' in rel
            if optional:
                files[rel] = {'hash': sha1, 'optional': True}
                files2[rel] = {'hash2': sha2, 'optional': True}
            else:
                files[rel] = sha1
                files2[rel] = {'hash2': sha2}
    os.makedirs(os.path.dirname(cr_path), exist_ok=True)
    save_plist({'files': files, 'files2': files2,
                'rules': orig.get('rules', {}),
                'rules2': orig.get('rules2', {})}, cr_path)
    log(f'  {label}: CodeResources regenerated ({len(files2)} files)')


def host_cr_file_set(app_root):
    out = set()
    for dirpath, _d, filenames in os.walk(app_root):
        for fn in filenames:
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, app_root).replace(os.sep, '/')
            if rel.startswith('_CodeSignature/') or rel.startswith(GUEST):
                continue
            if fn == '.DS_Store' or rel == 'embedded.mobileprovision':
                continue
            if fn == 'locversion.plist' and '.lproj/' in rel:
                continue
            if '/' not in rel and (fn.endswith('.intentdefinition')
                                   or fn == 'LiveContainer'):
                continue
            if rel.startswith('Metadata.appintents/'):
                continue
            out.add(rel)
    out.discard('Info.plist')
    out.discard('PkgInfo')
    return out


def regenerate_host_cr(app):
    orig = load_plist(os.path.join(app, '_CodeSignature', 'CodeResources'))
    files, files2 = {}, {}
    for rel in sorted(host_cr_file_set(app)):
        data = open(os.path.join(app, rel), 'rb').read()
        sha1 = hashlib.sha1(data).digest()
        sha2 = hashlib.sha256(data).digest()
        if '.lproj/' in rel:
            files[rel] = {'hash': sha1, 'optional': True}
            files2[rel] = {'hash2': sha2, 'optional': True}
        else:
            files[rel] = sha1
            files2[rel] = {'hash2': sha2}
    for extra in ('Info.plist', 'PkgInfo'):
        p = os.path.join(app, extra)
        if os.path.exists(p):
            files[extra] = hashlib.sha1(open(p, 'rb').read()).digest()
    save_plist({'files': files, 'files2': files2,
                'rules': orig['rules'], 'rules2': orig['rules2']},
               os.path.join(app, '_CodeSignature', 'CodeResources'))
    log(f'  host: CodeResources regenerated ({len(files2)} files)')


# ------------------------------------------------------------------- steps
def dylibify_convert(app_src, framework_dst, dylibify, ldid, label):
    """Copy an .app to a .framework, dylibify its executable, ad-hoc sign."""
    if os.path.exists(framework_dst):
        shutil.rmtree(framework_dst)
    shutil.copytree(app_src, framework_dst, symlinks=True)
    info = load_plist(os.path.join(framework_dst, 'Info.plist'))
    exe_name = info['CFBundleExecutable']
    exe = os.path.join(framework_dst, exe_name)
    dylib = exe + '.dylib'
    subprocess.run([dylibify, exe, dylib], check=True)
    os.remove(exe)
    os.rename(dylib, exe)
    os.chmod(exe, 0o755)
    subprocess.run([ldid, '-S', exe], check=True)
    log(f'  {label}: converted to framework, dylibified, ad-hoc signed')
    return info


def step_host(app, version, assets):
    p = os.path.join(app, 'Info.plist')
    info = load_plist(p)
    if info.get('CFBundleIdentifier') != 'com.kdt.livecontainer':
        fail(f"host bundle ID drifted: {info.get('CFBundleIdentifier')}")
    # CFBundleExecutable must name a real file in the bundle; external
    # signers (isideload/AltSign) resolve the executable through it.
    # (Regression: a blanket LiveContainer->AppNext rebrand once
    # rewrote this key while the file stayed named LiveContainer.)
    exe_name = info.get('CFBundleExecutable')
    if not exe_name or not os.path.isfile(os.path.join(app, exe_name)):
        fail(f'host CFBundleExecutable {exe_name!r} does not match a '
             f'real file in {app}')
    info['CFBundleDisplayName'] = NEW_NAME
    info['CFBundleName'] = NEW_NAME
    info['CFBundleShortVersionString'] = version
    info['CFBundleVersion'] = version
    info['ALTAppGroups'] = [APP_GROUP]
    # Certificate import: declare .p12/.mobileprovision/.zip so the
    # Files app and document pickers offer them to AppNext (the
    # folder-based import in SideStoreSupport does the actual work;
    # this only stops the files being greyed out / unopenable).
    doc_types = info.setdefault('CFBundleDocumentTypes', [])
    declared = {t for entry in doc_types
                for t in entry.get('LSItemContentTypes', [])}
    for type_name, uti in (('署名証明書', 'com.rsa.pkcs-12'),
                           ('プロビジョニングプロファイル',
                            'com.apple.mobileprovision'),
                           ('証明書パッケージ', 'public.zip-archive'),
                           ('iOSアプリ', 'com.apple.itunes.ipa')):
        if uti not in declared:
            doc_types.append({'CFBundleTypeName': type_name,
                              'CFBundleTypeRole': 'Viewer',
                              'LSHandlerRank': 'Alternate',
                              'LSItemContentTypes': [uti]})
    imported = info.setdefault('UTImportedTypeDeclarations', [])
    imported_ids = {d.get('UTTypeIdentifier') for d in imported}
    for uti, ext, desc in (
            ('com.rsa.pkcs-12', 'p12', '署名証明書'),
            ('com.apple.mobileprovision', 'mobileprovision',
             'プロビジョニングプロファイル')):
        if uti not in imported_ids:
            imported.append({
                'UTTypeIdentifier': uti,
                'UTTypeDescription': desc,
                'UTTypeConformsTo': ['public.data'],
                'UTTypeTagSpecification': {
                    'public.filename-extension': ext}})
    # Host-side signing/install (AppNextSign): device connection over
    # LocalDevVPN needs the local-network prompt and RemotePairing
    # Bonjour service discovery.
    info['NSLocalNetworkUsageDescription'] = (
        'AppNextは、IPAのインストールとリフレッシュのために'
        'LocalDevVPN経由でこの端末に接続します。')
    bonjour = info.setdefault('NSBonjourServices', [])
    for service in ('_remotepairing._tcp',
                    '_remotepairing-pairable-host._tcp',
                    '_remotepairing-manual-pairing._tcp'):
        if service not in bonjour:
            bonjour.append(service)
    info['UIFileSharingEnabled'] = True
    info['LSSupportsOpeningDocumentsInPlace'] = True
    schemes = []
    for t in info.get('CFBundleURLTypes', []):
        schemes += t.get('CFBundleURLSchemes', [])
    for scheme, name in (('sidestore', 'AppNextStore General'),
                         ('sidestore-com.kdt.livecontainer',
                          'AppNextStore AppNext'),
                         ('altstore', 'AppNext General'),
                         ('altstore-classic', 'AppNext Classic')):
        if scheme not in schemes:
            info.setdefault('CFBundleURLTypes', []).append(
                {'CFBundleTypeRole': 'Editor', 'CFBundleURLName': name,
                 'CFBundleURLSchemes': [scheme]})
    for key in ('INIntentsSupported', 'NSUserActivityTypes'):
        values = info.setdefault(key, [])
        for intent in ('RefreshAllIntent', 'ViewAppIntent'):
            if intent not in values:
                values.append(intent)
    for key in ('CFBundleIcons', 'CFBundleIcons~ipad'):
        icons = info.get(key)
        if not icons:
            continue
        prim = icons.get('CFBundlePrimaryIcon', {})
        prim.pop('CFBundleIconName', None)
        prim['CFBundleIconFiles'] = ['AppIcon60x60']
        for entry in icons.get('CFBundleAlternateIcons', {}).values():
            entry.pop('CFBundleIconName', None)
            entry['CFBundleIconFiles'] = ['AppIconGrey60x60']
    save_plist(info, p)
    for fn, px, grey in (('AppIcon60x60@2x.png', 120, False),
                         ('AppIcon76x76@2x~ipad.png', 152, False),
                         ('AppIconGrey60x60@2x.png', 120, True),
                         ('AppIconGrey76x76@2x~ipad.png', 152, True)):
        shutil.copyfile(icon_src(assets, px, grey), os.path.join(app, fn))
    log(f'host: {NEW_NAME} {version}, ALTAppGroups=[{APP_GROUP}], '
        'sidestore schemes, file-based icons')


OLDSTYLE_RE = re.compile(r'("(?:[^"\\]|\\.)*"\s*=\s*)"((?:[^"\\]|\\.)*)"(\s*;)')


def _unescape(s):
    return (s.replace('\\n', '\n').replace('\\t', '\t')
             .replace('\\"', '"').replace('\\\\', '\\'))


def _escape(s):
    return (s.replace('\\', '\\\\').replace('"', '\\"')
             .replace('\n', '\\n').replace('\t', '\\t'))


def rebrand_oldstyle_strings(path):
    txt = open(path, encoding='utf-8').read()
    count = [0]

    def sub(m):
        val = _unescape(m.group(2))
        new = rebrand(val)
        if new != val:
            count[0] += 1
            return f'{m.group(1)}"{_escape(new)}"{m.group(3)}'
        return m.group(0)

    out = OLDSTYLE_RE.sub(sub, txt)
    out = out.replace(
        'AltStore Classic - Japanese localization (AltContainerPlus)',
        'AppNext - Japanese localization')
    if out != txt:
        open(path, 'w', encoding='utf-8').write(out)
    return count[0]


# Exact user-visible strings baked into SideStore storyboard/nib
# files (tab titles, login sheet, settings rows). Outlet/segue/class
# names are never in this table, so exact-match replacement is safe.
NIB_JA = {
    'News': 'ニュース',
    'Sources': 'ソース',
    'Browse': 'ブラウズ',
    'My Apps': 'マイアプリ',
    'Settings': '設定',
    'All News': 'すべてのニュース',
    'All Apps': 'すべてのアプリ',
    'Add Source': 'ソースを追加',
    'Source Name': 'ソース名',
    'Subtitle': 'サブタイトル',
    'Version Notes': 'バージョン情報',
    'Permissions': '権限',
    "What's New": '新着情報',
    'FREE': '無料',
    'Beta Badge': 'ベータ',
    'App Name': 'アプリ名',
    'Developer': '開発者',
    'Welcome to SideStore.': 'AppNextStoreへようこそ。',
    'Sign in with your Apple ID to get started.':
        'はじめるにはApple IDでサインインしてください。',
    'APPLE ID': 'APPLE ID',
    'PASSWORD': 'パスワード',
    'Sign in': 'サインイン',
    'Why do we need this?': 'なぜ必要ですか？',
    "Your Apple ID is used to configure apps so they can be installed on this device. Your credentials will be stored securely in this device's Keychain and sent only to Apple for authentication.":
        'Apple IDは、この端末にアプリをインストールできるよう設定するために使われます。認証情報はこの端末のキーチェーンに安全に保存され、認証のためにAppleにのみ送信されます。',
    'How it works': '仕組み',
    'Launch SideStore': 'AppNextStoreを起動',
    'Leave SideStore running in the background on your idevice.':
        'AppNextStoreをバックグラウンドで起動したままにしてください。',
    'Connect to Wi-Fi and VPN': 'Wi-FiとVPNに接続',
    'Enable LocalDevVPN and use Sidestore on the go.':
        'LocalDevVPNを有効にすれば、外出先でもAppNextStoreを使えます。',
    'Download Apps': 'アプリをダウンロード',
    'Browse and download apps directly from SideStore.':
        'AppNextStoreから直接アプリを探してダウンロードできます。',
    'Apps Refresh Automatically': 'アプリは自動でリフレッシュ',
    'Apps are refreshed in the background while you are on SideStore VPN!':
        'VPN接続中は、アプリがバックグラウンドでリフレッシュされます！',
    'Got it': 'わかりました',
    'Resign Now': '今すぐ再署名',
    'Resign Later': 'あとで再署名',
    'Resign SideStore': 'AppNextStoreを再署名',
    'Select a Team': 'チームを選択',
    'Close': '閉じる',
    'Back': '戻る',
    'Installed': 'インストール済み',
    'Refresh All': 'すべてリフレッシュ',
    'App IDs': 'App ID',
    'View App IDs': 'App IDを表示',
    'Support us': '応援する',
    'Support the team': 'チームを応援',
    'SideStore Team': '夏村洋平',
    'Side Team': '夏村洋平',
    'SideTeam': '夏村洋平',
    'Become a patron!': '支援者になる！',
    'Follow us on Twitter!': 'Twitterでフォロー！',
    'Follow us on Instagram!': 'Instagramでフォロー！',
    'Follow SideStore for updates': 'アップデート情報をフォロー',
    'Change App Icon': 'アプリアイコンを変更',
    'Background Refresh': 'バックグラウンドリフレッシュ',
    'Disable Idle Timeout': 'アイドルタイムアウトを無効化',
    'Allow Siri To Refresh Apps…': 'Siriによるアプリのリフレッシュを許可…',
    'Disable App Limit': 'アプリ上限を無効化',
    'Health Check': 'ヘルスチェック',
    'View Error Log': 'エラーログを表示',
    'Error Log': 'エラーログ',
    'Refresh Attempts': 'リフレッシュ試行履歴',
    'View Refresh Attempts': 'リフレッシュ試行履歴を表示',
    'Storage Explorer': 'ストレージエクスプローラ',
    'Clear Data Cache…': 'データキャッシュを消去…',
    'Asset Designer': 'アセットデザイナー',
    'Licenses': 'ライセンス',
    'Software Licenses': 'ソフトウェアライセンス',
    'Enable Beta Updates': 'ベータアップデートを有効化',
    'Beta Updates Track': 'ベータアップデートのトラック',
    'stable': '安定版',
    'Send Feedback': 'フィードバックを送信',
    'Pairing File Management': 'ペアリングファイル管理',
    'Anisette Servers': 'Anisetteサーバー',
    'Connection Config': '接続設定',
    'Network Discovery (mDNS)': 'ネットワーク検出（mDNS）',
    'Developer Portal Services': '開発者ポータルサービス',
    'Profiles Management': 'プロファイル管理',
    'Certificate Management': '証明書管理',
    'Backup & Restore': 'バックアップと復元',
    'User Customizations': 'ユーザーカスタマイズ',
    'Prompt AppExtns Customization': 'アプリ拡張のカスタマイズを確認',
    'Developer Options': '開発者オプション',
    'Experimental Features': '実験的機能',
    'Sign in with Apple ID': 'Apple IDでサインイン',
    'Name': '名前',
    'Email': 'メール',
    'Type': '種類',
    'Developers': '開発者',
    'ACCOUNT': 'アカウント',
    'UI Designer': 'UIデザイナー',
    'Fabian (thdev)': '夏村洋平',
    'Chris (LitRitt)': '夏村洋平',
    'AppNextStore Team': '夏村洋平',
    'SideJITServer': 'NextJITServer',
    'Enable SideJITServer': 'NextJITServer を有効化',
    'Test Connection (Ping)': '接続テスト（Ping）',
    'Refresh Device Cache (/re/)': 'デバイスキャッシュ更新（/re/）',
    'Check Version Info (/ver/)': 'バージョン情報確認（/ver/）',
    'Advertising server...': 'サーバーを広告中…',
    'Device ID': 'デバイスID',
    'Port': 'ポート',
    'Pair with SideStore': 'Pair with AppNext',

    'SIGN OUT': 'サインアウト',
    # Named-color fallback values baked into nibs (purple -> blue).
    '0.643 0.0196 0.98': '0 0.478 1',
    '0.451 0.0157 0.686': '0 0.251 0.867',
    '0.388 0.0118 0.588': '0 0.188 0.706',
}


def _nib_transform(payload):
    if not payload or payload[0] == 0x07:
        return None
    try:
        s = payload.decode('utf-8')
    except Exception:
        return None
    if not all(ch.isprintable() or ch in '\n\t' for ch in s):
        return None
    if s in NIB_JA:
        return NIB_JA[s].encode('utf-8')
    if '_TtC' in s or '://' in s:
        return None
    if any(b in s for b in ('AltStore', 'SideStore', 'Sidestore', 'SideJITServer', 'Fabian', 'LitRitt',
                            'LiveContainer', 'SideTeam', 'Side Team')):
        return rebrand(s).encode('utf-8')
    return None


def _color_quad(r, g, b):
    return struct.pack('<4d', r / 255.0, g / 255.0, b / 255.0, 1.0)


def patch_assets_car_blue(path):
    """SideStore default color: purple/teal -> blue (#007AFF family).

    The named colors live in Assets.car as float64 RGBA quads. Counts
    are asserted so an upstream asset change fails the build instead
    of silently shipping the stock purple default.
    """
    data = open(path, 'rb').read()
    replacements = [
        ((164, 5, 250), (0, 122, 255), 1),      # Primary purple
        ((111, 180, 159), (64, 156, 255), 1),   # GradientTop light
        ((1, 128, 132), (0, 122, 255), 2),      # Gradient teal
        ((2, 82, 103), (0, 64, 221), 1),        # GradientBottom dark
        ((115, 4, 175), (120, 180, 255), 2),    # SettingsBackground (light blue)
        ((99, 3, 150), (80, 150, 255), 2),      # SettingsHighlighted (light blue)
    ]
    for old, new, expected in replacements:
        old_q, new_q = _color_quad(*old), _color_quad(*new)
        found = data.count(old_q)
        if found != expected:
            fail(f'Assets.car color {old}: found {found}, '
                 f'expected {expected} (upstream assets drifted)')
        data = data.replace(old_q, new_q)
    for purple in ((164, 5, 250), (115, 4, 175), (99, 3, 150)):
        if _color_quad(*purple) in data:
            fail(f'Assets.car purple {purple} remains after blue patch')
    if _color_quad(0, 122, 255) not in data:
        fail('Assets.car blue patch did not take')
    open(path, 'wb').write(data)
    log('  store Assets.car: default color purple/teal -> blue #007AFF')


def step_store(app, sidestore_app, assets, dylibify, ldid, lcappinfo):
    ssfw = os.path.join(app, 'Frameworks', 'SideStoreApp.framework')
    info = dylibify_convert(sidestore_app, ssfw, dylibify, ldid, 'store')
    if info.get('CFBundleIdentifier') != 'com.SideStore.SideStore':
        fail(f"store bundle ID drifted: {info.get('CFBundleIdentifier')}")
    store_version = info.get('CFBundleShortVersionString', '')
    if not store_version.startswith('0.7.0-'):
        fail(f'store is not a SideStore Beta nightly: {store_version}')
    plugins = os.path.join(ssfw, 'PlugIns')
    if os.path.isdir(plugins):
        shutil.rmtree(plugins)
    if lcappinfo and os.path.exists(lcappinfo):
        shutil.copyfile(lcappinfo, os.path.join(ssfw, 'LCAppInfo.plist'))

    # Japanese localization assets for the builtin store.
    # Values are rebranded to AppNextStore on install.
    ja_dst = os.path.join(ssfw, 'ja.lproj', 'Localizable.strings')
    os.makedirs(os.path.dirname(ja_dst), exist_ok=True)
    shutil.copyfile(os.path.join(assets, 'ja',
                                 'sidestore-Localizable.strings'), ja_dst)
    n = rebrand_oldstyle_strings(ja_dst)
    log(f'  store ja.lproj/Localizable.strings: ja installed, '
        f'{n} brand values adjusted')

    patch_assets_car_blue(os.path.join(ssfw, 'Assets.car'))

    p = os.path.join(ssfw, 'Info.plist')
    info = load_plist(p)
    # AppNext 1.3.2: display name and icon are AppNextStore/AppNext
    # (bundle ID and executable name stay SideStore).
    info['CFBundleName'] = 'AppNextStore'
    info['CFBundleDisplayName'] = 'AppNextStore'
    info['NSLocalNetworkUsageDescription'] = (
        'AppNextStoreは、アプリのインストールとリフレッシュのために'
        'ローカルネットワークを使用します。')
    for _k in ('NSLocationAlwaysAndWhenInUseUsageDescription',
               'NSLocationWhenInUseUsageDescription'):
        info[_k] = ('AppNextStoreは、バックグラウンドで動作を続け'
                    'リフレッシュを維持するために位置情報を使用します。')
    for key in ('CFBundleIcons', 'CFBundleIcons~ipad'):
        icons = info.get(key)
        if not icons:
            continue
        prim = icons.get('CFBundlePrimaryIcon', {})
        prim.pop('CFBundleIconName', None)
        prim.pop('NSAppIconComplementingColorNames', None)
        prim['CFBundleIconFiles'] = ['AppIcon60x60', 'AppIcon76x76']
    save_plist(info, p)
    for fn, px in (('AppIcon60x60@2x.png', 120),
                   ('AppIcon76x76@2x~ipad.png', 152)):
        shutil.copyfile(icon_src(assets, px), os.path.join(ssfw, fn))
    changed = 0
    for fp in glob.glob(os.path.join(ssfw, '**', '*.nib'), recursive=True):
        raw = open(fp, 'rb').read()
        try:
            out = process_nib(raw, _nib_transform)
        except Exception as e:
            log(f'  nib skipped ({e}): {os.path.relpath(fp, ssfw)}')
            continue
        if out != raw:
            open(fp, 'wb').write(out)
            changed += 1
    log(f'  store: AppNextStore name, AppNext icon, blue default, '
        f'nib brand texts in {changed} files')
    regenerate_cr_generic(ssfw, 'store framework')


def step_widget_and_intents(app, sidestore_app, ldid, adhoc_ent):
    src = os.path.join(sidestore_app, 'PlugIns', 'AltWidgetExtension.appex')
    dst = os.path.join(app, 'PlugIns', 'LiveWidgetExtension.appex')
    if os.path.isdir(dst):
        # 1.5.0: 自前ウィジェット（同じLiveWidget枠・App ID不変）を
        # そのまま使う。表示名だけAppNextに揃えて再署名する。
        p = os.path.join(dst, 'Info.plist')
        info = load_plist(p)
        info['CFBundleDisplayName'] = 'AppNext'
        info['CFBundleName'] = 'AppNext'
        save_plist(info, p)
        exe = os.path.join(dst, info.get('CFBundleExecutable',
                                         'LiveWidgetExtension'))
        prov = os.path.join(dst, 'embedded.mobileprovision')
        if os.path.exists(prov):
            os.remove(prov)
        if adhoc_ent and os.path.exists(adhoc_ent):
            subprocess.run([ldid, f'-S{adhoc_ent}', exe], check=True)
        else:
            subprocess.run([ldid, '-S', exe], check=True)
        regenerate_cr_generic(dst, 'widget appex')
        log('  widget: own AppNext widget kept (LiveWidget slot)')
    elif os.path.isdir(src):
        if os.path.exists(dst):
            shutil.rmtree(dst)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copytree(src, dst, symlinks=True)
        p = os.path.join(dst, 'Info.plist')
        info = load_plist(p)
        info['CFBundleDisplayName'] = 'AppNextStore'
        info['CFBundleName'] = 'AppNextStore'
        info['CFBundleIdentifier'] = 'com.kdt.livecontainer.LiveWidget'
        old_exe = info.get('CFBundleExecutable', 'AltWidgetExtension')
        info['CFBundleExecutable'] = 'LiveWidgetExtension'
        save_plist(info, p)
        exe = os.path.join(dst, 'LiveWidgetExtension')
        if old_exe != 'LiveWidgetExtension':
            os.rename(os.path.join(dst, old_exe), exe)
        prov = os.path.join(dst, 'embedded.mobileprovision')
        if os.path.exists(prov):
            os.remove(prov)
        if adhoc_ent and os.path.exists(adhoc_ent):
            subprocess.run([ldid, f'-S{adhoc_ent}', exe], check=True)
        else:
            subprocess.run([ldid, '-S', exe], check=True)
        regenerate_cr_generic(dst, 'widget appex')
        log('  widget: SideStore widget as LiveWidgetExtension')
    for fn in ('Intents.intentdefinition', 'ViewApp.intentdefinition'):
        src_f = os.path.join(sidestore_app, fn)
        if os.path.exists(src_f):
            shutil.copyfile(src_f, os.path.join(app, fn))
    meta_src = os.path.join(sidestore_app, 'Metadata.appintents')
    if os.path.isdir(meta_src):
        meta_dst = os.path.join(app, 'Metadata.appintents')
        if os.path.exists(meta_dst):
            shutil.rmtree(meta_dst)
        shutil.copytree(meta_src, meta_dst)
        # App-intent type names move to the support framework's module.
        actions = os.path.join(meta_dst, 'extract.actionsdata')
        if os.path.exists(actions):
            data = open(actions, 'rb').read()
            for old, new in (
                    (b'9SideStore20RefreshAllAppsIntentV',
                     b'16SideStoreSupport20RefreshAllAppsIntentV'),
                    (b'9SideStore26RefreshAllAppsWidgetIntentV',
                     b'16SideStoreSupport26RefreshAllAppsWidgetIntentV')):
                if data.count(old) < 1:
                    fail(f'app-intent type {old!r} not found in '
                         'extract.actionsdata (upstream drift)')
                data = data.replace(old, new)
            open(actions, 'wb').write(data)
    log('  intents: SideStore RefreshAll/ViewApp definitions installed')


# Shortcuts / Siri intent display strings -> Japanese, brand names
# replaced with AppNext / AppNextStore (user instruction 2026-12-13).
# Only display strings are rewritten; intent identifiers, type names
# and parameter names stay untouched so execution is unchanged.
INTENT_JA = {
    'Install IPA': 'IPAをインストール',
    'Install ${ipaFile}': '${ipaFile}をインストール',
    'Installs an IPA file with SideStore.':
        'AppNextStoreでIPAファイルをインストールします。',
    'IPA File': 'IPAファイル',
    'View App': 'アプリを表示',
    'Select App': 'アプリを選択',
    'App': 'アプリ',
    'Refresh All Apps': 'すべてのアプリをリフレッシュ',
    'Refresh Apps via Widget': 'ウィジェットからアプリをリフレッシュ',
    'Refreshes your sideloaded apps to prevent them from expiring.':
        '署名して入れたアプリの期限が切れないようリフレッシュします。',
    'All apps have been refreshed.': 'すべてのアプリをリフレッシュしました。',
    'Localized Description': '説明',
    'Refresh ${applicationName}': '${applicationName}をリフレッシュ',
    'Refresh ${applicationName} apps':
        '${applicationName}のアプリをリフレッシュ',
    'Refresh my ${applicationName} apps':
        '${applicationName}のアプリをリフレッシュ',
    'Refresh apps with ${applicationName}':
        '${applicationName}でアプリをリフレッシュ',
    'Install IPA with ${applicationName}':
        '${applicationName}でIPAをインストール',
    'Install an IPA with ${applicationName}':
        '${applicationName}でIPAをインストール',
    'Launch App': 'アプリを起動',
    'Launch URL': '起動URL',
    'This action directly launches an app in normal mode in '
    'LiveContainer. To get the launch URL, open LiveContainer, hold '
    'the app, tap "Add to Home Screen" -> "Copy Launch URL"':
        'このアクションは、AppNextで通常モードのアプリを直接起動します。'
        '起動URLを取得するには、AppNextを開いてアプリを長押しし、'
        '「ホーム画面に追加」→「起動URLをコピー」をタップしてください。',
    'Page Navigation Intent': 'ページ移動',
    'Choose which app to display.': '表示するアプリを選択してください。',
    'Direction': '方向',
    'Widget ID update Intent': 'ウィジェットIDを更新',
    'Provide a numeric ID to identify the widget':
        'ウィジェットを識別する数値IDを指定してください',
    'Installed App': 'インストール済みアプリ',
    'Enable JIT': 'JITを有効化',
    'Enable JIT for ${app}': '${app}のJITを有効化',
    'Enables JIT compilation for an installed app using StikDebug.':
        'StikDebugを使って、インストール済みアプリのJITを有効化します。',
    'The app to enable JIT for': 'JITを有効化するアプリ',
    'Kill Process': 'プロセスを終了',
    'Kill ${process}': '${process}を終了',
    'Terminates a running process on the device using StikDebug.':
        'StikDebugを使って、端末で実行中のプロセスを終了します。',
    'The process to terminate': '終了するプロセス',
    'Process': 'プロセス',
    'Process ID': 'プロセスID',
    'A specific PID to kill instead of selecting a process':
        'プロセスを選択する代わりに指定するPID',
    'Running Process': '実行中のプロセス',
    '${int} apps': '${int}個のアプリ',
    '${int} processes': '${int}個のプロセス',
}
for _phrase, _ja in (
        ('Enable JIT for ${app} with ${applicationName}',
         '${applicationName}で${app}のJITを有効化'),
        ('Enable JIT for ${app} using ${applicationName}',
         '${applicationName}で${app}のJITを有効化'),
        ('Enable JIT for ${app} in ${applicationName}',
         '${applicationName}で${app}のJITを有効化'),
        ('${applicationName} enable JIT for ${app}',
         '${applicationName}で${app}のJITを有効化'),
        ('${applicationName} enable JIT', '${applicationName}でJITを有効化'),
        ('Use ${applicationName} to enable JIT for ${app}',
         '${applicationName}で${app}のJITを有効化'),
        ('Use ${applicationName} to enable JIT',
         '${applicationName}でJITを有効化'),
        ('Kill ${process} with ${applicationName}',
         '${applicationName}で${process}を終了'),
        ('Kill ${process} using ${applicationName}',
         '${applicationName}で${process}を終了'),
        ('Kill ${process} in ${applicationName}',
         '${applicationName}で${process}を終了'),
        ('${applicationName} kill ${process}',
         '${applicationName}で${process}を終了'),
        ('${applicationName} kill process',
         '${applicationName}でプロセスを終了'),
        ('Use ${applicationName} to kill ${process}',
         '${applicationName}で${process}を終了'),
        ('Use ${applicationName} to stop ${process}',
         '${applicationName}で${process}を停止')):
    INTENT_JA[_phrase] = _ja


def _intent_ja_walk(obj, counter):
    if isinstance(obj, dict):
        return {k: _intent_ja_walk(v, counter) for k, v in obj.items()}
    if isinstance(obj, list):
        return [_intent_ja_walk(v, counter) for v in obj]
    if isinstance(obj, str) and obj in INTENT_JA:
        counter[0] += 1
        return INTENT_JA[obj]
    return obj


def step_intents_ja(app):
    """Rewrite Shortcuts/Siri display strings in every bundled
    intentdefinition + Metadata.appintents copy to Japanese.
    Identifiers/type names are not in INTENT_JA, so they survive."""
    import json as _json
    total = 0
    seen = set()
    for dirpath, _dirs, files in os.walk(app):
        for fn in files:
            path = os.path.join(dirpath, fn)
            if fn.endswith('.intentdefinition'):
                with open(path, 'rb') as f:
                    data = plistlib.load(f)
                counter = [0]
                new = _intent_ja_walk(data, counter)
                if counter[0]:
                    with open(path, 'wb') as f:
                        plistlib.dump(new, f, fmt=plistlib.FMT_XML)
                    total += counter[0]
                    seen.add(fn)
            elif fn == 'extract.actionsdata':
                raw = open(path, 'rb').read()
                try:
                    data = _json.loads(raw)
                except Exception:
                    continue
                counter = [0]
                new = _intent_ja_walk(data, counter)
                if counter[0]:
                    open(path, 'wb').write(_json.dumps(
                        new, ensure_ascii=False,
                        separators=(',', ':')).encode('utf-8'))
                    total += counter[0]
                    seen.add('extract.actionsdata')
    # Guest bundles carry their own CodeResources; rewriting their
    # intent files invalidates it, so regenerate after the rewrite.
    for rel, label in (('Frameworks/SideStoreApp.framework', 'store'),
                       ('Frameworks/StikDebugApp.framework', 'StikDebug'),
                       ('PlugIns/LiveWidgetExtension.appex', 'widget')):
        guest = os.path.join(app, rel)
        if os.path.isdir(guest):
            regenerate_cr_generic(guest, label + ' framework')
    if total < 40 or 'extract.actionsdata' not in seen:
        fail(f'intent Japanese rewrite count suspiciously low: '
             f'{total} in {sorted(seen)} (upstream drift?)')
    log(f'  intents: {total} Shortcuts display strings -> Japanese '
        f'(brand names replaced with AppNext/AppNextStore)')


def step_stikdebug(app, stikdebug_app, assets, dylibify, ldid, lcappinfo):
    dst = os.path.join(app, 'Frameworks', 'StikDebugApp.framework')
    dylibify_convert(stikdebug_app, dst, dylibify, ldid, 'StikDebug')
    plugins = os.path.join(dst, 'PlugIns')
    if os.path.isdir(plugins):
        shutil.rmtree(plugins)
    if lcappinfo and os.path.exists(lcappinfo):
        shutil.copyfile(lcappinfo, os.path.join(dst, 'LCAppInfo.plist'))
    # Japanese localization (user instruction 2026-12-13:
    # 「せっかくだしStikDebug日本語に。」). StikDebug ships en +
    # zh-Hans Localizable.strings (333 keys); install a full ja
    # table covering every en key, plus ja InfoPlist.strings for
    # the usage descriptions. Hardcoded log/error strings inside
    # the binary are not in the table and stay as-is.
    ja_dir = os.path.join(dst, 'ja.lproj')
    os.makedirs(ja_dir, exist_ok=True)
    shutil.copyfile(os.path.join(assets, 'ja',
                                 'stikdebug-Localizable.strings'),
                    os.path.join(ja_dir, 'Localizable.strings'))
    with open(os.path.join(ja_dir, 'InfoPlist.strings'), 'w',
              encoding='utf-8') as f:
        f.write('/* StikDebug - Japanese InfoPlist (AppNext) */\n\n')
        f.write('"NSLocalNetworkUsageDescription" = "StikDebugは、'
                'デバイスライブラリに追加した対象へ接続するため、'
                'ローカルネットワーク上のデバイスへのアクセスを'
                '必要とします。";\n')
        f.write('"NSLocationAlwaysAndWhenInUseUsageDescription" = '
                '"StikDebugは、バックグラウンドで動作を続けJIT接続を'
                '維持するために位置情報を使用します。";\n')
        f.write('"NSLocationWhenInUseUsageDescription" = '
                '"StikDebugは、バックグラウンドで動作を続けJIT接続を'
                '維持するために位置情報を使用します。";\n')
    info_p = os.path.join(dst, 'Info.plist')
    info = load_plist(info_p)
    info['NSLocalNetworkUsageDescription'] = (
        'StikDebugは、デバイスライブラリに追加した対象へ接続する'
        'ため、ローカルネットワーク上のデバイスへのアクセスを'
        '必要とします。')
    info['NSLocationAlwaysAndWhenInUseUsageDescription'] = (
        'StikDebugは、バックグラウンドで動作を続けJIT接続を維持'
        'するために位置情報を使用します。')
    info['NSLocationWhenInUseUsageDescription'] = (
        'StikDebugは、バックグラウンドで動作を続けJIT接続を維持'
        'するために位置情報を使用します。')
    save_plist(info, info_p)
    log('  StikDebug ja.lproj: Localizable + InfoPlist installed')
    n = 0
    for dirpath, _d, files in os.walk(dst):
        for fn in files:
            if fn.endswith(('.strings', '.stringsdict')):
                p = os.path.join(dirpath, fn)
                try:
                    d = load_plist(p)
                except Exception:
                    continue
                if isinstance(d, dict):
                    new = {k: walk_strings(v, rebrand)
                           for k, v in d.items()}
                    if new != d:
                        save_plist(new, p)
                        n += 1
    regenerate_cr_generic(dst, 'StikDebug framework')
    log(f'  StikDebug bundled (host references rebranded in {n} files)')


# ------------------------------------------------------- Mach-O dep audit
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


def assert_host_deps_resolvable(app):
    """Every @rpath dependency of a host-side binary must resolve
    inside the app bundle. Regression (1.2.3/1.2.4 launch crash):
    LiveContainerSwiftUI linked @rpath/OpenSSL.framework/OpenSSL
    (RemotePairingKit product, via hostsign) but the framework was
    only present nested inside SideStoreApp.framework, outside every
    rpath of the host UI framework, so dyld aborted at launch with
    'Library not loaded'. Guest bundles (SideStoreApp, StikDebug,
    widget) resolve against their own container and are excluded.
    """
    binaries = [os.path.join(app, 'LiveContainer')]
    fw_dir = os.path.join(app, 'Frameworks')
    for name in sorted(os.listdir(fw_dir)):
        full = os.path.join(fw_dir, name)
        if name.endswith('.dylib'):
            binaries.append(full)
        elif name.endswith('.framework') and \
                name not in ('SideStoreApp.framework',
                             'StikDebugApp.framework'):
            info_p = os.path.join(full, 'Info.plist')
            if os.path.exists(info_p):
                exe = load_plist(info_p).get('CFBundleExecutable')
                if exe:
                    binaries.append(os.path.join(full, exe))
    plugins = os.path.join(app, 'PlugIns')
    if os.path.isdir(plugins):
        for name in sorted(os.listdir(plugins)):
            if not name.endswith('.appex') or \
                    name == 'LiveWidgetExtension.appex':
                continue
            info_p = os.path.join(plugins, name, 'Info.plist')
            if os.path.exists(info_p):
                exe = load_plist(info_p).get('CFBundleExecutable')
                if exe:
                    binaries.append(os.path.join(plugins, name, exe))
    missing = []
    for binary in binaries:
        if not os.path.isfile(binary):
            continue
        deps, rpaths = macho_deps_rpaths(open(binary, 'rb').read())
        for dep in deps:
            if not dep.startswith('@rpath/'):
                continue
            rel = dep[len('@rpath/'):]
            if rel.startswith('libswift') and '/usr/lib/swift' in rpaths:
                continue  # system Swift runtime
            found = False
            for rpath in rpaths:
                # @executable_path is the app dir for host binaries
                # but the appex dir in appex rpaths; try both.
                for exec_base in (app, os.path.dirname(binary)):
                    cand = rpath.replace('@executable_path', exec_base)
                    cand = cand.replace('@loader_path',
                                        os.path.dirname(binary))
                    if os.path.isfile(os.path.normpath(
                            os.path.join(cand, rel))):
                        found = True
                        break
                if found:
                    break
            if not found:
                missing.append(
                    f'{os.path.relpath(binary, app)} -> {dep} '
                    f'(rpaths={rpaths})')
    if missing:
        fail('unresolvable @rpath dependencies (dyld would abort at '
             'launch): ' + '; '.join(missing))
    log(f'  dep audit: @rpath deps of {len(binaries)} host binaries '
        'all resolve inside the bundle')


def step_openssl(app, ldid):
    """Embed OpenSSL.framework at the host Frameworks/ level.

    LiveContainerSwiftUI links @rpath/OpenSSL.framework/OpenSSL
    (hostsign: AltSign/minimuxer via RemotePairingKit). SwiftPM does
    not embed that dynamic product into the app when it is linked
    from a framework target, and the only copy in the bundle was the
    one nested inside SideStoreApp.framework -- outside the host
    framework's rpaths -- so 1.2.3/1.2.4 crashed at launch with
    'Library not loaded: @rpath/OpenSSL.framework/OpenSSL'. Copy the
    store's bundled OpenSSL to Frameworks/ and ad-hoc sign it.
    The dep audit below fails the build if the host UI imports a
    symbol the bundled OpenSSL does not provide.
    """
    dst = os.path.join(app, 'Frameworks', 'OpenSSL.framework')
    if os.path.isdir(dst):
        log('  OpenSSL.framework already embedded at host level')
        return
    src = os.path.join(app, 'Frameworks', 'SideStoreApp.framework',
                       'Frameworks', 'OpenSSL.framework')
    if not os.path.isdir(src):
        fail(f'bundled OpenSSL.framework not found at {src}')
    shutil.copytree(src, dst, symlinks=True)
    exe = os.path.join(dst, 'OpenSSL')
    os.chmod(exe, 0o755)
    subprocess.run([ldid, '-S', exe], check=True)
    regenerate_cr_generic(dst, 'OpenSSL framework')
    log('  OpenSSL.framework embedded at host Frameworks/ level '
        '(copied from store bundle, ad-hoc signed)')


def step_jit_framework(app):
    """Built-in StikJIT: StikJIT.framework must be embedded at the
    host Frameworks/ level (transform.py wires the Embed phase;
    LiveProcess weak-links it and resolves it through
    @executable_path/../../Frameworks). The host binary itself must
    not link it, and LiveProcess must. Fail packaging rather than
    ship a one-tap JIT button whose helper cannot load."""
    fw = os.path.join(app, 'Frameworks', 'StikJIT.framework')
    for rel in ('StikJIT', 'Info.plist', 'universal.js', 'legacy.js'):
        if not os.path.isfile(os.path.join(fw, rel)):
            fail(f'StikJIT.framework missing {rel} '
                 '(transform embed phase drift?)')
    info = load_plist(os.path.join(fw, 'Info.plist'))
    if info.get('CFBundleIdentifier') != 'com.stik.StikJIT':
        fail(f"StikJIT bundle ID drifted: "
             f"{info.get('CFBundleIdentifier')}")
    host_deps, _ = macho_deps_rpaths(
        open(os.path.join(app, 'LiveContainer'), 'rb').read())
    if any('StikJIT' in d for d in host_deps):
        fail('host binary links StikJIT; only LiveProcess may')
    lp = os.path.join(app, 'PlugIns', 'LiveProcess.appex',
                      'LiveProcess')
    lp_deps, _ = macho_deps_rpaths(open(lp, 'rb').read())
    if not any(d == '@rpath/StikJIT.framework/StikJIT'
               for d in lp_deps):
        fail(f'LiveProcess does not link StikJIT (deps={lp_deps})')
    log(f"  StikJIT.framework embedded "
        f"(v{info.get('CFBundleShortVersionString')}, "
        f"weak-linked from LiveProcess only)")


def step_sign_host(app, ldid, work):
    exe = os.path.join(app, 'LiveContainer')
    ent = os.path.join(work, 'host-ent.xml')
    out = subprocess.run([ldid, '-e', exe], capture_output=True, text=True)
    if out.returncode != 0 or not out.stdout.strip():
        # The host must keep its entitlements (get-task-allow for
        # built-in JIT, app groups, keychain groups). Signing
        # without them ships an app that can never enable JIT, so
        # fail packaging instead of silently dropping them.
        fail('host executable has no entitlements to keep '
             '(archive entitlements drift?)')
    try:
        entitlements = plistlib.loads(out.stdout.encode())
    except Exception as exc:
        fail(f'host entitlements unparseable: {exc}')
    if entitlements.get('get-task-allow') is not True:
        fail('host entitlements lack get-task-allow=true '
             f'(keys={sorted(entitlements)})')
    open(ent, 'w').write(out.stdout)
    subprocess.run([ldid, f'-S{ent}', exe], check=True)
    log('  host executable ldid ad-hoc re-signed '
        '(entitlements kept, get-task-allow=true)')


def step_zip(build_root, out_path):
    if os.path.exists(out_path):
        os.remove(out_path)
    with zipfile.ZipFile(out_path, 'w', zipfile.ZIP_DEFLATED,
                         compresslevel=9) as z:
        for dirpath, _d, filenames in os.walk(build_root):
            for fn in filenames:
                full = os.path.join(dirpath, fn)
                rel = os.path.relpath(full, build_root)
                zi = zipfile.ZipInfo(rel)
                zi.external_attr = (os.stat(full).st_mode & 0xFFFF) << 16
                zi.compress_type = zipfile.ZIP_DEFLATED
                z.writestr(zi, open(full, 'rb').read())
    size = os.path.getsize(out_path)
    log(f'IPA written: {out_path} ({size} bytes)')
    return size


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--host-app', required=True)
    ap.add_argument('--sidestore-app', required=True)
    ap.add_argument('--stikdebug-app', required=True)
    ap.add_argument('--dylibify', required=True)
    ap.add_argument('--ldid', default='ldid')
    ap.add_argument('--assets', required=True)
    ap.add_argument('--lcappinfo', default=None)
    ap.add_argument('--widget-ent', default=None)
    ap.add_argument('--version', required=True)
    ap.add_argument('--work', required=True)
    ap.add_argument('--out', required=True)
    args = ap.parse_args()

    build_root = os.path.join(args.work, 'build')
    if os.path.exists(build_root):
        shutil.rmtree(build_root)
    os.makedirs(os.path.join(build_root, 'Payload'))
    app = os.path.join(build_root, 'Payload', 'LiveContainer.app')
    shutil.copytree(args.host_app, app, symlinks=True)
    # The archive may already contain a store slot; replace it wholesale.
    for stale in ('Frameworks/SideStoreApp.framework',
                  'Frameworks/StikDebugApp.framework'):
        p = os.path.join(app, stale)
        if os.path.exists(p):
            shutil.rmtree(p)

    step_host(app, args.version, args.assets)
    step_store(app, args.sidestore_app, args.assets, args.dylibify,
               args.ldid, args.lcappinfo)
    step_widget_and_intents(app, args.sidestore_app, args.ldid,
                            args.widget_ent)
    step_stikdebug(app, args.stikdebug_app, args.assets, args.dylibify,
                   args.ldid, args.lcappinfo)
    step_intents_ja(app)
    step_openssl(app, args.ldid)
    step_jit_framework(app)
    assert_host_deps_resolvable(app)
    step_sign_host(app, args.ldid, args.work)
    regenerate_host_cr(app)
    step_zip(build_root, args.out)
    log('PACKAGE OK')


if __name__ == '__main__':
    main()
