# 155 chore: encapsulation 監査 (2026-12-05) の low の発見と、外した候補の記録

起票日: 2026-12-05
関連: [152](152-refactor-facade-lease-procedure-assembled-by-callers.md), [153](../waiting/153-refactor-tree-identity-lazily-registered-on-lookup.md), [154](154-bug-recursive-action-path-mixes-local-and-remote-paths.md), [121](../pending/121-refactor-smbsession-state-collaborators.md), [125](125-refactor-operation-bodies-copied-across-three-entry-layers.md), [128](128-api-operation-timeout-missing-on-smbclient-upload-copy-delete.md), [132](132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md), [144](144-refactor-smb-name-component-validation-rules-diverge.md)

## 概要

2026-12-05 の encapsulation 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の全数勘定と、個別の issue にしなかった発見・外した候補を記録する。
監査は 123〜151 を読んだ上で回した。どの発見もコードを読んで導いたもので、実行では再現していない。
同日の反証レビュー (opus) が 152〜155 を実コードと突き合わせた。152 は本番で届く順序が無いと分かり、bug から refactor に直した。153・154 の未確認の点はコードで確定し、下の記録の条件 2 つを直した。

## 全数勘定

統合の結果は high 0・medium 3・low 8・除外 4・評価の対立 3。

| 発見 | 型 | 行き先 |
|---|---|---|
| medium: facade と lease の手順を呼び出し側が組み立てる | E2 | 152 (反証の後、本番で届かないので refactor) |
| medium: `ensureTreeIdentity` が問い合わせのたびに登録する | E3 | 153 |
| medium: `SMBRecursiveAction.path` の意味が kind で変わる | E3 | 154 (2026-12-10 に緩和。全部の操作で同じ意味の `relativePath` を足した。`path` は操作ごとの意味のまま) |
| low: `isClosed` を見た直後に `await` する形の横展開 | E2 | 152 は close と lease の順序を扱ったが、この横展開は扱っていない (下の進捗の 2026-12-12) |
| low: facade のテストの設計 (件数の assert・nil の経路) | E2 | 152 の対応方針 1 と下の記録 |
| low 6 件 | | 下の「記録だけ」 |

## 記録だけ (今は動かさない。着手する条件を書く)

- **`SMBCleanupDeadlines` の期限の判定を呼び出し側が取り出して比べる** (E1)。soft の期限が切れたかの情報源が、時計と `softExpiredCleanupOwners` の集合の 2 つあり、読み手ごとにどちらを見るかが違う (監査のエージェントの読み: 集合か時計・時計だけ・集合だけの 3 通り)。
  条件: cleanup の期限の扱い (`softExpiredCleanupOwners` か `SMBCleanupDeadlines`) を次に触るとき。121 の候補 2 は完了済みで、この集合を扱っていない。先に「状態 × 読み手」の表を作り、経路で `timedOut` の分類が変わるなら bug として起票し直す。判定を `SMBCleanupDeadlines` のメソッド (`isSoftExpired(at:)` など) に寄せるのは、挙動を変えない単独の commit
  → 2026-12-24: 表を作って、分類が変わる形を見つけた。[0340](0340-bug-cleanup-request-past-its-deadline-gets-connection-closed.md) で直した。メソッドへは寄せない。期限切れの処理を発火させる副作用が隠れること (下の 2026-12-11 の記録) と、時計だけでは足りないこと (0340 の「変えなかったもの」) が理由。再提起するなら、credit を頼んでから送信の列に入るまでの TREE_DISCONNECT も、時計だけの判定で `timedOut` になる形を示す
