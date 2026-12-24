# 132 bug: SMBClientSession の、要求の無い await を挟む操作が、途中の再接続の後に古い FileId を新しい接続へ送る

起票日: 2026-12-04
関連: [125-refactor-operation-bodies-copied-across-three-entry-layers.md](125-refactor-operation-bodies-copied-across-three-entry-layers.md), [121-refactor-smbsession-state-collaborators.md](../pending/121-refactor-smbsession-state-collaborators.md)

## 概要

`SMBClientSession` の操作は、`await` のたびに actor の `session` と `treeId` を読み直す。
同じ session で `withChangeNotifications(autoReconnect: true)` が動いていて、操作が要求を出していない長い `await` (代表は `withFileLock` の `body()`) の間に再接続が終わると、操作の残りの要求は新しい接続へ行く。
CREATE と LOCK は古い接続で済んでいるので、古い接続で得た FileId を新しい接続の unlock・CLOSE に載せて送ることになる。

要求を続けて出す操作 (stat・readlink など) では、この窓は事実上開かない (下の「窓が開く操作」)。

2026-12-04 の responsibility 監査 (forge Minimum+) の発見。1 体の指摘を、反証の担当が「構造の話ではなく正しさの問題として別に起票すべき」と判定した。
main はコードの形を確かめた。**実行での再現はしていない** (下の回帰テストが最初の一歩)。
同日の反証レビュー (opus) が、最初の本文の例 (stat) では発火しないことを指摘し、窓が開く操作を `withFileLock` に絞った。

## 詳細

- `Sources/SMBee/SMBClientSession.swift` の `session` と `treeId` は `private var` で、`performReconnect` が新しい値を代入する
- `stat(path:)` の本体は `session.createForMetadata(treeId: treeId, ...)` → `session.queryInfo(treeId: treeId, fileId:)` → `session.bestEffortClose(treeId: treeId, fileId:)`。
  3 回とも actor の property を読むので、`await` の間に `performReconnect` が走ると、2 回目以降は新しい `session` と `treeId` を使う
- 同じファイルの `await session.` は 106 か所 (2026-12-04 に `grep -c 'await session\.'` で数えた)。操作ごとに何回読み直すかは数えていない
- 最初に控えて最後まで使う経路もある: `withChangeNotifications` (`watchedSession` / `watchedTreeId` / `watchedGeneration`)・`startKeepAlive` (`let session = session`)・`withTree` (`setupSession`)。同じファイルの中で扱いが分かれている
- 既にある防御は当たらない: `ensureOpen` が見るのは `isClosed` だけで、`sessionGeneration` を見るのは `reconnect` だけ
- 再接続を起こすのは `withChangeNotifications(autoReconnect: true)` の経路だけ (`reconnect(expectedGeneration:)` の呼び出し元。監査のエージェントが 1 か所と数えた)

### 窓が開く操作

`performReconnect` は、古い session を閉じ (`closeTransportAndWait(cause: "reconnect_old_session")`)、接続・NEGOTIATE・SESSION_SETUP・TREE_CONNECT の往復を全部終えてから、最後に `session = newSession` を代入する。

- stat のように要求を続けて出す操作は、CREATE の応答の続きがすぐ actor に積まれ、代入より前に古い session を読む。古い session は閉じているので、接続断の error で落ちる (古い session への要求が接続断の error になることは、反証レビューの推定。実装は未確認)
- `withFileLock` は、CREATE と LOCK の後に利用者の `body()` を待つ。その間は要求を出さないので、再接続が最後まで進める。`body()` が戻った後の unlock と `bestEffortClose` は、新しい `session` と `treeId` を読む
- ほかに要求の無い await を挟む操作があるかは数えていない (callback を待つ stream 系が候補。`streamRead` は session を 1 回受け取って使い続けるので当たらない)

### 発火条件

`SMBClient.connect` の session で `withChangeNotifications(autoReconnect: true)` を回しながら、同じ session で `withFileLock` を呼ぶ。
`body()` の実行中に接続が切れ、watch の側が再接続を済ませる。
`body()` が戻ると、unlock と CLOSE が新しい接続へ古い FileId で出る。古い接続の lock はサーバが接続断で外すので、`body()` の後半は lock なしで走っていたことになるが、`withFileLock` は error を返さない (unlock は `try?`、CLOSE は best-effort)。

起きること (未確認。サーバの応答はサーバごとに違う):

- 多くの場合は `STATUS_FILE_CLOSED` などの error になる。接続断ではないので、呼び出し側の「接続断なら再試行する」分岐に入らない
- 新しい接続で同じ値の FileId が別の handle に割り当てられていた場合、別のファイルに対する要求になる。WRITE・SET_INFO・CLOSE なら、別の handle への書き込みになる。
  FileId は 16 byte でサーバが割り当てるので、値が重なる見込みは低い (サーバの割り当て方に依る。未確認)

## 対応方針

