#!/usr/bin/env python3
"""Update source/apps.json after an AppNext release: AppNext entry
(version/size/URL/date/history), developerName = AppNext Team, a
matching store-self entry (bundle com.rileytestut.AltStore) so the
builtin store's My Apps row shows the AppNext icon and
"AppNext Team" instead of the upstream AltStore metadata, and a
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
    ap.add_argument('--store-version', default='2.3.3')
    args = ap.parse_args()

    data = json.load(open(args.source, encoding='utf-8'))
    now = datetime.datetime.now(datetime.timezone.utc)
    iso = now.strftime('%Y-%m-%dT%H:%M:%SZ')
    desc = (f'AppNext {args.version}：上流 LiveContainer '
            f'({args.upstream}) に追随した自動ビルドです。内蔵ストアは '
            'AltStore（色とUIは元のまま、ログインは AltStore 方式）、'
            '日本語化・表示名とアイコンは AppNext、既定ソースは '
            'AppNext ソースのみ、StikDebug 同梱。')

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

    # Store-self entry: same version as the bundled AltStore so no
    # update is offered for it, but icon/developer read as AppNext.
    store = next((a for a in apps if a.get('bundleIdentifier')
                  == 'com.rileytestut.AltStore'), None)
    entry = {
        'name': 'AppNext',
        'bundleIdentifier': 'com.rileytestut.AltStore',
        'developerName': 'AppNext Team',
        'subtitle': 'AppNext 内蔵ストア',
        'localizedDescription': 'AppNext に内蔵されたストアです。'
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