- **`SMBOperationContext` の時計と期限は対なのに、`SMBSession` は期限だけを取り出して自分の時計と比べる** (E1)。本番は両方 `ContinuousClock` で実害が無く、食い違うのはテストで時計を注入したときだけ。
  条件: 124・128 でこの周辺を触るとき。`SMBOperationContext` に `isExpired(at:)`・`remaining(at:)` を置く。時計が同じことを assert する案は退けた (下)
  → 2026-12-12: 124・128 はこの項を扱わずに done になった。条件を「`SMBSession` の期限の比較 (`SMBClient.swift` の deadline の判定) を次に変えるとき」に改める。本番は両方 `ContinuousClock` で実害が無く、期限の経路を触ると smoke が要るので、この項だけのためには動かさない
- **`SMBLocalUploadSource` は、FileHandle の位置と `initialOffset` の一致を自分で守らない** (E2)。今の呼び出しは 1 か所 (`SMBClientSession` の upload) で、作った後、最初の `nextChunk` より前に必ず seek するので発火しない。
  条件: 呼び出しを足すとき。handle を private にするか、最初の `nextChunk` の中で位置を決める。init で seek する案は使えない
  (同じ handle を使う resume の比較が init の後に offset 0 へ seek し、その後で呼び出し側が remoteSize へ seek する。2026-12-12 に codex のレビューで直した)
  → 2026-12-23: 0326 で解消。308 が比較を init の前へ移したので、init で seek し、`handle` を private にした
- **prefix read の上限 (64 MiB) を呼び出し側 2 か所が確かめ、共有の `SMBClient.prefixRead` は確かめない** (E2)。エラーの文が 2 か所で違う。
  条件: prefix read の入口 (`readPrefix`・`withPrefixReadStream`) を 1 つにするとき、guard を `prefixRead` の先頭へ移す。125 が寄せたのは通常の read で、prefix の入口は含まない (2026-12-12)。
  → 2026-12-28: [067](../067-perf-partial-read-api-for-thumbnails.md) で入口を 1 つにし、guard を CREATE を送る前に置いた。エラーの文も 1 つになった
  guard は CREATE を送る前に置く (今の 2 か所は要求を送る前に断る。CREATE の後へ移すと、断る前に open が 1 回走る)
- **`ScopedTree` が子の `SMBClientTreeSession` と同じ session・treeId の写しを持ち、`closeIfMatching`・`prepareCloseIntentIfMatching` の guard が常に真になる** (E4 に近い重複)。
  条件: 132 の対応方針 4 と同じ commit。消す前に guard を常に偽にする壊し方を当て、落ちるテストがあるかを見る
- **`SMBShareName`・`SMBPath` の `rawValue` が `public var` で、検証を通った値を代入で変えられる** (E4)。`SMBPath` の init の呼び出しは `Sources`・`Tests` に 0 件で、公開 API もこの型を受けない (監査のエージェントの数え)。
  条件: 144 を行うとき。setter を絞る前に、型を公開の値として残すか、正規化の関数の置き場に変えるかを決める (反証の担当: 問題は setter ではなく、使われていない公開の型)。
  → 2026-12-12: 144 は名前の検査を寄せただけで、この判断をせずに done になった。setter を消すのは公開 API の破壊的な変更なので、条件を「公開 API の破壊的な変更をまとめて入れるとき (docs/api-stability.md の Breaking changes)」に改める。`SMBReparsePoint.kind` の setter も同じときに決める
  codec の `0x10` (2 か所) を `SMBFileAttributes.directory` に替える件は、公開の形を変えずに入れられる。`SMBReparsePoint.kind` を tag からの計算にする件は、`kind` が `public var` なので setter が消える (公開の形が変わる。型の扱いと一緒に決める)

facade のテストの設計の補足: 「close の後に facade と lease が 0 件」の assert は総数を見るだけなので、session ごと捨てる経路では壊しても落ちない可能性がある。152 で経路ごとに期待の件数を書き分ける。
→ 2026-12-12 (codex のレビュー): 152 の後も、180 の順序のテスト (`SMBTreeFacadeRegistrationTests`) は `SMBOperationLifecycle` のイベントのモデルを検査するもので、本番の close の経路ごとのテストではない。
152 自身も、本番の 3 つの登録箇所のうちテストが捕まえるのは 1 か所と記録している。経路ごとの件数は書き分けられていない (継続)

