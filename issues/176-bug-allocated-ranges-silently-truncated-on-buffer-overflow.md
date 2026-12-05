# 176 bug: allocatedRanges が STATUS_BUFFER_OVERFLOW で一覧を知らせずに切る

起票日: 2026-12-05
関連: [177](done/177-bug-allocated-ranges-query-opens-file-with-write-access.md), [150](150-bug-dfs-fallback-treats-any-unmapped-status-as-non-dfs.md), [181](181-chore-broken-code-audit-low-findings-and-rejections.md)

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

## 進捗

- 2026-12-05: [177](done/177-bug-allocated-ranges-query-opens-file-with-write-access.md) で解消 (allocatedRanges は読み取りだけの CREATE で開くようになった (読み取り専用の share の E2E つき))。この issue は継続
