# 142 bug: 1µs 未満の timeout が、ライブラリでも CLI でも recv / send の上限なしになる (値域の検査がライブラリに無い)

起票日: 2026-12-05
関連: [124](done/124-bug-one-shot-api-has-no-request-timeout.md), [done/033](done/033-api-timeout-and-keepalive-values-are-not-range-validated.md), [146](146-chore-duplication-audit-low-findings-and-rejections.md)

## 概要

timeout の値域の規則は smbcli の `TransportOptions.validate` にだけあり、中身は「有限・0 より大きい・7 日以下」(main が確かめた)。1µs 未満を断る規則は CLI にも無い。
ライブラリの公開 API に `.zero` や `.nanoseconds(100)` を渡すか、smbcli に `--timeout 0.0000001` を渡すと、`POSIXSocketTransport` の `Duration.timevalValue` が秒とマイクロ秒をそれぞれ `max(0, …)` で丸めて `timeval(0, 0)` を作る。`SO_RCVTIMEO` の 0 は「上限なし」なので、短い timeout を頼んだ呼び出しが、時間切れにならない呼び出しになる。

2026-12-05 の duplication 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の発見。実行での再現はしていない (コードを読んで導いた)。
main が確かめたこと: `Sources/SMBee/POSIXSocketTransport.swift` の `timevalValue` の `max(0, components.seconds)` と `max(0, components.attoseconds / 1µs)`。この値は `applySocketTimeoutIfNeeded` でそのまま SO_RCVTIMEO / SO_SNDTIMEO に渡り、0 や負を先に断る検査はライブラリにも transport にも無い (反証レビューが確かめた)。

## 発火条件

多くの場合は、戻らないのではなく接続で失敗する: `connectSocket` は timeout から絶対の期限を作り、`connectPollTimeout` は残りが 0 以下なら `SMBTransportError.timedOut` を投げる (main が確かめた)。`.zero`・負・500ns は、connect が EINPROGRESS を返した時点で時間切れになる。

上限なしの recv に届くのは、次のどちらか (どちらも未再現):

- connect が同期で完了する (loopback など) とき
- 1µs 未満だが connect の間は残りが正のままの値 (例: 500ns で、connect が 500ns 以内に終わる) のとき

届いた後は、応答しないサーバに対して recv が戻らない (124 と重なると、止める手段が取り消しだけになる)。

## 対応方針

1. 先にテスト: 0・負・500ns・7 日 + 1 秒を、ライブラリの入口と CLI の入口の両方に通す
2. 検証を `SMBee` に 1 つ置く。2 つの形がある (反証の担当の指摘)
   - 入口ごとに検証の関数を呼ぶ: 呼び忘れが残る
   - 公開の入口で `Duration` を 1 回だけ検証して値型に変え、内部 (`POSIXSocketTransport`・`SMBOperationDeadline`) は値型だけを受ける: 呼び忘れが型で止まる
3. ライブラリが新しく値を断るのは公開 API の挙動の変更なので、docs/api-stability.md と照らして先に決める (断る / 最小値に切り上げる)
4. done の 033 は冒頭が「状態: open」のまま done にあり (main が確かめた)、方針 2 (ライブラリの検証) と 3 (µs 未満が 0 にならない最小値) が未実装 (反証レビューが読んだ)。033 を open へ戻すか、この issue が引き継ぐかを着手のときに決める
5. 124 と同じ作業で扱える

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

直した記述: 題 (CLI にも 1µs 未満の穴がある)、CLI の規則の中身 (「1µs 以上」は無い)、発火条件 (0・負は接続で時間切れになる。最初の本文は「戻らない」と書いた)。崩せなかった主張: `timevalValue` が 0 に丸めること、その値がそのまま socket の option に渡ること。

## 進捗

