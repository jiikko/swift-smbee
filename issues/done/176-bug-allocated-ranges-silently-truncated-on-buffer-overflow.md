# 176 bug: allocatedRanges が STATUS_BUFFER_OVERFLOW で一覧を知らせずに切る

起票日: 2026-12-05
関連: [177](177-bug-allocated-ranges-query-opens-file-with-write-access.md), [150](../waiting/150-bug-dfs-fallback-treats-any-unmapped-status-as-non-dfs.md), [181](181-chore-broken-code-audit-low-findings-and-rejections.md)

## 概要

broken-code 監査 (2026-12-05。forge Minimum+) の発見 (3 体が独立に挙げた。重要度は medium)。
`SMBSession.queryAllocatedRanges` (`Sources/SMBee/SMBSession+Operations.swift`) は `FSCTL_QUERY_ALLOCATED_RANGES` を `maxOutputResponse: 64 * 1024`・
`allowedStatuses: [SMB2Status.bufferOverflow]` で呼び、返った分だけを decode して返す。範囲が 4096 個 (64 KiB ÷ 16 byte) を超えるファイルでは、
先頭の 4096 個だけが返り、切れたことは呼び出し側に伝わらない。

これは書いた人が知っていて選んだ形で、直前のコメントに「the returned prefix is still valid … 4096 ranges, which is plenty for typical files」とある。
一方、公開の `SMBClientSession.allocatedRanges(path:offset:length:)` の doc は「An empty result means the region is fully sparse」と書いており、
返った一覧に無い領域は hole だと読める。**内部の前提 (先頭だけで足りる) と公開の約束 (一覧が全部) が食い違っている**。

## 発火条件

- 断片の多い sparse なファイル (VM のディスクイメージ・データベースのファイルなど) で、問い合わせた区間の中の範囲が 4096 個を超える
- 利用者が結果を「ここに無い所は hole」と読んで sparse を保つ複写・差分の転送をすると、4097 個目より後ろのデータを落とす
- `smbcli sparse --query` は 4096 行を出して成功で終わる
- 実サーバでの確認はしていない (コードを読んで導いた)

## 対応方針 (方式の判断が要る)

1. **続きを問い合わせて全部返す** [推奨]: `STATUS_BUFFER_OVERFLOW` の間、最後の範囲の終端を次の offset にして呼び直し、つなげる。
   次の offset が前より厳密に進まない (0 件・同じ範囲) なら error にし、回数にも上限を置く (進まない応答で回り続けない)。失うもの: なし (戻り値の型は変わらない。断片の多いファイルで往復が増える)
2. 切れたことを型で返す (`truncated` を持つ結果の型)。失うもの: 公開の API の戻り値の型が変わる (`docs/api-stability.md` の確認が要る)。続きを取るのは利用者の仕事になる
3. 切れたら error にする。失うもの: 今は先頭の 4096 個が返っている呼び出しが失敗になる

どれを採っても、直前のコメントは同じ変更で消すか、見送った理由と再提起の条件に書き直す。

あわせて: `allowedStatuses` に `bufferOverflow` を渡す他の IOCTL を数え、同じ「切れた先頭を全部として返す」形が無いかを見る
(DFS の referral は逆に `allowedStatuses: []` で、`BUFFER_OVERFLOW` が `.unsupported` になる。150)。
反証レビュー (2026-12-05) で数えた結果: 他は `SMBSession.pipeTransceive` (`SMBClient.swift`) の 1 か所だけで、こちらは `DCERPC.validateResponseFragments` が通るまで
`readNamedPipeChunk` で続きを読むので同じ形ではない。

切れ方はもう 1 通りありうる (未確認): `SMB2Ioctl.decodeResponseWithStatus` は、許した non-success の status で StructureSize 9 の ERROR 応答が来ると `output: []` を返す。
サーバが `BUFFER_OVERFLOW` を ERROR 応答の形で返すなら `queryAllocatedRanges` は `[]` を返し、公開の doc の約束では「全部 hole」と読まれる (仕様では通常の IOCTL 応答のはずで、
そう返すサーバは未確認)。Samba が範囲の溢れに `BUFFER_OVERFLOW` で先頭を返すのか `BUFFER_TOO_SMALL` (今のコードでは `.unsupported` の throw) を返すのかも未確認なので、
方式を決める前に E2E で status と長さを採る。

