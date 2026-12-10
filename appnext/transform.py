#!/usr/bin/env python3
"""Apply the AppNext modifications to a pristine upstream LiveContainer
source tree. Every replacement is count-asserted: if upstream changes
under us, this fails loudly and the workflow publishes nothing.

Modifications:
  - appnext/patches/appnext-lc.patch: AppNext2/3 container names,
    JIT/data-management wording, app-group spoofing (patch 0018:
    group.com.rileytestut.AltStore, emulated group container, pairing
    keychain seeding, prefersRemoteAltServer), default source =
    AppNext source only (redirect hook), display-string rebrand
    hook, Discover-tab compositional-layout NaN-inset sanitize hook.
    The store's colors/UI are intentionally left stock.
  - appnext/patches/appnext-cert.patch: certificate import/export
    for the builtin AltStore via the Documents 証明書 folder
    (.zip package / .p12 / .mobileprovision, password .txt), writing
    AltStore's keychain signing-certificate slots directly; export
    mirrors to 証明書/Exported/. No document picker involved.
  - Localizable.xcstrings: brand rebrand of every localized value
    (URLs protected) + Japanese fill for keys upstream has not
    translated yet.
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
    tmp = tmp.replace('LiveContainers', NEW_NAME)
    tmp = tmp.replace('LiveContainer', NEW_NAME)
    tmp = tmp.replace('SideStore', NEW_NAME)
    tmp = tmp.replace('AltStore', NEW_NAME)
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


def step_patch(tree, patch_path, cert_patch_path):
    log('applying appnext-lc.patch')
    r = subprocess.run(['git', '-C', tree, 'apply', '--whitespace=nowarn',
                        os.path.abspath(patch_path)],
                       capture_output=True, text=True)
    if r.returncode != 0:
        fail(f'git apply failed (upstream drift?):\n{r.stderr}')
    log('applying appnext-cert.patch')
    r = subprocess.run(['git', '-C', tree, 'apply', '--whitespace=nowarn',
                        os.path.abspath(cert_patch_path)],
                       capture_output=True, text=True)
    if r.returncode != 0:
        fail(f'cert patch git apply failed (upstream drift?):\n{r.stderr}')
    hooks = open(os.path.join(tree, 'SideStoreSupport',
                              'SideStoreHooks.m'), encoding='utf-8').read()
    for needle in ('group.com.rileytestut.AltStore',
                   'devicePairingFile', 'prefersRemoteAltServer',
                   'AppNextSourceRedirectProtocol',
                   'SSSanitizedContentInsets',
                   'SSInstallCertificateImport',
                   'SSCertificateImportScan',
                   'signingCertificate',
                   'raw.githubusercontent.com/d51youkun/AppNext'):
        if needle not in hooks:
            fail(f'SideStoreHooks.m missing {needle!r} after patch')
    if 'hook_colorNamed' in hooks:
        fail('store color hook present; store UI must stay stock')
    log('  patch applied; hooks verified, no store color hook')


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
    replace_in_file(p, [
        ('<string>LiveContainer</string>', f'<string>{NEW_NAME}</string>',
         None),
    ], 'host Info.plist')
    root = os.path.join(tree, 'Resources', 'Settings.bundle', 'Root.plist')
    if os.path.exists(root):
        text = open(root, encoding='utf-8').read()
        new = text.replace('Open SideStore', f'Open {NEW_NAME}')
        new = new.replace('LiveContainer', NEW_NAME)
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


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--tree', required=True, help='upstream source tree')
    ap.add_argument('--assets', required=True, help='appnext/assets dir')
    ap.add_argument('--patch', required=True)
    ap.add_argument('--cert-patch', required=True)
    ap.add_argument('--version', required=True)
    args = ap.parse_args()
    step_patch(args.tree, args.patch, args.cert_patch)
    step_xcstrings(args.tree)
    step_infoplist_strings(args.tree)
    step_host_plist_and_settings(args.tree)
    step_accent_and_icons(args.tree, args.assets)
    step_version(args.tree, args.version)
    log('TRANSFORM OK')


if __name__ == '__main__':
    main()
