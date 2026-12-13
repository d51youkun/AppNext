# AppNext 内蔵JIT（Built-in StikJIT）統合メモ

既存の LiveProcess 拡張を StikJIT ヘルパーとして流用し、AppNext 本体
（署名・インストール画面）から1タップで JIT を有効化する実装。
新規 appex は追加しない（App ID +0）。

## 入手経路（確認済み 2026-12-12）

- リポジトリ: https://github.com/StikDebug/StikJIT （MPL-2.0）
- 最新 Release: **2.0.1**（2026-11-01）
  - 資産: `StikJIT.xcframework.zip`（3,027,390 バイト）
  - URL: https://github.com/StikDebug/StikJIT/releases/download/2.0.1/StikJIT.xcframework.zip
  - SHA-256: `c376687326a785f5ed1da8caca08adc709b56919019dd751bca059b92b175d95`
    （GitHub API の asset digest と一致、実ダウンロードで照合済み）
- xcframework 中身: ios-arm64 / tvos-arm64 の StikJIT.framework
  （MinimumOSVersion 17.4、CFBundleIdentifier `com.stik.StikJIT`、
  universal.js / legacy.js 同梱、Swift module は library evolution）。
  公開APIは `StikJIT.enableJIT(targetPID:pairingFile:ddiPaths:script:
  forceScript:preparationProgress:progress:)`、
  `prepareDevice(pairingFile:paths:progress:)`、
  `resetCachedDDI(at:)`、`DDIPaths.default(in:)`。
  `forceScript` の既定は false（2.0.1 の swiftinterface で確認）。
- ライセンス: MPL-2.0。フレームワークは無改変で同梱する。
  配布時は MPL-2.0 の表記とソース入手先（上記リポジトリ）を
  リリースノート等に残すこと。StikDebug 本体（AGPL-3.0）とは別物。
- CI 取得: workflow が上記URLから取得し SHA-256 を検証してから
  transform に渡す（バージョン更新時は workflow の
  STIKJIT_VERSION / STIKJIT_SHA256 と verify.py の版チェックを
  同時に更新）。

## 設計

### なぜ LiveProcess 流用か / 衝突回避

LiveProcess には入口が2つある（実コードで確認）:

1. **classic**: ホストが `NSExtension beginRequest` で起動し、
   `inputItems.userInfo` が `LiveProcessHandler` 経由で
   `LiveProcessMain`（LiveProcess/main.m）に届く。
   内蔵ストア起動（SideStoreSupport/SideStore.swift）と
   マルチタスク（AppSceneViewController.m）がこの経路。
2. **LivePlugIn envelope**: ゲストアプリが自分の拡張を起動すると
   ホストプロセス側で `LCLivePlugIn startServer` が
   `<appGroup>.LiveContainer.LivePlugIn-<hostPID>` を bootstrap
   登録し、LiveProcess の `NSExtensionMain` はそのサービスが
   存在すると **無条件に** `LivePlugInMain`（LiveProcess/
   LivePlugIn.m）へ振り分けて、launch configuration を XPC で
   受け取るまで待つ。classic の userInfo は届かない。

したがって classic 一本では「ゲスト拡張を一度でも起動した
ホストプロセス」から JIT ヘルパーを起動するとハングする。
逆に JIT のために自前で startServer すると、その UI プロセス
からの後続 classic 起動（マルチタスク・内蔵ストア更新）が
全部 envelope 側に振り分けられてハングする。

採用した分岐（ホスト側 AppNextJITCoordinator）:

- 起動前に `+[LCLivePlugIn livePlugInServerIsRunning]`
  （bootstrap_look_up で自プロセス向けサービス名を引く）で判定。
- **未登録 → classic**: userInfo に `appnextJIT` 辞書
  （command / targetPID / pairingData(Data) / forceScript）と
  匿名 NSXPCListener の endpoint を入れ、進捗・結果は
  `AppNextJITHelperEvents.jitEvent:` で受ける
  （内蔵ストア RefreshServer と同じ型）。
- **登録済み → envelope**: `LCLivePlugIn initWithUUID:
  configuration:` に `@{@"appnextJIT": request}` を積んで
  beginRequest し、pid を設定して `resolvePendingRequests`。
  進捗・結果は新コマンド `LCLivePlugInCommandJITEvent`（=4、
  payload は JSON 文字列）で受け、既存の audit PID 照合を
  そのまま通る。
- 判定と beginRequest の間にサーバーが起動する競合では
  ヘルパーが envelope 待ちで止まるため、ホストは初回イベント
  30秒ウォッチドッグで `_kill` して再試行を案内する。