## 外した候補 (再提起するなら、ここに書いた条件を満たすこと)

- **prefix read の長さを値の型 (`SMBPrefixReadLength`) にする**: 呼び出し側が 2 か所では型を足す得が無い。再提起の条件: 上限を確かめる呼び出し側が 3 つ以上になったとき
- **`SMBSession.init` で、session の時計と期限の時計が同じことを assert する**: 時計は値として比べられず、テストでしか起きない食い違いのために本番に防御を足すことになる
- **`SMBDirectoryEntry`・`SMBFileStat` が `isDirectory` と `attributes` を両方持つ**: 公開の DTO で、作った後に書き換える箇所が `Sources` に無い。`isDirectory` を計算に変えると `public init` と fixture が変わる
- **公開 API のパスを `String` から `SMBPath` に変える**: 公開面が大きく変わる。正規化の規則は `SMBPath.normalize` の 1 か所にある (`SMBPath.swift` の外からの呼び出しは 2026-12-12 に 5 か所 (中の 10 か所を含めると 15): `SMB2ReadCodecs.swift` 2・`SMBClientSession.swift`・`SMBProbe.swift`・`SMBUploadTarget.swift`。監査のときは 3 か所。「1 か所に閉じている」は呼び出しの数としては誤りだった)

## 評価が割れた点

- `rawValue` の setter を絞るか、型の扱いを先に決めるか: 型の扱いを先に決める (上の記録)
- 152 の直し方 (tombstone / 登録を 1 回に / 範囲の API / `~Copyable`): 152 の対応方針に並べた。テストで赤を見てから選ぶ
  → 2026-12-10: 152 は「登録を 1 回に」(案 A) を入れ、lint 2 本で登録し直しを止めた。153 は試して戻した (テストの移行が先。153 の「試したこと」)
  → 2026-12-11: 153 は init の引数 (`unconnectedTreeIds`) で本番だけ締めて入れた。152 は harness のイベント列のテストを足して done (案 B・案 C は採らない)
- `SMBRecursiveAction` に local / remote の enum を足すか: 足さない (154)

## 攻めて見つからなかった範囲

未読のファイルの一覧は統合の出力に含まれていない (run の記録は tmp にあり、残らない)。
次の encapsulation 監査は、credit window (`SMB2CreditWindow`) と署名鍵・暗号の状態の持ち主を読んだかを最初に確かめること (今回の発見に含まれていない)。

## 進捗

- [x] 着手する条件が来た項目から、それぞれの issue で扱う (この issue は記録)。2026-12-17 にユーザー指示「これらを対応して」で残りを次のとおり決着して閉じた
  - `SMBOperationContext`・`SMBLocalUploadSource`・prefix read の上限・`rawValue` の setter: 着手する条件を各型の直前のコメントへ移した (`SMBOperationDeadline.swift`・`SMBLocalTransferHelpers.swift`・`SMBClientSession.maxPrefixReadLength`・`SMBPath.swift` の `SMBShareName`)
  - facade のテストの経路ごとの件数: テストを足す作業なので [268](268-test-tree-facade-close-paths-count-per-path.md) に移した
  - `ScopedTree` と `isClosed` の後の `await` の棚卸しは上の 2026-12-17 の項で済んだ
