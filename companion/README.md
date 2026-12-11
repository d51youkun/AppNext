# AppNext Loader

AltServer / iLoader のような macOS 用コンパニオンアプリです。AppNext 本体のインストールや、iPad への IPA インストール・リフレッシュを Mac から行えます。

## できること

- **Apple ID ログイン**（2要素認証対応、anisette 既定 `https://ani.sidestore.io`、変更可）
- **証明書の管理**：一覧表示、取り出し（.p12 書き出し、無ければ新規作成）、取り消し。上限到達時は取り消す証明書を選べます
- **IPA インストール**：Apple ID 署名で接続した iPad（USB 基本、ペアリング済みなら Wi-Fi も）へインストール
- **AppNext 最新版のワンクリックインストール**：AppNext ソースから最新版を取得して署名・インストールし、ペアリングファイルも配置
- **リフレッシュ**：インストールした IPA をライブラリに控え、再署名＋再インストール
- **ペアリングファイル**：生成・書き出し、AppNext / LiveContainer / SideStore / StikDebug / Feather への配置
- **外部証明書（E-Sign 式）**：.zip パッケージ、または .p12＋.mobileprovision（パスワード txt 同梱可）で、Apple ID ログインなしに署名・インストール。リフレッシュ用にパッケージをこの Mac へ保存します

## 使い方

1. iPad を USB 接続し、iPad 側で「信頼」を押す
2. 「ログイン／証明書」タブで Apple ID にログイン（2要素認証コード入力あり）
3. 「インストール」タブで IPA を選んで「署名してインストール」、または「AppNext最新版をインストール」
4. 期限が近づいたら「ライブラリ／リフレッシュ」タブでリフレッシュ

初回起動時に macOS の Gatekeeper 警告が出る場合は、アプリを右クリック→「開く」で起動してください（ad-hoc 署名のため）。

## データの保存場所

- Apple ID パスワード：任意で macOS キーチェーン（保存しない選択も可）
- 証明書の秘密鍵・アカウント情報：キーチェーン（isideload の keyring storage）
- ライブラリ IPA・外部証明書パッケージ・ペアリングキャッシュ：`~/Library/Application Support/AppNextLoader/`

## ビルド

GitHub Actions（`.github/workflows/build-companion.yml`）で universal（arm64 + x86_64）ビルドし、`companion-v<版>` タグの Release に `.app` の zip を添付します。ローカルでは `cargo build --release`。

## ライセンスと出典

本アプリ自体は MIT License です。以下のオープンソースを利用しています。

- [isideload](https://github.com/nab138/isideload)（MIT）— Apple ID 認証・証明書・署名・インストールの中核
- [idevice](https://github.com/jkcoxson/idevice)（MIT）— iOS デバイス通信
- [iLoader](https://github.com/nab138/iloader)（MIT）— ペアリングファイル生成・配置の方式を参考に実装
- [apple-codesign-quick](https://github.com/Dadoum/apple-codesign-quick)（LGPL-2.1-or-later）— コード署名（isideload 経由でも利用）
- その他依存クレートは各ライセンスに従います

Windows 版は未対応です（将来課題）。
