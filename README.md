# AppNext

AppNext は、iOS アプリを実際にインストールせずに実行できるアプリコンテナです。
LiveContainer と SideStore を土台に、日本語化、デフォルトテーマの青色化、表示名・可視表記の AppNext への統一、新しいアイコン、JIT デバッガ（StikDebug）の同梱を行っています。
Apple ID ログインなどの仕組みや、バンドルIDをはじめとする AppID は公式のまま変更していません。

## ダウンロード

- 最新の IPA は [Releases](https://github.com/d51youkun/AppNext/releases) から取得できます。
- E-Sign 用ソース: `https://github.com/d51youkun/AppNext/releases/download/nightly/apps_esign.json`
- 内蔵ストア用ソース（AppNext ソース）: `https://raw.githubusercontent.com/d51youkun/AppNext/main/source/apps.json`

## このリポジトリについて

このリポジトリはフォークではありません。LiveContainer の上流ソース（コミット `5e25b29094b47cce3112de078d5cf63ac363bb8d`）をアーカイブとして取得し、独立したリポジトリとして収録したものです。
ソースコードのライセンスは上流プロジェクトのものに従います。