ヘルパー側は両入口とも `AppNextJITRunRequest`
（appnext/jithelper/AppNextJITRunner.m）に合流し、Swift の
`AppNextJITRun`（@_cdecl、JSON in/out）を呼ぶ。guest 起動処理
（selected / bookmarks / HOME 上書き）には一切触れない位置で
分岐する。

### フレームワーク配置と deployment target

- LiveProcess の deployment target は 15.0 のまま（マルチタスク・
  ゲスト拡張の旧iOS対応を壊さない）。StikJIT（17.4+）は
  LiveProcess にだけ **Weak** リンクし、全使用箇所を
  `#available(iOS 17.4, *)` で囲む。
- 物理配置はホストアプリの `Frameworks/StikJIT.framework`
  （Embed Frameworks、CodeSignOnCopy）。appex の rpath に
  `@executable_path/../../Frameworks` が既にあるため解決でき、
  署名も通常のホストフレームワークとして処理される想定。
  ホスト本体バイナリはリンクしない（package/verify で検査）。
- DDI キャッシュはヘルパー自身の `Library/StikJIT`
  （`DDIPaths.default(in:)`）。ゲスト起動時の HOME 上書きより
  前に分岐するので、ゲストコンテナには書かない。
- ペアリングファイルはホストが Data で渡し、ヘルパーが
  一時ファイル（completeFileProtection）化して終了時に削除。
  ログには出さない。RemotePairing 形式（private_key あり）だけ
  をホスト側で選び、Lockdown のみなら案内して止める。

### 対象プロセスとスクリプト

- 対象はホスト自身（getpid）。in-process 起動のゲストは同じ
  プロセスなので恩恵を受ける。マルチタスクゲストはその
  LiveProcess PID を対象にする（jitLaunch(withPID:) 経路）。
- **タイミング（2026-12-13 実機動画で確定）**: TXM 機では
  スクリプトはゲストの JIT アロケータが brk プロトコルに
  応答して初めて完了する。アイドル状態のホスト単体に
  スクリプトを走らせても誰も応答せず、接続が切れて
  （send_command: NotConnected）シグナル処理ループになる。
  そのため JIT 取得方法に「AppNext内蔵JIT」
  （JITEnablerType.AppNextBuiltIn = 7）を追加し、ゲスト起動
  直前（askForJIT）にヘルパーを開始、接続確認後に待機
  モーダルを自動で閉じてゲストを起動する。単体ボタンは
  「デバッガ接続・ゲスト起動待ち」として残す。
- スクリプトはゲスト設定の JIT 起動スクリプト（base64）が
  あればそれ（.customBase64）、無ければ `.universal`。
  StikDebug 経路と同じ選択。forceScript は TXM 検出省略
  トグル（既定オフ、設定は永続化）。TXM 機ではゲスト側
  JIT アロケータが brk プロトコル実装済みであることが
  前提で、任意アプリには後付けできない（UI フッターに明記）。
- ループ検知（レジスタ抽出失敗500回／NotConnected10回）で
  ヘルパーは止めるが、自動有効化は永久オフにしない。
  CS_DEBUGGED は接続履歴として残るため、状態表示は
  「スクリプト完了」と分けて表示する。
- enable は overall タイムアウトなし（スクリプトがゲストの
  brk を待つ間ブロックし得るため）。中止ボタンで `_kill`。
  prepare / reset は 600 秒、初回イベントは 30 秒で打ち切る。

## App ID 数（実物で数えた）

最終 IPA の appex は4件 + ホスト1件 = **5 App ID**。
内蔵ストア（SideStoreApp.framework）と StikDebugApp.framework は
フレームワーク同梱で appex ではないため App ID を消費しない
（署名ツールがフレームワークの bundle ID を登録する場合は別途
要確認。下記未確認参照）。

| バンドル | Bundle ID |
|---|---|
| ホスト | com.kdt.livecontainer |
| LiveProcess.appex | com.kdt.livecontainer.LiveProcess |
| ShareExtension.appex | com.kdt.livecontainer.ShareExtension |
| LaunchAppExtension.appex | com.kdt.livecontainer.LaunchAppExtension |
| LiveWidgetExtension.appex | com.kdt.livecontainer.LiveWidget |

流用方式のため **+0**。新規 appex 方式なら +1（6件）で、
無料枠の圧迫に加え appex ターゲット新設の pbxproj 手術
（target / embed phase / entitlements / Info.plist 一式）も
必要になるため不採用。verify.py が appex 一覧を固定検査する。

## ファイル一覧

新規:
- `appnext/hostsign/AppNextJIT.swift` — ホスト側コーディネータ＋
  UI セクション（青・日本語、事前チェック、進捗、案内文）。
  hostsign の .swift は transform が自動で取り込む。
