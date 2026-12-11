#!/usr/bin/env python3
"""Package AppNext: transformed LiveContainer host (full source build)
+ builtin AltStore + StikDebug.

The builtin store is the official AltStore converted to
SideStoreApp.framework (dylibify), with Japanese localization assets,
display name AppNext and the AppNext icon. Its colors and UI are
intentionally left stock (no Assets.car color patches, no named-color
hook). Login is AltStore's own; the default source is the AppNext
source only (redirect hook in SideStoreSupport). Bundle IDs, group
IDs and existing URL schemes are unchanged.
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
APP_GROUP = 'group.com.rileytestut.AltStore'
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
    tmp = tmp.replace('LiveContainers', NEW_NAME)
    tmp = tmp.replace('LiveContainer', NEW_NAME)
    tmp = tmp.replace('SideStore', NEW_NAME)
    tmp = tmp.replace('AltStore', NEW_NAME)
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
    for type_name, uti in (('Signing Certificate', 'com.rsa.pkcs-12'),
                           ('Provisioning Profile',
                            'com.apple.mobileprovision'),
                           ('Certificate Package', 'public.zip-archive'),
                           ('iOS App', 'com.apple.itunes.ipa')):
        if uti not in declared:
            doc_types.append({'CFBundleTypeName': type_name,
                              'CFBundleTypeRole': 'Viewer',
                              'LSHandlerRank': 'Alternate',
                              'LSItemContentTypes': [uti]})
    imported = info.setdefault('UTImportedTypeDeclarations', [])
    imported_ids = {d.get('UTTypeIdentifier') for d in imported}
    for uti, ext, desc in (
            ('com.rsa.pkcs-12', 'p12', 'Signing Certificate'),
            ('com.apple.mobileprovision', 'mobileprovision',
             'Provisioning Profile')):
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
    for scheme, name in (('altstore', 'AppNext General'),
                         ('altstore-classic', 'AppNext Classic')):
        if scheme not in schemes:
            info.setdefault('CFBundleURLTypes', []).append(
                {'CFBundleTypeRole': 'Editor', 'CFBundleURLName': name,
                 'CFBundleURLSchemes': [scheme]})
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
        'altstore schemes, file-based icons')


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


def _nib_transform(payload):
    if not payload or payload[0] == 0x07:
        return None
    try:
        s = payload.decode('utf-8')
    except Exception:
        return None
    if not all(ch.isprintable() or ch in '\n\t' for ch in s):
        return None
    if '_TtC' in s or '://' in s:
        return None
    if any(b in s for b in ('AltStore', 'SideStore', 'LiveContainer')):
        return rebrand(s).encode('utf-8')
    return None


def step_store(app, altstore_app, assets, dylibify, ldid, lcappinfo):
    ssfw = os.path.join(app, 'Frameworks', 'SideStoreApp.framework')
    info = dylibify_convert(altstore_app, ssfw, dylibify, ldid, 'store')
    if info.get('CFBundleIdentifier') != 'com.rileytestut.AltStore':
        fail(f"store bundle ID drifted: {info.get('CFBundleIdentifier')}")
    plugins = os.path.join(ssfw, 'PlugIns')
    if os.path.isdir(plugins):
        shutil.rmtree(plugins)
    if lcappinfo and os.path.exists(lcappinfo):
        shutil.copyfile(lcappinfo, os.path.join(ssfw, 'LCAppInfo.plist'))

    # Japanese localization assets (classic-ja), brand values -> AppNext.
    ja_map = [
        ('store-Localizable.strings', 'ja.lproj/Localizable.strings'),
        ('store-Main.strings', 'ja.lproj/Main.strings'),
        ('core-Localizable.strings',
         'Frameworks/AltStoreCore.framework/ja.lproj/Localizable.strings'),
    ]
    for src_name, rel in ja_map:
        dst = os.path.join(ssfw, rel)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copyfile(os.path.join(assets, 'ja', src_name), dst)
        n = rebrand_oldstyle_strings(dst)
        log(f'  store {rel}: ja installed, {n} brand values rebranded')

    p = os.path.join(ssfw, 'Info.plist')
    info = load_plist(p)
    info['CFBundleName'] = NEW_NAME
    info['CFBundleDisplayName'] = NEW_NAME
    info['NSLocalNetworkUsageDescription'] = (
        'AppNextは、AltServerを見つけて通信するためにローカルネットワークを'
        '使用します。')
    for key, files in (('CFBundleIcons', ['AppIcon60x60']),
                       ('CFBundleIcons~ipad',
                        ['AppIcon60x60', 'AppIcon76x76'])):
        icons = info.get(key, {})
        prim = icons.get('CFBundlePrimaryIcon', {})
        prim.pop('CFBundleIconName', None)
        prim['CFBundleIconFiles'] = files
        icons['CFBundlePrimaryIcon'] = prim
        info[key] = icons
    save_plist(info, p)
    for fn, px in (('AppIcon60x60@2x.png', 120),
                   ('AppIcon60x60@3x.png', 180),
                   ('AppIcon76x76@2x~ipad.png', 152)):
        shutil.copyfile(icon_src(assets, px), os.path.join(ssfw, fn))
    orig_icon = os.path.join(ssfw, 'Original60x60@2x.png')
    if os.path.exists(orig_icon):
        os.remove(orig_icon)
    alt_icons = os.path.join(ssfw, 'AltIcons.plist')
    if os.path.exists(alt_icons):
        d = load_plist(alt_icons)
        d = walk_strings(d, lambda s: rebrand(s) if s != 'Original' else s)
        save_plist(d, alt_icons)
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
    log(f'  store: name/icon AppNext, nib brand texts in {changed} files; '
        'colors/UI left stock')
    regenerate_cr_generic(ssfw, 'store framework')


def step_widget_and_intents(app, altstore_app, ldid, adhoc_ent):
    src = os.path.join(altstore_app, 'PlugIns', 'AltWidgetExtension.appex')
    dst = os.path.join(app, 'PlugIns', 'LiveWidgetExtension.appex')
    if os.path.isdir(src):
        if os.path.exists(dst):
            shutil.rmtree(dst)
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        shutil.copytree(src, dst, symlinks=True)
        p = os.path.join(dst, 'Info.plist')
        info = load_plist(p)
        info['CFBundleDisplayName'] = NEW_NAME
        info['CFBundleName'] = NEW_NAME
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
        log('  widget: AltStore widget as LiveWidgetExtension, AppNext')
    for fn in ('Intents.intentdefinition', 'ViewApp.intentdefinition'):
        src_f = os.path.join(altstore_app, fn)
        if os.path.exists(src_f):
            shutil.copyfile(src_f, os.path.join(app, fn))
    meta_src = os.path.join(altstore_app, 'Metadata.appintents')
    if os.path.isdir(meta_src):
        meta_dst = os.path.join(app, 'Metadata.appintents')
        if os.path.exists(meta_dst):
            shutil.rmtree(meta_dst)
        shutil.copytree(meta_src, meta_dst)
        # App-intent type names move to the support framework's module.
        actions = os.path.join(meta_dst, 'extract.actionsdata')
        if os.path.exists(actions):
            data = open(actions, 'rb').read()
            data = data.replace(
                b'8AltStore20RefreshAllAppsIntentV',
                b'16SideStoreSupport20RefreshAllAppsIntentV')
            data = data.replace(
                b'8AltStore26RefreshAllAppsWidgetIntentV',
                b'16SideStoreSupport26RefreshAllAppsWidgetIntentV')
            open(actions, 'wb').write(data)
    log('  intents: AltStore RefreshAll/ViewApp definitions installed')


def step_stikdebug(app, stikdebug_app, dylibify, ldid, lcappinfo):
    dst = os.path.join(app, 'Frameworks', 'StikDebugApp.framework')
    dylibify_convert(stikdebug_app, dst, dylibify, ldid, 'StikDebug')
    plugins = os.path.join(dst, 'PlugIns')
    if os.path.isdir(plugins):
        shutil.rmtree(plugins)
    if lcappinfo and os.path.exists(lcappinfo):
        shutil.copyfile(lcappinfo, os.path.join(dst, 'LCAppInfo.plist'))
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
    store's bundled OpenSSL (3.3.3; all 207 symbols the host UI
    imports are present) to Frameworks/ and ad-hoc sign it.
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


def step_sign_host(app, ldid, work):
    exe = os.path.join(app, 'LiveContainer')
    ent = os.path.join(work, 'host-ent.xml')
    out = subprocess.run([ldid, '-e', exe], capture_output=True, text=True)
    if out.returncode == 0 and out.stdout.strip():
        open(ent, 'w').write(out.stdout)
        subprocess.run([ldid, f'-S{ent}', exe], check=True)
        log('  host executable ldid ad-hoc re-signed (entitlements kept)')
    else:
        subprocess.run([ldid, '-S', exe], check=True)
        log('  host executable ldid ad-hoc re-signed (no entitlements)')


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
    ap.add_argument('--altstore-app', required=True)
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
    step_store(app, args.altstore_app, args.assets, args.dylibify,
               args.ldid, args.lcappinfo)
    step_widget_and_intents(app, args.altstore_app, args.ldid,
                            args.widget_ent)
    step_stikdebug(app, args.stikdebug_app, args.dylibify, args.ldid,
                   args.lcappinfo)
    step_openssl(app, args.ldid)
    assert_host_deps_resolvable(app)
    step_sign_host(app, args.ldid, args.work)
    regenerate_host_cr(app)
    step_zip(build_root, args.out)
    log('PACKAGE OK')


if __name__ == '__main__':
    main()
