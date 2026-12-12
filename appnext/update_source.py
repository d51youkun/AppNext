#!/usr/bin/env python3
"""Update source/apps.json after an AppNext release: AppNext entry
(version/size/URL/date/history), developerName = AppNext Team, the
source name AppNextStore, and a Japanese news item. The store-self
entry (com.SideStore.SideStore) is dropped per user direction
(「SideStoreいらん」); the AppNext entry stays. Other apps are left
untouched."""
import argparse
import datetime
import json

# Serve the icon through the Worker: the raw.githubusercontent.com
# URL did not load in the builtin store's My Apps (placeholder
# forever, 2026-12-12 device report); Worker-served PNGs do.
ICON = 'https://appnext-mods-source.by-youhei.workers.dev/icon/appnext.png'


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
    data['name'] = 'AppNextStore'
    data['iconURL'] = ICON
    now = datetime.datetime.now(datetime.timezone.utc)
    iso = now.strftime('%Y-%m-%dT%H:%M:%SZ')
    desc = (f'AppNext {args.version}：上流 LiveContainer '
            f'({args.upstream}) に追随した自動ビルドです。内蔵ストアは '
            f'AppNextStore（{args.store_version}、デフォルト色は青、'
            '日本語表示）。Apple ID ログインは '
            'AppNextStore の仕組みで行い、抽出された証明書は JITレス配置と'
            '本体側の署名・リフレッシュに自動で使われます。'
            'ログイン時の anisette 設定（リモートサーバー＋Client Info）は'
            '初回起動時に自動で整えます。StikDebug 同梱。')

    apps = data.setdefault('apps', [])
    host = next((a for a in apps
                 if a.get('bundleIdentifier') == 'com.kdt.livecontainer'),
                None)
    if host is None:
        raise SystemExit('AppNext entry not found in source')
    host.update({
        'name': 'AppNext',
        'developerName': '夏村洋平',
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

    # AppNextStore lists AppNext only (2026-12-12 user direction:
    # 「ソースは別で作って」「AppNext以外を全部入れる」). Everything
    # else (KernelPlus, Kernarium, mods) lives in the separate
    # 洋平のアプリソース served off-repo; store-self entries are
    # dropped as before.
    apps[:] = [a for a in apps
               if a.get('bundleIdentifier') == 'com.kdt.livecontainer']
    # featuredApps must not reference apps that moved to the other
    # source (stale KernelPlus/Kernarium IDs remained, 2026-12-12).
    data['featuredApps'] = ['com.kdt.livecontainer']
    data['subtitle'] = 'AppNextの配布ソース'
    data['description'] = (
        'AppNext（iOSアプリコンテナ）の配布ソースです。'
        'AppNext のアップデートはこのソース経由で配信します。'
        'その他のアプリは「洋平のアプリソース」で配布します。')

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
    data['news'] = news[:1]  # AppNext: news is latest single item only

    with open(args.source, 'w', encoding='utf-8') as f:
        json.dump(data, f, ensure_ascii=False, indent=2)
        f.write('\n')
    print(f'source updated: AppNext {args.version} ({args.size} bytes)')


if __name__ == '__main__':
    main()
