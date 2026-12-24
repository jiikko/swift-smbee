# 125 refactor: CREATE → 操作 → CLOSE の本体が 3 つの入口に写されている

起票日: 2026-12-04
関連: [123-bug-one-shot-list-retry-duplicates-entries.md](123-bug-one-shot-list-retry-duplicates-entries.md), [121-refactor-smbsession-state-collaborators.md](../pending/121-refactor-smbsession-state-collaborators.md)

## 概要

1 つの操作の本体 (CREATE の種類を選ぶ → コマンド → 成功と失敗の両方で `bestEffortClose`) が、one-shot (`SMBClient` の static)・`SMBClientSession`・`SMBClientTreeSession` の 3 つの入口に写されている。
入口ごとに挙動が食い違い始めていて、123 (LIST の再試行で entry が重複する) はその 1 例。

2026-12-04 の design 監査 (forge Minimum+) の発見。3 体とも同じ指摘。

## 詳細

- `bestEffortClose(` の呼び出しは 91 か所 (2026-12-04 に `grep -rn 'bestEffortClose(' Sources` から定義の 1 行を除いて数えた。内訳は `SMBClientSession.swift` 47・`SMBClientAPI.swift` 24・`SMBSession+Operations.swift` 14・`SMBClientTreeSession.swift` 6)
- stat と readlink は 3 か所で字面がほぼ同じ。CREATE と CLOSE を組にする共通の関数は無い (`func withOpen|withFile|withHandle` の grep で 0 件)。→ 170 で `withOpenedHandle(on:treeId:request:closing:_:)` (`SMBSession+Operations.swift`) を足し、CREATE の後の CLOSE はそこに寄せた (2026-12-10)。3 つの入口に写された本体そのものは残る
- 既にある食い違い:
  - 操作の名前: tree の stat は `"QUERY_INFO"` (`withOperationLease` の `treeUnavailable` に出る)、one-shot は `"STAT"` (`connectionLost` に出る)
  - 包み方: tree は `withOperationLease`、`SMBClientSession` は `ensureOpen` だけ、one-shot は `withSession` の再試行
  - read の範囲の検査 (`"read range starts past end of file"`) が 3 か所にある (`knownSize` の検査は session の API だけが持つ引数の検査で、入口のずれには数えない)
  - download が 2 実装 (親ディレクトリの作成・resume・一時ファイルの名前・`SMBDownloadSink` の有無が違う)
- 一方、`deleteNonRecursive`・`copyFile`・`copyDirectory` は `SMBSession+Operations.swift` に 1 つだけあり、どの入口も同じ本体を呼ぶ。寄せる先の形は既に repo の中にある

### 発火条件

操作の規則 (CLOSE の扱い・範囲の検査・cleanup の期限・新しい CREATE の option) を変えるとき、3 つの入口のどれかを直し忘れる。compiler もテストも止めない。

## 対応方針

1. 先に、3 つの入口が同じ入力に同じ結果を返すことを確かめるテストを置く (範囲の外の read・存在しない path の stat などを同じ fake の transport で通す)。集約の後も等価の証拠として使う
2. `SMBSession+Operations.swift` に、open → body → close を 1 か所で持つ関数 (例: `withOpenedFile(treeId:request:body:)`) と操作の単位の関数を置く。3 つの入口は包み (one-shot = `withSession` と再試行、session = `ensureOpen`、tree = `withOperationLease`) だけを持つ
3. 挙動を変えない commit として単独で入れる。123・124 の修正とは混ぜない
4. 集約の後、close を飛ばすよう実装をわざと壊して、3 つの入口すべてのテストが落ちることを確かめる

### 何が良くなるか (`verify-design-intent-before-refactor.md` の 3 問)

- 責務の分離: 操作の本体 (wire の手順) と入口の方針 (再試行・lease・接続の取得) が別の単位になる
- 探すコスト: 操作の規則を変えるときに触る場所が 3 か所から 1 か所になる

### 注意