- `appnext/jithelper/AppNextJITHelper.swift` — ヘルパー本体
  （StikJIT API 呼び出し、専用シリアルキュー、DDI、ペアリング
  一時ファイル）。LiveProcess/ へコピーされ同期グループで
  ターゲットに入る。
- `appnext/jithelper/AppNextJITRunner.h/.m` — 両入口共通の
  ObjC ランナー（JSON 整形とイベント転送）。
- `appnext/jit_transform.py` — transform 用ステップ
  （count-asserted パッチ群＋pbxproj 配線）。
- `appnext/jit/README.md` — 本メモ。

編集:
- `appnext/transform.py` — `--jithelper` /
  `--stikjit-xcframework` 引数と step_jit 呼び出し。
- `appnext/hostsign/AppNextSignView.swift` — JIT セクション挿入
  （ペアリングとインストールの間）。
- `appnext/package.py` — `step_jit_framework`（同梱・リンク先
  検査、欠けたら package 失敗）。
- `appnext/verify.py` — StikJIT 同梱/版/MinimumOS、LiveProcess
  のみリンク、appex 一覧固定、UI 文字列トレース。
- `.github/workflows/appnext-auto-follow.yml` — StikJIT 2.0.1
  取得＋SHA-256 検証、transform 引数追加。

transform が上流ツリーへ当てるパッチ（jit_transform.py 内）:
LivePlugInServer.h/.m（コマンド4・イベントハンドラ・サーバー
稼働プローブ）、LiveProcess/main.m（classic 分岐）、
LiveProcess/LivePlugIn.m（envelope 分岐＋イベント送信）、
LiveContainerSwiftUI bridging header、project.pbxproj
（xcframework 参照、LiveProcess Weak リンク、ホスト Embed）、
xcconfigs/LiveProcess.xcconfig（SWIFT_VERSION=5.0 追記）。

## 統合手順（親エージェント向け）

1. この作業ツリー（~/workspace/appnext-jit2）の差分を取り込む。
   上流スナップショット側（LiveProcess/ 等）は触っていない。
2. CI を回す。最初の関門は xcodebuild:
   - LiveProcess（deployment 15.0）から 17.4 モジュールの
     `import StikJIT` が通るか。通らない場合は
     AppNextJITHelper.swift を deployment 17.4 の単体 dylib
     として別途ビルドし、LivePlugIn.m 側で dlopen+dlsym
     （@_cdecl 入口と JSON 形式はそのまま使える）に切り替える。
     その場合も appex/App ID は増えない。
   - Swift 初導入の LiveProcess ターゲットでリンクが通るか
     （Swift ランタイム rpath 等）。
3. package/verify の新規チェックが通ることを確認。
4. 実機確認（下記）をしてから公開。公開時は MPL-2.0 表記と
   StikJIT ソース入手先をリリースノートへ。

## 未確認・実機でしか分からない点（断言しない）

- **ビルド可否**: ローカルに Xcode がなく未ビルド。特に
  deployment 15.0 ターゲットへの 17.4 Swift モジュール import、
  Weak リンクした Swift フレームワークの旧iOSでの dyld 挙動
  （15.0〜17.3 で LiveProcess が起動できるか）、
  @_cdecl 入口のリンク。
- **署名**: ホスト Frameworks/ の StikJIT.framework を
  SideStore/AltSign 系署名が正しく再署名するか、appex の
  弱リンク解決が署名後も通るか。フレームワーク bundle ID
  （com.stik.StikJIT / com.SideStore.SideStore）が App ID 登録
  対象になるかも署名ツール依存で未確認。
- **実機動作**: LocalDevVPN 経由の到達、DDI ダウンロード/
  マウント、prepare の readiness、enable 後に CS_DEBUGGED が
  立つか、TXM 機（iPad Pro M5）で universal スクリプトが
  ゲストの brk と噛み合って enableJIT が戻るか／戻らない場合の
  体験（ヘルパー常駐中にゲスト起動する導線で足りるか）。
- **classic 経路の実地**: userInfo 内 NSXPCListenerEndpoint の
  受け渡し（内蔵ストアでは実績あり）と、completeRequest 後の
  ヘルパー終了、結果イベントの flush（0.2秒待ちは保険）。
- **envelope 経路の実地**: ゲスト拡張起動済みホストからの
  JIT 起動、イベント往復、結果後の launch record 破棄。
- **ペアリング形式**: 配置済み RemoteRP ファイルが StikJIT の
  要求形式と一致するか（idevice_pair / AFC 由来の差異）。
- **LocalDevVPN 検出ヒント**: 10.7.0.x アドレス検出は参考表示
  のみで、実機のトンネル構成では外れる可能性がある。
- get-task-allow が無い署名（E-Sign 取り込み等）では UI で
  止めるが、証明書まわりには一切触れていない（失効なし）。