## テスト

- unit: 台本で 1 回目に `BUFFER_OVERFLOW` + 範囲、2 回目に `SUCCESS` + 続きを返し、つながった一覧を assert する。進まない応答 (同じ範囲を返し続ける) で error になること
  (待ちに上限を置き、取り消しではなく意図した error で終わることを見る)
- 続きの問い合わせを外す変異で赤くなること
- wire の呼び方が変わるので `make test` → `bin/e2e/container-samba.sh`。Samba で 4096 個を超える範囲を持つファイルを作れるなら E2E を 1 本置く (作れるかは未確認)

## 実測 (2026-12-06)

container の ubuntu:24.04 の distro Samba (smb302-encrypted-required) に、使い捨ての E2E テスト (commit していない) で当てた。
4200 × 8 KiB のファイル (34,406,400 byte) を upload して `setSparse` し、各 8 KiB の後半 4 KiB を `zeroRange` で穴にした (4200 回、12.6 秒)。

- 全体の `allocatedRanges(length: 全長)` は `SMBError.unsupported(status: 0xC0000023)` を throw した。0xC0000023 は `STATUS_BUFFER_TOO_SMALL`
- 先頭 4 組 (64 KiB) の問い合わせは 4 個の範囲を返した (Samba はこの backend で穴を報告する。[199](199-test-sparse-e2e-assertion-holds-without-a-hole.md) の前提)

読み: Samba は範囲が出力に入り切らないと、先頭を返す `STATUS_BUFFER_OVERFLOW` ではなく `STATUS_BUFFER_TOO_SMALL` を返す。今のコードでは `.unsupported` の throw になり、
`smbcli sparse --query` も「対応していない」と読める error で終わる。この issue が書いた「先頭の 4096 個だけを知らせずに返す」は、Samba では起きない。
`STATUS_BUFFER_OVERFLOW` で先頭を返すサーバ (仕様の書き方では Windows) では、今のコードは知らせずに切る (未実測)。

方針 1 (続きを問い合わせる) は、`BUFFER_TOO_SMALL` のときに続きの起点が無い。区間を分けて問い合わせ直す (半分に割る) か、error にするかを決める必要がある。

## ユーザー決定 (2026-12-06)

方針 1: 全部を取り切る。`BUFFER_OVERFLOW` なら最後の範囲の終端から続きを問い合わせ、`BUFFER_TOO_SMALL` なら区間を半分に割って問い合わせ直し、つなげて返す。
進まない応答と回数には上限を置く。戻り値の型は変えない。

## 実装 (fix(session): allocatedRanges が 64 KiB に収まらない一覧を全部取り切る (issue 176))

- `SMBSession.queryAllocatedRanges` (`SMBSession+Operations.swift`) は窓 (`Range<UInt64>`) の作業リストで問い合わせる。最初の窓は `offset..<offset+length` (溢れたら `UInt64.max` で止める)
  - `STATUS_BUFFER_OVERFLOW`: 先頭の最後の範囲の終わりから窓の終わりまでを次の窓にする。先頭が空・終わりが溢れる・窓の始まりより進まないなら `protocolError`
  - `STATUS_BUFFER_TOO_SMALL` (`SMB2Status.bufferTooSmall` = 0xC0000023 を足した): 窓を半分に割って両方を問い合わせる。幅 1 の窓でも返るなら、以前の 1 回きりの問い合わせと同じ `SMBError.unsupported(status: 0xC0000023)` を投げる
  - 問い合わせ回数の上限 `maxAllocatedRangeQueries` = 65,536 (`maxQueries:` 引数で差し替えられる。テスト用)
- `SMBAllocatedRangeList` (`SMB2ReadCodecs.swift`) が答えをつなぎ、窓の境目で隣り合う・重なる範囲を 1 つにまとめる
- 直したコメント: `SMBClient.ioctl` の doc (「truncates」)・公開の `SMBClientSession.allocatedRanges` の doc (複数回の問い合わせで、書き込み中のファイルでは時点が混ざる・まとめるのは境目だけ)

## テスト

