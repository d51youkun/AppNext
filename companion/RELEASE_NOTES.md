# AppNext Loader 0.1.0

AltServer / iLoader のような macOS 用コンパニオンアプリの初版です。

## できること

- Apple ID ログイン（2要素認証対応、anisette 既定 https://ani.sidestore.io）
- 証明書の一覧・取り出し（.p12 書き出し）・取り消し
- IPA の署名・インストール（USB 基本、ペアリング済みなら Wi-Fi も）
- AppNext 最新版のワンクリックインストール（ペアリングファイル配置込み）
- ライブラリからのリフレッシュ（再署名＋再インストール）
- ペアリングファイルの生成・書き出し・配置（AppNext / LiveContainer / SideStore / StikDebug / Feather）
- 外部証明書（E-Sign 式 .zip / .p12＋.mobileprovision）での署名・インストール

## 使い方

1. zip を展開し、AppNext Loader.app を起動（初回は右クリック→「開く」）
2. iPad を USB 接続して「信頼」を押す
3. Apple ID にログインして、IPA または AppNext 最新版をインストール

universal バイナリ（Apple Silicon / Intel 両対応）、ad-hoc 署名です。
実機（Mac / iPad）での動作確認はまだのため、不具合があればログを送ってください。
