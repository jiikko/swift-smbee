# 268 (test): tree の facade と lease の後始末を、本番の close の経路ごとに件数で確かめる

起票日: 2026-12-17

## 概要

155 (encapsulation 監査) の記録だけの項を、155 を閉じるために移した。本文は 155 の記録 (2026-12-12 の codex のレビューで直したもの) のまま。

「close の後に facade と lease が 0 件」の assert は総数を見るだけなので、session ごと捨てる経路では壊しても落ちない可能性がある。
152 で足した順序のテスト (`SMBTreeFacadeRegistrationTests`。155 の記録は 180 と書いていたが、足した commit は 152 の 199e03d) は `SMBOperationLifecycle` のイベントのモデルを検査するもので、本番の close の経路ごとのテストではない。
152 も、本番の 3 つの登録箇所のうちテストが捕まえるのは 1 か所と記録している。

## 対応方針

- 本番の close の経路 (tree の close・親の session の close・session ごと捨てる経路) ごとに、facade と lease の期待の件数を書き分けたテストを置く
- 各経路の後始末を外す変異を当て、その経路のテストだけが赤になることを確かめる

## 関連

- [155](155-chore-encapsulation-audit-low-findings-and-rejections.md)・[152](152-refactor-facade-lease-procedure-assembled-by-callers.md)

## 進捗

- [x] ~~`bestEffortTreeDisconnect` の 2 つの分岐に件数のテストを置く~~ 置いた後に revert した: `bestEffortTreeDisconnect` は Sources の中で定義しか参照されず、
  本番からは呼ばれない (テストが tree の片付けを起こす口として使うだけ)。本番の経路のテストにならないので 268 の対象外。269 の走査で分かった
- [x] tree の close の後始末が 2 か所で重なっていることを実測した (2026-12-17、Linux の container の全体のテスト 1346 本)
  - `SMBClientTreeSession.closeReporting` の片付けが終わった分岐の `retireFacade` を外しても緑、`SMBClientSession.withTree` の `closeChild` の `retireFacade` を外しても緑
  - `withTree` で作った tree は、body が始まった経路では最後に `closeChild` を通るので、片方を外してももう片方が同じ owner を retire する
  - ~~`closeReporting` の側が単独で効くのは、session の close が期限切れになり (`closeBarrierTimeout`)、`withTree` の body がまだ走っている間だけ~~
    この見立ては誤りだった (下の観測)
- [x] 「body がまだ走っている間に `closeReporting` の retire だけが効く窓」を、本番の 3 つの経路で測った (2026-12-17、Linux の container。テストを書いて facade の件数と送った command を読んだ)
  - 外からの `client.close()` が barrier の期限切れで終わる (`cleanupTimeoutSleeper` を投げさせた): TREE_DISCONNECT を送らない (送ったのは TREE_CONNECT だけ)。
    期限切れでは `performClose` が走らず transport を落とすので、子の `closeForParentClose` に届かない。body の間 facade は 2 件のまま、body の後は 1 件
  - body の中の `tree.close()`: body は lease の内側なので `closeReporting` は `.startedOnly` で返り、retire しない (前後とも 2 件)
  - body の中の `client.close()`: 子の片付けは body が終わるのを待つ (3 秒の間に TREE_DISCONNECT が出ない)
  - 上記 3 経路についての結論: `withTree` の子は body が始まれば最後に `closeChild` の `closeReporting(joinEvenInsideLease: true)` を通り、そこで `closeReporting` の `.joined` の retire と
    `closeChild` の retire が続けて走る。片方だけが効く窓は無いので、経路ごとに片方を外して赤にするテストは置けない。重なりは 2 つの守りとして残し、
    両方を外す退行は既存のテストが捕まえる: worktree で 2 つの retire を両方外すと、`SMBClientCloseReconnectRaceTests.testScopedTreeLifecycleRecordsAreReclaimedAfterEveryProductionClose` が 4 件の赤 (全体 1344 本のうち、ほかは緑)
  - 試しに書いたテストは commit せずに捨てた (どれも窓に入らず、片方を外す変異で赤にならない形だった)

## 追試: body を呼ぶ前に親が子を引き取るとき (2026-12-17)

対象: `12f7f8a0d3dd26fb432a21507b973906942d4250`。
上記の body 実行中の観測は変わらない。別に、TREE_CONNECT の応答待ちで親の close が始まると、
`SMBClientSession.withTree` は child の登録直後の `guard !isClosed` で抜ける。body も `closeChild` も走らず、
`performClose` → `closeForParentClose` が単独で片付ける。この場合は `SMBClientTreeSession.closeReporting` の
`.joined` から `retireFacade` が消えても、送信順・close 回数だけでは見逃す。同じ変異を入れ、変更前の下記 3 本が通ることを確認した。
現行の製品で資源漏れを観測したわけではない。

`Tests/SMBeeTests/SMBClientCloseReconnectRaceTests.swift` の公開 API を通すテストで、
同じ session を保持したまま登録中の facade / lease の件数を確かめる。最後の 1 は session 自身の facade ([152](152-refactor-facade-lease-procedure-assembled-by-callers.md))。

| テスト | 期待値と観測値 (facade / lease) | 負対照 (1 つずつ適用し、各行のテストだけが失敗) |
|---|---|---|
| `testCloseWaitsForScopedTreeSetupAndOwnsPublishedChild` | 親への引き渡し後、子の TREE_DISCONNECT 応答前 2 / 0 → 親の close 後 1 / 0 | `.joined` の退役を外すと 2 / 0、親子の記録も 1 |
| `testPublicSessionCloseBoundsBlockedLeaseBarrierWithCleanupBudget` | 親の barrier が期限切れ、body 停止中 2 / 2 → body 復帰・withTree 終了後 1 / 0 | 親が閉じているときだけ両 lease 返却後に `closeChild` を飛ばして throw すると 2 / 0、親子の記録も 1 |
| 通常の `testScopedTreeLifecycleRecordsAreReclaimedAfterEveryProductionClose` (既存) | 24 回の終了後 1 / 0 | 親が開いているときだけ親 lease の返却を外すと 1 / 24 |

修正は最初の 2 本の同期点に件数の検査を足すだけ。両方で親子の記録と退役中の facade が最後に 0 になることも確かめる。
終了手順・エラー・送信順・二重の退役処理は変更しない。変異を戻した macOS の合成テスト 3 本は各 30 回成功した。
次に終了手順を変えるときも、送信順だけでなくこの 3 本で経路ごとの後始末を確認する。