1. 回帰テストを先に書いて赤を見る: fake の transport で、`withFileLock` の `body()` の中で watch の再接続を最後まで進め、`body()` の後の unlock と CLOSE がどの transport に出たか・その FileId を assert する。
   赤にならなければ (別の仕組みが防いでいれば)、その仕組みを本文に書いてこの issue を閉じる
2. 操作は `(session, treeId)` を最初に 1 回だけ控えて、最後までそれを使う (`withChangeNotifications` と同じ形)。
   例外: keepalive (`startKeepAlive`) は tick ごとに今の session を引き直し、reconnect の後は新しい接続で ECHO を続ける (172 のユーザー決定 2026-12-06)。この方針で他の操作を揃えるときも keepalive は揃えない
   控えた古い session への要求は接続断の error になる。これを呼び出し側に見せる error として固定する。
   `withFileLock` は、`body()` の間に接続が替わったことを呼び出し側へ返すかも決める (今は unlock の失敗を捨てるので、lock が途中で外れたことが分からない)
3. 控え忘れを止める: 操作の本体が `session` を直接読めない形にする (例: `withIncarnation { session, treeId in ... }` を通さないと session に届かない)。
   125 (操作の本体の集約) で本体が 1 か所に寄れば、控える場所も 1 か所になる。125 が遅れるなら、`withFileLock` と、要求の無い await を挟むほかの操作だけ先に直す
4. 再接続の状態 (`reconnectTask`・`reconnectTaskID`・`reconnectWaiters`・`reconnectCandidate`) の後始末が `finishReconnect`・`cancelReconnectWaiter`・`close` の 3 か所に分かれている (監査の指摘。main は関数の所在だけ確かめた)。
   2・3 の後に、同期の struct 1 つに寄せるかを見る。寄せる前に、3 経路 (成功・待ち手の取り消し・close との競合) を固定するテストがあるかを、実装をわざと壊して確かめる
5. `Sources/SMBee` を変えるので、テスト → commit → push → `bin/ci/verify-agent-push`

## 関連ファイル

- `Sources/SMBee/SMBClientSession.swift`: `stat` ほかの操作 / `withChangeNotifications` / `reconnect` / `performReconnect` / `finishReconnect` / `cancelReconnectWaiter`
- `Tests/SMBeeTests/SMBClientCloseReconnectRaceTests.swift`、`SMBClientCloseReconnectTestSupport.swift`: 再接続のテストが使う fake の transport

## 進捗

- [x] 回帰テストで赤を確認 → upload では赤にできなかった (2026-12-11。テストは残していない)
  - `upload(path:totalBytes:nextChunk:)` の `nextChunk` の中で `reconnectForTesting` を呼ぶと、古い接続の write が `SMBTransportError.connectionClosed` で落ち、
    新しい接続には何も出ない (Linux で観測。古い接続に CREATE まで、新しい接続に NEGOTIATE・SESSION_SETUP まで)。write の途中の再接続は、古い接続を閉じることで既に防がれている
  - 残る窓は「最後の WRITE の応答の後、FLUSH の前」(`await progress.finish()` などの actor の hop)。`onProgress` は WRITE を送る前の供給の時点で呼ばれるので、そこで再接続を待つと
    上と同じく write が落ち、この窓には入らない。今の seam ではこの窓に決定的に再接続を入れられない。入れるなら、WRITE の応答を受けた後に止まる seam を transport の fake に足す
- [x] `withFileLock` と、要求の無い await を挟む操作から直す (2026-12-11)
  - `SMBClientSession` の操作で、控えずに `session` を 2 回以上読むのは upload の 3 つの overload だけだった (awk で関数ごとに数え、delete は枝ごとに 1 回なので外した)。
    3 つとも最初に `(session, treeId)` を 1 回控え、`openForUploadResume` も控えた組を引数で受ける形にした。赤を見られなかった (上) ので、変異での確認は無い
  - 数え方の訂正 (反証レビュー P3): awk は `session.` だけを数え、`session: session` の引数を数えていなかった。`read`・`withReadStreamCore`・`readPrefix`・`withPrefixReadStream`・
    `directoryEntry(inParent:)`・`withDirectoryStream`・`setSparse`・`zeroRange`・`allocatedRanges` も `withOpenedHandle(on: session…)` と body の中で 2 回読む。
    レビューは、CREATE の応答と body の最初の使用の間に要求の無い await が無く、利用者の callback (`onChunk`・`onEntry`) は値で受けた session の上で走るので、
    どれも壊せなかったと書いた。控え忘れを型で止める (方針 3) ときは、この一覧から始める