- unit (`SMBSessionOperationTests`): BUFFER_OVERFLOW の続き (送った窓 `[[0,100],[30,70]]` も assert)・BUFFER_TOO_SMALL で半分に割って境目でまとめる・進まない応答 2 形で `protocolError`・
  1 byte ずつ進む応答で上限 3 に当たる・幅 1 でも TOO_SMALL なら `unsupported`。余分な要求がすぐ落ちるよう、台本を使い切ると EOF にする transport (`.eofWhenDrained`) を使う
- E2E: `SMBeeE2ETests.testAllocatedRangesReturnsEveryRangeOfAHeavilyFragmentedFile` (smb302-encrypted-required、`required_test` に入れた)。4200 個の穴を開け、4200 個の範囲が完全一致で返ること。
  修正の前は上の「実測」のとおり `unsupported` を throw するので赤になる。手元の所要は 14〜16 秒
- 変異で red を確認: 続きの問い合わせを外す / TOO_SMALL を許さない / 境目でまとめない / 進まない応答の guard を外す / 上限の guard を外す / 幅 1 で `protocolError` を投げる
- 全体 993 tests (30 skipped) 0 failures、E2E pass (どちらも 2 周目のレビューの指摘を直す前の木。直した後は対象の unit と strict lint を回した)

## 反証レビュー (実装、opus、2026-12-06、2 周)

1 周目 (P1 0 / P2 1 / P3 7 / 未確認 4):
- 採った: 上限を外しても落ちない (P2。上限を引数にしてテストを足した)・`ioctl` の古い doc・余分な要求が 120 秒の watchdog まで待つ・上限のコメントの見積もり・時点が混ざることを doc に書く・
  幅 1 でも TOO_SMALL を返すサーバで `unsupported` が別の error に変わる (以前の error に戻した)
- 採らなかった (記録):
  - 1 つの答えの中の並び・窓の外の範囲を検査しない: 並ばない答えを返すサーバは知られておらず、以前もサーバの答えをそのまま返していた。再提起するなら、そう返すサーバの wire trace を添える
  - 上限まで回るときのメモリ (最大で約 2.7 億個): 正当な巨大ファイルでは呼び出し側が求めた一覧そのもの。上限は応答が進まないサーバを止めるためで、メモリの上限ではない
  - E2E が throw したときに 34 MB のファイルを残す: 隣の E2E と同じ書き方で、container は使い捨て
  - ループの中の取り消しの検査が無い (未確認リスク (d)): ループの頭に `Task.checkCancellation()` を足して変異で外しても緑のままだった。取り消し済みのタスクの要求は送信の経路
    (`SMBClient` の `cancelledBeforeRoute || (transferTicket == nil && Task.isCancelled)`) が送らないので、足した行は重複として外した
- 未確認のまま: CI (Docker・ubuntu-24.04-arm) で 4 KiB の穴が開くか (開かなければ E2E が赤で止まる。黙って緑にはならない)

2 周目 (P1 0 / P2 0 / P3 4):
- 採った: 上限のコメントは範囲が一様なときの見積もりで、離れた塊では空の窓の分だけ増える・上限で止まり全部は読まない・`ioctl` の doc の Samba は BUFFER_TOO_SMALL を返す
- 採らなかった: 上限の値そのものを守るテストが無い (値は応答が進まないサーバを止めるための目安で、どの値が正しいかをテストで決められない)・取り消しの検査のテストが無い (上の重複の件)

## 進捗

- 2026-12-05: [177](177-bug-allocated-ranges-query-opens-file-with-write-access.md) で解消 (allocatedRanges は読み取りだけの CREATE で開くようになった (読み取り専用の share の E2E つき))。この issue は継続
- [x] 方針 1 で実装 (fix(session): allocatedRanges が 64 KiB に収まらない一覧を全部取り切る (issue 176))
- [x] 手元の検査 (2026-12-06): strict lint 0 件 (139 ファイル) / Linux container の全体のテスト 993 件 失敗 0 / Samba の E2E (`testAllocatedRanges*` 2 件) 成功
- [x] push と verify-agent-push (fix(session): allocatedRanges が 64 KiB に収まらない一覧を全部取り切る (issue 176)。verify-agent-push rc=0、2026-12-06)
