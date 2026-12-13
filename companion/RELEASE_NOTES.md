# AppNext Loader 0.2.0 (macOS)

Mac から iPad 上の AppNext 等へ JIT を有効化できるようになりました。

## 新機能: JIT有効化タブ

- USB（ペアリング済みなら Wi-Fi）接続した iPad へ、debugserver 経由で JIT を有効化（Apple ID ログイン不要）
- 準備ボタン: デベロッパモード確認と DDI（Developer Disk Image）の自動用意・マウント（Xcode 同梱分 → キャッシュ → doronz88/DeveloperDiskImage から取得。DDI フォルダの手動指定・取り直しも可）
- 対象選択: 実行中プロセス一覧（検索・アプリのみ絞り込み、AppNext 自動選択）から選ぶか、インストール済みアプリを起動して JIT
- スクリプト: 同梱 universal（TXM 対応）／カスタムファイル／カスタム貼り付け／なし（attach→detach のみ）
- 状態・ログ表示（スクリプトの log も表示）、待機中の案内、中止ボタン、失敗時の日本語案内

## 使い方

1. iPad を USB 接続して「信頼」。デベロッパモードを有効にしておく
2. 「JIT有効化」タブで「準備（DDI確認・マウント）」（iPad 再起動のたびに必要）
3. AppNext を起動し「プロセス一覧を更新」→ AppNext（LiveContainer）を選んで「JITを有効化」
4. TXM 機（iOS 26 以降）では、実行中に AppNext 側でゲストアプリを起動すると完了します

対象アプリは get-task-allow 付き署名（開発用証明書）が必要です。AppNext 内ゲストはホストと同じプロセス、マルチタスクのゲストは LiveProcess プロセスが対象です。

## 入手方法

この Release の `AppNext-Loader-0.2.0-macOS.zip` をダウンロードして展開し、`AppNext Loader.app` を起動してください（universal: Apple Silicon / Intel 両対応、ad-hoc 署名のため初回は右クリック→「開く」）。

## ライセンス表記

- 同梱の universal.js は StikJIT 2.0.1（MPL-2.0、https://github.com/StikDebug/StikJIT ）由来で、AppNext 本体と同一ファイルです。JIT 有効化の実装自体は自前で、StikDebug 本体（AGPL-3.0）のコードは使っていません
- その他依存クレートは各ライセンスに従います（companion/README.md 参照）

実機での動作確認は未実施です。うまくいかない場合はログを添えて知らせてください。
