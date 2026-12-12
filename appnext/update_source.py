#!/usr/bin/env python3
"""Update source/apps.json after an AppNext release: AppNext entry
(version/size/URL/date/history), developerName = AppNext Team, a
matching store-self entry (bundle com.SideStore.SideStore, name
SideStore) so the builtin store's My Apps row matches the bundled
SideStore Beta, and a
Japanese news item. Other apps are left untouched."""
import argparse
import datetime
import json

ICON = 'https://raw.githubusercontent.com/d51youkun/AppNext/main/source/icon.png'


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--source', required=True)
    ap.add_argument('--version', required=True)
    ap.add_argument('--size', required=True, type=int)
    ap.add_argument('--url', required=True)
    ap.add_argument('--upstream', required=True, help='upstream short sha')
    ap.add_argument('--store-version', required=True)
    args = ap.parse_args()

    data = json.load(open(args.source, encoding='utf-8'))
    now = datetime.datetime.now(datetime.timezone.utc)
    iso = now.strftime('%Y-%m-%dT%H:%M:%SZ')
    desc = (f'AppNext {args.version}：上流 LiveContainer '
            f'({args.upstream}) に追随した自動ビルドです。内蔵ストアは '
            f'SideStore Beta（{args.store_version}、名前は SideStore のまま、'
            'デフォルト色は青、日本語表示）。Apple ID ログインは '
            'SideStore の仕組みで行い、抽出された証明書は JITレス配置と'
            '本体側の署名・リフレッシュに自動で使われます。'
            'StikDebug 同梱。')

    apps = data.setdefault('apps', [])
    host = next((a for a in apps
                 if a.get('bundleIdentifier') == 'com.kdt.livecontainer'),
                None)
    if host is None:
        raise SystemExit('AppNext entry not found in source')
    host.update({
        'name': 'AppNext',
        'developerName': 'AppNext Team',
        'version': args.version,
        'versionDate': iso,
        'versionDescription': desc,
        'downloadURL': args.url,
        'iconURL': ICON,
        'tintColor': '#007AFF',
        'size': args.size,
    })
    versions = [v for v in host.get('versions', [])
                if v.get('version') != args.version]
    versions.insert(0, {
        'version': args.version,
        'date': iso,
        'localizedDescription': desc,
        'downloadURL': args.url,
        'size': args.size,
        'buildVersion': args.version,
    })
    host['versions'] = versions[:10]

    # Drop the AltStore-era store-self entry.
    apps[:] = [a for a in apps
               if a.get('bundleIdentifier') != 'com.rileytestut.AltStore']
    # Store-self entry: same version as the bundled SideStore Beta
    # so no update is offered for it; the name stays SideStore.
    store = next((a for a in apps if a.get('bundleIdentifier')
                  == 'com.SideStore.SideStore'), None)
    entry = {
        'name': 'SideStore',
        'bundleIdentifier': 'com.SideStore.SideStore',
        'developerName': 'SideStore Team',
        'subtitle': 'AppNext 内蔵 SideStore',
        'localizedDescription': 'AppNext に内蔵された SideStore（Beta）です。'
                                'Apple ID ログインと証明書の抽出はここで行います。'
                                'アップデートは AppNext 本体側で行います。',
        'version': args.store_version,
        'versionDate': iso,
        'versionDescription': desc,
        'downloadURL': args.url,
        'iconURL': ICON,
        'tintColor': '#007AFF',
        'size': args.size,
        'versions': [{
            'version': args.store_version,
            'date': iso,
            'localizedDescription': desc,
            'downloadURL': args.url,
            'size': args.size,
            'buildVersion': args.store_version,
        }],
    }
    if store is None:
        apps.insert(1, entry)
    else:
        store.update(entry)

    news = data.setdefault('news', [])
    news = [n for n in news
            if n.get('identifier') != f'appnext-{args.version}']
    news.insert(0, {
        'title': f'AppNext {args.version}',
        'identifier': f'appnext-{args.version}',
        'caption': desc,
        'date': iso,
        'tintColor': '#007AFF',
        'imageURL': ICON,
        'appID': 'com.kdt.livecontainer',
        'url': f'https://github.com/d51youkun/AppNext/releases/tag/'
               f'appnext-{args.version}',
        'notify': True,
    })
    data['news'] = news[:20]

    with open(args.source, 'w', encoding='utf-8') as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write('\n')
    print(f'source updated: AppNext {args.version} ({args.size} bytes)')


if __name__ == '__main__':
    main()