- [x] 反証レビュー (opus 1 体、2026-12-11) の P2 を直した: atomicReplace の upload で、nextChunk が待つ間に再接続すると、控えた古い接続で abandon するので、
  パスで消す一時ファイル (`.smbee-<UUID>.tmp`。DELETE_ON_CLOSE は付けていない) が消えずに残る。
  `SMBClientSession.abandonUpload` が、handle の CLOSE は古い接続へ、一時ファイルの削除 (名前が upload ごとに一意) は今の接続へ送る形にした
  (`SMBSession.abandonUploadTarget(deletingTemporary:)`・`deleteAbandonedUploadTemporary`)。
  テスト `SMBClientSessionUploadReconnectTests`: 新しい接続に CREATE と CLOSE (一時ファイルの削除) だけが出る。古い接続だけで abandon する変異 (099123a の形) で red、
  今の接続で abandon する変異 (変更前の形) でも red。変更前の形では、古い FileId の CLOSE が新しい接続で進まず、一時ファイルの削除も出なかった (Linux で観測。レビューの「変更前は消えていた」は、この fake では成り立たなかった)
- 125 の 1 手目 (2026-12-11) で、`SMBClientSession` の readlink・securityInfo・setSecurityInfo・volumeInfo・updateMetadata は本体を `SMBSession` のメソッドへ移し、
  actor の `session` と `treeId` を呼び出しのときに 1 回だけ読む形になった (makeDirectory は前から 1 回)。この 6 操作はこの issue の窓から外れた
- [x] 2 周目の反証レビュー (opus、2026-12-11) を直した
  - P2: テストが新しい接続の CREATE の名前を見ておらず、一時ファイルでなく宛先 (`target.path`) を消す変異でも緑だった → CREATE の名前に `.smbee-` があることを見る。その変異で red
  - P3: `abandonUpload` が `self.treeId` を await の後で読んでいた → 今の session と treeId を await の前に組で控える
  - P3 (記録・直していない): 直したのは「catch に来た時点で再接続が済んでいる」場合だけ。WRITE が切れた接続で落ち、再接続がまだ済んでいない普通の切断では、
    今までどおり古い接続で一時ファイルの削除が失敗して残る (`delete_temporary` の警告が出る)。atomic でない upload が作った宛先も同じ (`deleteCreatedDestinationIfUnchanged`)。
    どちらも 099123a の前から同じ。直すなら、再接続の後に削除をやり直す仕組みが要る
- [ ] 控え忘れを型で止める (125 の後)
- 209 で継続 (2026-12-09): `withFileLock` は session と treeId を lock を取る前に控え、body の後の UNLOCK と CLOSE をその組へ送る。body の間に再接続すると古い session は閉じているので UNLOCK が失敗し、`SMBError.cleanupFailed(.file)` を投げる (新しい接続へは何も送らない)。`withFileLock` についてはこの issue の窓は閉じた。ほかの操作 (要求の無い await を挟むもの) は残る
- [x] 控え忘れを止める (2026-12-16。125 を閉じた後):
  - `SMBClientSession` の actor の property を `liveSession` に改名した (compiler が挙げた 52 か所を置き換えた)。読む回数を名前で数えられるようにするため
  - 2 回以上読んでいた操作 (`setSparse`・`zeroRange`・`allocatedRanges`・`readPrefix`・`withPrefixReadStream`・`delete` とテスト用の 2 つ) は、最初に `let (session, treeId) = (liveSession, treeId)` と組で控える形にした
  - テスト `SMBClientSessionIncarnationShapeTests.testEachOperationReadsTheLiveSessionOnce`: ファイルの member ごとに `liveSession` を読む回数を数え、2 回以上は `performReconnect` (古い session を閉じて新しいものを入れる) と `withChangeNotifications` (購読ごとに控え直し、再接続の後は新しい session へ警告と overflow を送る) だけに限る。型で止める案 (`withIncarnation { session, treeId in }`) は採らなかった: 本体が closure の外で property を読む形を compiler は止めないので、結局名前で数える検査が要る
- 敵対的レビュー (opus 1 体、2026-12-16): 本番の挙動の差は見つからなかった (改名で読む session が変わった所は無い。keepalive・withFileLock・watch の警告は前と同じ)。テストの検出の限界の指摘 (P2・P3) を受けて、テストの冒頭に「検出しないもの」(`treeId` を session と離して読む・別の member を通して読む・読む位置) を書き、文字列の中の `//` で行を切らない・`override` などの宣言の形も数える、に直した。字句の検査なので、ここまでで止める
- 変異 (Linux、2026-12-16): `setSparse` を控えずに 2 回読む形に戻す → `testEachOperationReadsTheLiveSessionOnce` が赤

## 検証 (2026-12-17)

- 手元: Linux の container の unit 全体 (1335 本・0 failures) と、Apple container の Samba 4.19 (smb311-signing-required) に当てた `SMBeeE2ETests` (29 本・0 failures)。新しいテストは、直す前の形に戻す変異で赤になることを Linux で確かめた (256 のテストは macOS だけなので CI で通ったことだけを確かめた)
- CI: f97bb5a の Test の run (49839263237) は macos-15 で 1359 本・0 failures (所要の上限の検査だけが赤で、beaa9db で直した)、E2E・Performance・Issues は success。beaa9db の run は (49848684769 ほか) で Test・E2E・Performance・Issues が success (Test は runner が割り当てられず 15 分で cancelled になった job を 2 回再実行した)。Performance の regression gate は PASS で、read_stream・write_stream の throughput と CPU はどれも within noise