- `operationName` を揃えると、利用者に見える error の文言が変わる。揃えるかは別に決める
- tree の lease を外さない (done/062 の不変条件)
- `SMBeePerformanceRegressionTests` のコマンド数と、ソースの形を読むテストに影響しないかを確かめる
- 121 が `SMBSession` の状態を collaborator へ移す途中なので、置き場は 121 と衝突しない extension にする
- download の resume の prefix の確認が先頭 64 KiB だけである点 (監査のエージェントの指摘。未確認) は、この issue では扱わず、着手のときに確かめて別の issue にする

## 関連ファイル

- `Sources/SMBee/SMBClientAPI.swift` / `SMBClientSession.swift` / `SMBClientTreeSession.swift` / `SMBSession+Operations.swift`

## 記録の監査から移したもの (2026-12-10)

- [163](163-chore-entry-parity-audit-low-findings-and-rejections.md): `get --create-dirs` が何も変えない。one-shot の download は必ず親の dir を作り、session の download は作らない。
  download を 1 本にするとき、親を作るかを引数にし、CLI の flag は外すか働くようにする

## 進捗

- 123 は 2026-12-05 に解消した。one-shot の LIST の本体は `SMBClient.enumerateDirectory` の 1 か所になった (本体を集約するときの起点。2026-12-11 に `SMBSession.enumerateDirectory` へ移した)
- [ ] 入口の一致のテスト (一部済み。下)
- [ ] 集約 (挙動を変えない commit) (一部済み。下)
- 2026-12-11 の 1 手目 (commit「refactor: readlink など 6 操作の本体を SMBSession+Operations に寄せる (issue 125)」):
  - readlink・securityInfo・setSecurityInfo (DACL の検査を含む)・volumeInfo・makeDirectory・updateMetadata の本体を `SMBSession` の
    `readlink(treeId:path:)` などに置き、one-shot・`SMBClientSession`・`SMBClientTreeSession` (readlink) は包みだけを持つ。`copyDirectory` の mkdir もこれを呼ぶ
  - テスト `SMBEntryLayerParityTests`: one-shot と session に同じ script (CREATE は通り、操作の要求は STATUS_ACCESS_DENIED) を通し、要求の列・本体の bytes・CLOSE の FileId を比べる。
    集約の前の木で緑を確かめてから寄せた。DACL を空で渡すと両方の入口が CREATE を送らずに断ることも確かめる
  - 変異 (Linux で red): 共有の readlink が CLOSE を送らない → 4 本 / makeDirectory が CLOSE の失敗を報告しない → 2 本 / DACL の検査を消す → 2 本 (寄せる前はどのテストも捕まえなかった) /
    session の入口だけが updateMetadata に `directory: true` を渡す → 1 本 (本体の bytes の比較が捕まえる)。Linux の全体は 1237 本・0 failures
  - 反証レビュー (opus 1 体): 振る舞いの差は 1 つで、`SMBClientSession` の 5 操作は `session` と `treeId` を 1 回だけ読むようになった (前は CREATE の後にもう一度読んでいた。132 の窓が閉じる向き)。
    overload の解決・再帰・DACL の検査の順・`closing:`・error の型は同じ。採らなかった指摘: 成功の経路の戻り値の比較 (decode は 1 か所の関数なので入口ごとに分かれない)
  - 2026-12-11: tree の入口の一致を `testTreeSessionReadlinkSendsTheOneShotRequests` (今は表にした `testTreeSessionSendsTheOneShotRequests`) で確かめた (`withTree` で開いた tree の readlink が、one-shot と同じ要求の列・本体を送り、子の tree の上で handle を閉じる)。
    tree の入口だけがパスの末尾を変える変異で red。先頭に `\` を足す変異は正規化が取り除くので等価 (green)
  - 2026-12-11: read の範囲の検査 (one-shot の read・withReadStream と session の `readBounds` の 3 か所) を `SMBReadRange.bounds(of:size:sizeIsCallerProvided:)` 1 つにした。
    先に `testEveryReadEntryRefusesARangePastTheEndOfTheFile` を置いた (寄せる前の木で緑。それまでは EOF の検査を外しても全体が緑だった)。検査を外して長さ 0 で読む変異で 4 つの入口とも red
  - 2026-12-11: ディレクトリの列挙 (one-shot の list・withDirectoryStream、session の withDirectoryStream と directoryEntry、tree の withDirectoryStream の 4 か所に写っていた
    CREATE → QUERY_DIRECTORY → CLOSE) を `SMBSession.enumerateDirectory(treeId:path:onEntry:)` 1 つにした。先に list・withDirectoryStream を一致のテストに足し、tree のテストを表にした (寄せる前の木で緑)。
    変異: session の入口だけがパスを変える → 2 本 red / tree の入口だけが directory: false で開く → 2 本 red / one-shot の list だけがパスを変える → 2 本 red
  - 2026-12-11: read・withReadStream の本体 (CREATE → 範囲 → READ → CLOSE。one-shot と session の 4 か所) を `SMBSession.readFile`・`streamFile` にした。`knownSize` (session だけが渡す) は
    引数にし、`SMBClientSession.resolvedSize` は消して doc を `readFile` へ移した。先に `testEveryReadEntrySendsTheSameRequestsWhenTheServerRefusesTheRead` を置いた (寄せる前の木で緑)。
    変異: session の read だけが範囲の長さを 1 減らす → red / one-shot の withReadStream だけがパスを変える → red
  - 2026-12-11 決定 (ユーザーの指示「codex に相談して推奨で進めて」): **一時ファイル → 転送 → install の共通の本体を 1 つにし、親の dir を作るかと resume は呼ぶ側が明示して渡す** (どちらの入口の挙動も変えない)。codex (gpt-6-luna) の推奨と同じ。
    注意 (codex): 同期の `FileHandle.write` と `SMBDownloadSink` の違いを曖昧に寄せると、性能と取り消しの挙動が変わりうる。書き込みの方式も呼ぶ側の明示にするか、揃えるなら別の commit で測る。
    採らなかった案: session を one-shot に揃える (session の利用者に親の dir の作成と resume を足す挙動の変更) / 2 つのまま残す (差が増える余地が残る)
  - 2026-12-11: download の一時ファイル → 転送 → install の本体を `smbDownloadThroughTemporaryFile` (`SMBLocalTransferHelpers.swift`) 1 つにした。親の dir・resume・一時ファイルの名前・
    chunk の書き方 (one-shot は同期の `handle.write`、session は `SMBDownloadSink`) は呼ぶ側に残し、挙動を変えていない。1 つだけ変えた: one-shot も session と同じく、install の seam の前に一時ファイルを閉じる
    (seam は本番では nil。違いは取り消しの removal の試行の回数だけ)。この違いを固定していた `testADownloadCancelledBeforeTheInstallWhoseRemovalWasRefusedDoesNotInstall` は、開いた handle ではなく
    「最初の removal を断る」seam で `cancelRemovalFailed` → install を断る経路に両方の入口を通す形に直した。
    変異: `beginInstall` が `cancelRemovalFailed` を通す → 5 件 red / one-shot だけが `overwrite: true` を渡す → `testDownloadWithoutOverwriteKeepsADestinationCreatedDuringTheTransfer` が red
  - 反証レビュー (opus 1 体、2026-12-11): P1・P2 なし。挙動の差は one-shot の close の位置 1 つだけと確かめた (isolation も前と同じ: one-shot は `#isolation` が nil、session は actor)。
    P3 の 2 件 (テストの doc が別の関数に付いた・`SMBDownloadTemporaryFileRemoval` の doc が「取り消しの removal は handle が開いたまま」と書いたまま) は直した。
    採らなかった P3: seam の `beforeDestinationInstall` が throw すると one-shot が handle を 2 回 close する (テストでだけ起き、`try?` が握る。session は前から同じ形)
  - 残り (download): 下の 204 (one-shot の同期の書き込みを `SMBLocalFileIO` へ。codex の注意どおり、性能と取り消しを測る別の commit) と 206 (resume の接続 2 本)、記録の 163 (`get --create-dirs`)
  - 下は 2026-12-11 に 2 つの実装 (`SMBClient.downloadCore` と `SMBClientSession.downloadCore`) を並べた差 (寄せると挙動が変わるので、どちらに揃えるかを決めてから寄せる):

    | 項目 | one-shot | session |
    |---|---|---|
    | 親の dir | 作る (`createDirectory(withIntermediateDirectories:)`) | 作らない (無ければ一時ファイルの作成で失敗) |
    | resume | ある (先頭 64 KiB の照合を `read` で 1 本、本体を `withReadStreamCore` でもう 1 本の接続) | 無い |
    | 一時ファイルの名前 | `.<名前>.smbee-…tmp` | `makeSMBDownloadTemporaryFile(in:)` の決まった名前 |
    | ローカルへの書き込み | `onChunk` の中で同期に `handle.write` | `SMBDownloadSink` (204 の記録: `SMBLocalFileIO.run` へ載せる候補) |
    | 後始末の warn | `SMBLocalCleanup.withoutSession()` (出さない) | session の `warn` へ出す |
    | path | `standardizedFileURL` で正規化 | 渡された URL のまま |
  - 一致のテストの置き場: `Tests/SMBeeTests/SMBEntryLayerParityTests.swift`。次の操作を寄せるときは、ここに行を足してから寄せる
