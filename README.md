# AppNext

AppNext は、iOS アプリを実際にインストールせずに実行できるアプリコンテナです。
LiveContainer を土台に、本体の日本語化・表示名 AppNext・新しいアイコン・デフォルト色の青色化、JIT デバッガ（StikDebug）の同梱を行っています。

内蔵ストアは SideStore（Beta 内蔵版）です。名前は SideStore のまま、デフォルト色は青、表示は日本語です。
Apple ID ログインは SideStore の仕組みで行い、ログインで抽出された証明書は JIT レス配置先と本体側「AppNextストア」（リフレッシュ／新規インストール／証明書インポート／ペアリングファイル配置・取り出し）の署名に自動で使われます。
本体側に既存の証明書がある場合は SideStore 側へ引き継がれるため、ログインで証明書を作り直す必要はありません。AppNext 側では証明書を失効しません。
バンドルID・アプリグループID・既存URLスキームは公式のまま変更していません。

## ダウンロード

- 最新の IPA は [Releases](https://github.com/d51youkun/AppNext/releases) から取得できます。
- E-Sign 用ソース: `https://github.com/d51youkun/AppNext/releases/download/nightly/apps_esign.json`
- 内蔵ストア用ソース（AppNext ソース）: `https://raw.githubusercontent.com/d51youkun/AppNext/main/source/apps.json`

## このリポジトリについて

このリポジトリはフォークではありません。LiveContainer の上流ソース（コミット `5e25b29094b47cce3112de078d5cf63ac363bb8d`）をアーカイブとして取得し、独立したリポジトリとして収録したものです。
ソースコードのライセンスは上流プロジェクトのものに従います。