- [x] 断るか切り上げるかを決める (2026-12-09。ユーザーの指示「opus に 3 回相談したうえで判断してよい」により、3 回の相談の後に決めた)
  - 決定: **切り上げる**。`Duration.timevalValue` (POSIXSocketTransport.swift) が、1µs 未満 (0・負を含む) を `timeval(0, 1)` にし、それ以上はマイクロ秒単位で切り上げる (前は切り捨てで、1.5µs が 1µs になっていた)。ライブラリの入口では断らない
  - 断らない理由 (3 回目の相談「断る案・切り上げる案を壊す」): 断るには、throw しない `POSIXSocketTransport.init(timeout:)` を throw するように変える必要がある (呼び出し側が自分で作る transport が穴になる)。これはソースの互換を壊す変更で、ほかにも約 20 の公開シグネチャ (`SMBee` の static・`SMBClient.connect`・`requestTimeout`・`cleanupTimeout`・`perFileTimeout`・`SMBOperationDeadline.run`) に検査が要る。テストもわざと `.zero` を渡している (`startRequestTimeoutForTesting(duration: .zero)`・`clockAdvance: .zero`)。切り上げなら、socket に渡す 1 か所で「上限なし」を作れなくなり、API は変わらない。0 と負は、connect が同期で終わらない限り、connect の poll が `timedOut` で断る (`connectPollTimeout`)
  - 1 回目の相談 (案を出す) は、keepalive の `startKeepAlive` と同じ形の検証 (0 より大きく 7 日以下、`SMBCodecError.invalidValue`) を薦めた。2 回目の相談 (経緯) で分かったこと: ユーザー決定は無い。033 の計画は「0・負を断り、µs 未満を切り上げる」。この repo の慣習は「呼び出し側の値は throw で断り、サーバが決める値だけを丸める」。新しく見つかったこと: 負の `requestTimeout` が `SMBCleanupDeadlines.init` の `precondition(requestTimeout >= .zero)` でプロセスを落とす
  - 上限 (7 日) はライブラリに置かない: 大きい値は大きい上限になるだけで、上限なしにはならない。CLI は今までどおり 7 日を超える値を断る
- [x] テストで赤を確認: `POSIXSocketTransportConnectAndSendTests.testPOSIXSocketTimeoutBelowOneMicrosecondBecomesTheSmallestLimitInsteadOfNone` (connect が同期で成功する fake で、SO_RCVTIMEO と SO_SNDTIMEO に渡った timeval を見る。0・1ns・999ns・-500ns・-1s・1µs・1.5µs・2s − 1ns・1.5s・7 日 + 1 秒)。修正の前は 7 件が赤 (0・負・1µs 未満の 5 件が (0, 0)、1.5µs が 1µs、2s − 1ns が (1, 999999)。最初に赤を見た run は 2s − 1ns を足す前で 6 件、足した後は変異「前の形に戻す」の 7 件で確かめた)。fake (`POSIXConnectFakeSocketOption`) に timeval を記録する欄を足した
- [x] 修正 (上の決定)。あわせて、負の `cleanupTimeout:`・`requestTimeout:` を `SMBCleanupDeadlines.init` で 0 として扱い、precondition で落ちないようにした (期限が過ぎているのと同じ意味。`SMBClient.init` は throw しない)。テスト `SMBCleanupPreparationTests.testNegativeCleanupBudgetAndRequestTimeoutCountAsZero`
  - 変異 (Linux container): `timevalValue` を前の形に戻す → 7 件赤 / 秒への繰り上がりを外す → 1 件赤 (2s − 1ns) / 1µs の下限だけを外す → 3 件赤 / precondition を戻す → trap で落ちる
  - 検証: 全体 1185 本 (skip 30) 失敗 0 (Linux container)。E2E は、Linux container の Swift から Apple container の Samba 4.19 に対して `SMBeeE2ETests` を smb302-encrypted-required (24 本・skip 3) と smb311-signing-required (24 本・skip 9) で回して緑 (この Mac では `make smoke` が動かないので代わりに回した)。docs/api-stability.md の変更表に 1 行足した。033 の冒頭の「状態: open」を直した
  - 実装の反証レビュー (2026-12-09、opus の read-only 1 体): P1・P2 なし。P3 を 3 件直した: 赤の件数 (6 → 7)、api-stability の行 (connect が同期で終わると成功し、recv と send が 1µs で時間切れになる。「connect が時間切れになる」は待つ connect だけ)、秒への繰り上がりが `seconds == Int64.max` で overflow する (`.seconds(Int64.max) + .nanoseconds(999_999_999)`。繰り上げずに 999999µs に留める)。崩せなかったこと: SO_RCVTIMEO / SO_SNDTIMEO を設定するのは `applySocketTimeoutIfNeeded` だけで、両方 `timevalValue` を通る。`NWConnectionTransport` は timeout を変換しない。connect の poll は残りが 0 以下なら投げ、-1 (無限) を poll に渡さない。`SMBCleanupDeadlines` の clamp は 0 以上の値を変えない。fake の timeval の読みは本番と同じ `MemoryLayout<timeval>.size` で判定する。テストは SO_RCVTIMEO と SO_SNDTIMEO の両方を見る
  - 残り (未確認・P3。3 回目の相談が出した): `Duration` が Int64 の秒に収まらないほど大きいと、`components` か connect の期限の `advanced(by:)` が trap しうる (stdlib の挙動は未確認)。Linux は非常に大きい tv_sec を上限なしとして扱い、Darwin は範囲の外の tv_sec を EDOM で断りうる (どちらも未確認)。CLI は 7 日を上限にしているので届かない。ライブラリに直接渡したときだけの話
- 2026-12-05 124 は done。124 は request の上限だけを扱い、timeout の値の範囲の検査は扱っていない。この issue は継続 (方針 5 の「124 と同じ作業」は外れた)
