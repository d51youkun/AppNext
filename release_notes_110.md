# AppNext 1.1.0

内蔵ストアを SideStore から **AltStore（2.3.3）** に戻した版です。1.0.0 の内蔵 SideStore は Apple ID サインインが anisette の ADI プロビジョニング（-45063 / PTM・TK 401）で失敗していたため、ログイン方式を AltStore のものに戻しました。

## 変更点

- **内蔵ストア：AltStore 2.3.3 同梱**
  - 公式 AltStore IPA を内蔵ストアとして変換・同梱（StickContainer 12.0.1 で確立した方式）
  - アプリグループ偽装一式を内蔵（`group.com.rileytestut.AltStore` の提示、グループコンテナのエミュレーション、ペアリングファイルのキーチェーン種まき、Remote AltServer 優先の種まき）。これがないと初回起動で落ちます
  - ログインは AltStore の方式のまま（変更なし）
  - リフレッシュ／インストールは端末内完結（ペアリングファイル＋LocalDevVPN）
- **既定ソースは AppNext ソースだけ**
  - `https://raw.githubusercontent.com/d51youkun/AppNext/main/source/apps.json`
  - 公式ソース／LiveContainer 公式ソースは既定登録から外しました（News に LiveContainer ブランドのニュースは出ません）
  - アップデートも AppNext ソース経由で配信します
- **日本語化**
  - 本体・内蔵ストアとも日本語表示（ストア側は日本語訳資産を同梱）
- **デフォルト色：青（#007AFF）**
  - ストアのテーマカラー（Primary／グラデーション）を青に変更
- **表記・アイコン**
  - 本体・内蔵ストアとも表示名「AppNext」、アイコンは新アイコン
  - 可視文字列の SideStore／LiveContainer／AltStore 表記を AppNext に統一（チーム表記は AppNext Team）
  - 複数コンテナの表示名は AppNext／AppNext2／AppNext3
- **StikDebug 同梱**（JIT 用、従来どおり）
- バンドル ID・アプリグループ ID・URL スキームなどの機能識別子は変更していません

## 注意

- 複数コンテナを新規作成する場合、生成されるコンテナ名が AppNext2／AppNext3 になり、そのバンドル ID／URL スキームも連動して変わります（例：`com.kdt.AppNext2`、`appnext2`）。既存の LiveContainer2／3 コンテナは起動優先順位リストでは引き続き認識される見込みです。
- 既に登録済みのソースがある場合、その登録自体は消しません。既定ソースの内容は AppNext ソースに置き換わります。
- 代替アイコンの選択肢（Beach、Delta など）の絵柄は従来のままです（名前のブランド表記のみ AppNext 化）。
- 実機での動作確認はこれからです。サインイン・署名・リフレッシュ後にアプリが開けるかを確認してください。