- [ ] 204 から移した (2026-12-09): one-shot の download と `smbcli cat` は `onChunk` の中でローカルへ同期に書く。入口を寄せるときに `SMBLocalFileIO.run` (upload の source・download の sink・再開の照合が使う) へ載せる
- [x] 206 の記録 3 から移した (2026-12-10): one-shot の `download(resume: true)` は、先頭の比較 (one-shot の `read`) と本体 (`withReadStreamCore`) で接続を 2 本使う (`SMBClientAPI.swift` の `downloadCore`。`SMBOperationDeadlineTests` が transport 2 本の並びで固定している)。
  意図を書いたコメントは無く、performance 監査の 1 体は直す候補、別の 1 体はテストの口 (`SMBDownloadTestSeams.beforeResumeAppendConnection`) から意図した形と読んだ。入口を寄せるときに、1 本にするか、2 本のままにして理由をコードに書くかを決める
  - 2026-12-11: 1 本にした。`downloadCore` の resume は 1 回の `withSession` (retry は `.onConnectionLossBeforeDelivery`。追記が何も書かないうちに接続が切れたら、比較からやり直す) の中で、
    先頭の比較 (`requireResumePrefixMatches`。`SMBSession.readFile`) と追記 (`SMBSession.streamFile`) を続けて行う。2 本にする理由は見つからなかった (同じファイルを読む 2 つの操作で、
    間に接続を切る必要が無い)。テストの口は `beforeResumeAppendConnection` から `beforeResumeAppend` に改名した
  - テスト: `SMBOperationDeadlineTests` の resume の 3 本と `SMBDownloadTests.testDownloadResumeAppendsFromExistingLocalSize` を、1 本の接続の台本と `makeCount == 1` に書き直した。
    追記の前に別の接続で `read` する変異 (前の形と同じく接続を 2 本使う) で、台本の尽きた transport の factory を test process が呼んで落ちる (`SMBDownloadTests` の 1 本だけでも落ちる)
  - 所要は未実測: 減るのは接続 1 本の確立 (NEGOTIATE から TREE_CONNECT) と切断。性能の CI は resume を測らない。trigger: resume の所要を測る benchmark を足すとき
  - 反証レビュー (opus) で直したもの: 先頭が一致しないときのテストが無かった (前から) → `testDownloadResumeRefusesALocalFileWhoseStartDiffers` を足した。一致しないとき接続をいきなり閉じるようになっていた
    (HEAD は先頭の読みの接続を TREE_DISCONNECT と LOGOFF で閉じてから投げた) → 比較の結果を `withSession` の外へ返して、閉じてから投げる形にした。
    変異: 比較を無視する → 追記が台本の外を読んで test process が落ちる / 一致しないエラーを `withSession` の中で投げる → 新しいテストの LOGOFF の assert が赤
  - 反証レビューの P3 で直していないもの (記録): 再試行は 1 回の `withSession` で 1 回だけになった (HEAD は先頭の読みと追記がそれぞれ 1 回ずつ再試行できた。先頭の読みで切れ、追記が何も渡す前にも切れると、今は
    `connectionLost(operation: "READ")`)。書き込みのハンドルを接続の前に開くので、読み取り専用のローカルファイルは、比べる前に権限のエラーになる (中身は変わらない)
