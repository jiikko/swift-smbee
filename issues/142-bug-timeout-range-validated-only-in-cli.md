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

- [ ] 断るか切り上げるかを決める
- [ ] テストで赤を確認
- [ ] 修正
- 2026-12-05 124 は done。124 は request の上限だけを扱い、timeout の値の範囲の検査は扱っていない。この issue は継続 (方針 5 の「124 と同じ作業」は外れた)
