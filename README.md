# AppNext

AppNext は、iOS アプリを実際にインストールせずに実行できるアプリコンテナです。
本体の日本語化・表示名 AppNext・新しいアイコン・デフォルト色の青色化、JIT デバッガ（StikDebug）の同梱を行っています。ショートカットも日本語表示です。

内蔵ストアは AppNextStore です。デフォルト色は青、表示は日本語です。
Apple ID ログインは AppNextStore の仕組みで行い、ログインで抽出された証明書は JIT レス配置先と本体側「署名・インストール」（リフレッシュ／新規インストール／証明書インポート／ペアリングファイル配置・取り出し）の署名に自動で使われます。
本体側に既存の証明書がある場合は AppNextStore 側へ引き継がれるため、ログインで証明書を作り直す必要はありません。AppNext 側では証明書を失効しません。
バンドルID・アプリグループID・既存URLスキームは変更していません。

公式Web: https://appnext.by-youhei.workers.dev/

## ダウンロード

- 最新の IPA は [Releases](https://github.com/d51youkun/AppNext/releases) から取得できます。
- 内蔵ストア用ソース（AppNextStore）: `https://raw.githubusercontent.com/d51youkun/AppNext/main/source/apps.json`
- 洋平のアプリソース: `https://appnext-mods-source.by-youhei.workers.dev/apps.json`

## 開発者

夏村洋平