- 2026-12-16 (この issue を閉じる):
  - 3 つの入口の層で handle を開く本体を数え直した (`grep -n 'withOpenedHandle(\|bestEffortClose(\|openForMetadata(' Sources/SMBee/SMBClient{API,Session,TreeSession}.swift`)。複数の入口に写っていたのは watch (CREATE → CHANGE_NOTIFY → CLOSE) の one-shot と session の 2 か所だけで、残りは session にしか無い操作 (lock・sparse・prefix の読み・テスト用) だった
  - watch の本体を `SMBSession.watchChanges(treeId:path:filter:watchTree:shouldContinue:onChange:)` (`SMBSession+Operations.swift`) にし、両方の入口から呼ぶ。session の側の「CREATE の後に close されていたら CHANGE_NOTIFY を送らない」は、`changeNotify` が最初の要求の前に `shouldContinue` を聞くので同じになる。`SMBEntryLayerParityTests` に `withChangeNotifications` の行を足した (CHANGE_NOTIFY を断るサーバで、2 つの入口の要求の列・本体・CLOSE の FileId が同じ)
  - 204 から移した項目: one-shot の download と resume の追記も、session と同じ `SMBDownloadSink` (`SMBLocalFileIO` の queue) で書く。`smbcli cat` は寄せない (専用の one-shot の session で stdout へ書くので、止まるのはその読みだけで、流れない stdout が読みを抑える。理由をコードに書いた)。性能の CI は one-shot の download を測っていない (`SMBeePerformanceRegressionTests` に呼び出しが無い)
  - 163 から移した `get --create-dirs`: one-shot の download は親を必ず作る (12-11 の決定で入口の挙動は変えない) ので、flag は何も変えない。help を「get はいつも作る。script のために残す」に直した
  - download の 2 つの実装の差 (上の表) は、12-11 の決定どおり呼ぶ側の明示として残す
  - 敵対的レビュー (opus 1 体、2026-12-16): watch の close の窓は前と同じ (`isWatchingOpen()` は `!isClosed`、最初の CHANGE_NOTIFY の前に聞く)、sink の書き込みは stream が戻る前に終わる、と崩せなかった。P3 (直した): one-shot の download は sink を書くのに利用者の callback の包み (`onChunkIsUserCallback` の既定の true) を通っていた → session と同じく false を渡す (`withReadStreamCore` に引数を足した)
  - 変異 (Linux、2026-12-16): one-shot の watch だけが `watchTree` を反転させる → `SMBEntryLayerParityTests` の一致のテストが赤

## 検証 (2026-12-17)

- 手元: Linux の container の unit 全体 (1335 本・0 failures) と、Apple container の Samba 4.19 (smb311-signing-required) に当てた `SMBeeE2ETests` (29 本・0 failures)。新しいテストは、直す前の形に戻す変異で赤になることを Linux で確かめた (256 のテストは macOS だけなので CI で通ったことだけを確かめた)
- CI: f97bb5a の Test の run (49839263237) は macos-15 で 1359 本・0 failures (所要の上限の検査だけが赤で、beaa9db で直した)、E2E・Performance・Issues は success。beaa9db の run は (49848684769 ほか) で Test・E2E・Performance・Issues が success (Test は runner が割り当てられず 15 分で cancelled になった job を 2 回再実行した)。Performance の regression gate は PASS で、read_stream・write_stream の throughput と CPU はどれも within noise