- 2026-12-12 (codex のレビュー。luna-max・read-only・155 と 151 を 1 本): 指摘 P2 6 件 (この issue の分)。全部採った (コードと issue の本文で確かめた)
  - 154 の行: `path` は今も操作ごとに意味が違う (`SMBRecursiveOperation.swift` の doc)。「解消」を「緩和」に直した
  - `isClosed` の行: 152 の対応方針 4 は登録されていない TreeId の問い合わせを断る項で、この横展開とは別。`SMBClientTreeSession.swift` に `isClosed` を見た後で actor をまたぐ `await` が残る。
    条件: `SMBClientTreeSession` か `SMBClientSession.withTree` (同じ形: `isClosed` を見た直後に `setupSession.acquireOperationLease` を await する) の close と操作の入口を次に触るとき、`isClosed` の後の `await` を全部挙げ、close と競合したときの結果を確かめる
    → 2026-12-12 (codex のレビューの 3 周目): この条件は 152 の 199e03d (2026-12-10。この issue の起票の後) で来ていた。`SMBClientTreeSession` の close・lease の経路と `withTree` を変えたが、`isClosed` の後の `await` は棚卸ししなかった。今から着手できる (今の形で競合の不具合が起きるとは確かめていない)
  - cleanup の期限: 時計を見る経路の数を直した (上)。`SMBOperationContext`・`rawValue`: 条件の issue が扱わずに done になったので条件を改めた (上)。`SMBPath` の「1 か所」を直した (上)
  - 反証できなかった項目: 152・153 の medium、facade のテスト、`SMBLocalUploadSource`、prefix read の上限、`ScopedTree`、codec の `0x10`、外した候補 1〜3。全数勘定と監査の範囲は元の出力が repo に無く確かめられない
- 2026-12-11: 着手の条件が来ていない項目を除いて、今できるものを片付けた
  - codec の `0x10` (2 か所。`SMB2ReadCodecs.swift` の QUERY_INFO と QUERY_DIRECTORY の decode) を `SMBFileAttributes.directory` に替えた (公開の形は変えない)
  - `SMBCleanupDeadlines` の項は読んで見送った。soft の期限切れの読み手は `SMBSession` の 4 つで、時計を見るのは `performTreeCleanup` だけ。
    そこは時計で切れていると、送る前に `cleanupIntentSoftDeadlineDidFire` を自分で呼んで `softExpiredCleanupOwners` に入れる (timer の発火を先取りする)。
    ほかの 3 つ (`performTreeCleanup` の catch・送った後の catch の `timedOut` の判定・`retireCleanupFileIdForDeadlineIfNeeded`) は集合だけを見る。
    正は集合で、時計は timer が発火する前の窓を集合へ寄せる入口なので、経路で `timedOut` の分類が変わる形は見つからなかった (読んだだけで、実行では確かめていない)。
    `isSoftExpired(at:)` に寄せると、時計で切れたときに処理を発火させる副作用が隠れるので採らない。再提起するなら、集合に入らずに時計だけで `timedOut` に分類される経路を示す
    → 2026-12-12 (codex のレビューで訂正): 時計と比べるのは `performTreeCleanup` だけではなく 3 経路ある。送る前の判定 (`SMBClient.swift` の `cleanupDeadlines` の `softAt` を見て `retireCleanupBeforeCommit` して `timedOut` を投げる所) と、
    timer の発火 (`now < deadlines.softAt` で張り直す所) も時計を見る。どちらも期限切れの owner を集合に入れる。経路で `timedOut` の分類が変わる形は今回も見つかっていない (読んだだけ)
    → 2026-12-24: 見つかった ([0340](0340-bug-cleanup-request-past-its-deadline-gets-connection-closed.md))。送信の完了と応答は `SMBCleanupDeadlines.disposition` が時計だけを見て期限切れと判定し、期限切れの owner を集合に入れない
  - 残り: `SMBOperationContext` (124・128)、`SMBLocalUploadSource` (呼び出しを足すとき。今は resume の比較が同じ handle を先に読むので、init で seek する案は使えない。
    最初の `nextChunk` で seek する形が候補)、prefix read の上限 (125。`prefixRead` へ移すと CREATE の後の検査になり、`withPrefixReadStream` の「要求を送る前に断る」が変わる)、
    `ScopedTree` (132)、`rawValue` (144)
- 2026-12-17 (ユーザー指示「これらを対応して」): `ScopedTree` を消した。`SMBClientTreeSession` の `session`・`treeId` は `let` で、`ScopedTree` は子を作ったときと同じ値から組み立てていたので、2 つの guard は常に真だった。
  `childTrees` は子をそのまま持ち、`closeIfMatching`・`prepareCloseIntentIfMatching` は guard の無い `closeForParentClose`・`prepareCloseIntentForParentClose` にした。
  消す前に guard を常に偽にする変異を当てた: close の guard → `SMBClientCloseReconnectRaceTests.testCloseWaitsForScopedTreeSetupAndOwnsPublishedChild` が赤、prepare の guard → 同じクラスの 3 本 (`testParentCloseWaitsForPrecommitTransferRefusalToRefundAndCompleteReceipt` など) が赤。
  親の close が子を閉じる経路は今もこれらのテストが守る。Linux の全体は 1338 本・0 failures
- 2026-12-17: `isClosed` を見た後の `await` の棚卸し (上の表の low の行)。`SMBClientTreeSession.swift` と `SMBClientSession.swift` の `isClosed` を見る箇所を全部読んだ (読んだだけで、競合を起こす実行はしていない)。
  close と競合して壊れる形は見つからなかった。各 `await` は次のどれかで守られている。
  | 箇所 | `await` | 守り |
  |---|---|---|
  | `SMBClientTreeSession.withOperationLease` | `session.acquireOperationLease` | `isClosed` は速い断りの道だけ。正しさは session の quarantine (`prepareTreeCleanupIntent` が立て、`acquireOperationLease` の頭で断る) と lifecycle の `closing` (`isAdmissionStopped` が `.acquire` を断る) で決まる。先に lease を取った操作は close が待つ |
  | `SMBClientSession.withTree` (`isClosed && closeSetupDeadlineExpired` の後) | `treeIdentity`・`registerFacade`・`SMBClientTreeSession.make` | setup は `treeSetupSessions` に載ったままで、close (`waitForTreeSetupsOrCloseDeadline`) が終わるのを待ってから `childTrees` を閉じる。`childTrees` へ載せた後の `guard !isClosed` は子を `closeForParentClose` に任せる (`testCloseWaitsForScopedTreeSetupAndOwnsPublishedChild`) |
  | `SMBClientSession.withTree` (`guard !isClosed` の後) | `acquireOperationLease(owner: facadeOwner, tree: nil)` | 上の lease と同じ。close は `closeFacade` の `stopAdmission` で受け付けを止め、取られた lease を予算の中で待つ |
  | `reconnect`・`performReconnect` | continuation・`closeTransportAndWait`・`credentialProvider`・`connect`・`treeConnect` | `await` のたびに `isClosed` を見直す。作りかけの session は `reconnectCandidate` に載せてから `connect` するので、close がそれを閉じる |
  | `watch` のループ | `watchChanges`・`reconnect`・`waitBeforeReconnect` | `catch` のたびに `isClosed` を見直して戻る。`shouldContinue` も `isWatchingOpen` を読む |
  | `abandonUpload` | `abandonUploadTarget`・`deleteAbandonedUploadTemporary` | 閉じた後は元の接続で片付ける枝に入る。片付けは best-effort |
  | `ensureOpen` の後に `liveSession` の操作を await する公開の操作 (`updateMetadata` など) | 操作そのもの | close が接続を閉じると、操作は接続断の error で終わる。close の前に始めた操作が、終わるか error になるかのどちらかで、取り残しは無い |
  再提起するなら、close と並べて走らせたときに、操作が lease・tree・handle を close の後まで持ち越す実行の手順を示す
- 2026-12-17: 268 へ移した項は 268 で決着。body 開始後は退役が重なる一方、開始前に親へ引き渡すと親だけが退役させる。両者を分けた検査と負対照は 268 の追試を参照。
