# 138 bug: DCERPC.decodeBindAck が 24〜25 byte の bind_ack で範囲外を読んで落ちる (範囲を検査しない LE 読みの写しが 6 ファイルにある)

起票日: 2026-12-05
関連: [146](../146-chore-duplication-audit-low-findings-and-rejections.md), [121](../pending/121-refactor-smbsession-state-collaborators.md)

## 概要

`DCERPC.decodeBindAck` は `bytes.count >= 24` を確かめた後、位置 24 から 2 byte を `readUInt16LE(bytes, at:)` で読む。
この関数は範囲を検査しないので、長さが 24 か 25 byte の bind_ack で配列の範囲外を読み、プロセスごと落ちる (Swift の trap。catch できない)。
同じ形の「範囲を検査しない `readUInt16LE` / `readUInt32LE` / `readUInt64LE(_:at:)`」が 6 ファイルに 15 個ある。

2026-12-05 の duplication 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の発見。実行での再現はしていない (コードを読んで導いた)。
main が確かめたこと: `Sources/SMBee/DCERPC.swift` の `decodeBindAck` の guard と読みの位置。
`grep -n 'func readUInt(16|32|64)LE(_ bytes' Sources/SMBee/*.swift` で 15 個 (`DCERPC` 2・`LSARPC` 1・`NTLM` 2・`SMB2Header` 3・`SMB2DfsReferral` 2・`SMB2ReadCodecs` 5。うち 2 個は `ArraySlice` を受ける)。
`decodeHeader` が見るのは `count >= 16` と `fragLength <= count` だけで、24〜25 byte を断らない (反証レビューが確かめた)。
落ちる入力の例: 24 byte で、[0]=5、[2]=bind_ack の型、[8..9]=24,0、残りは 0。

## 発火条件

named pipe の RPC (`listShares`・`lookupSIDs`) で、サーバが bind の応答として 24 byte か 25 byte の bind_ack を返す。壊れたサーバか、悪意のあるサーバで起きる。
ライブラリを組み込んだアプリがプロセスごと落ちる。

ほかの 14 個の読みについては、呼び出し元が先に長さを確かめているかを 1 つずつ見ていない。監査が trap を示せたのは `decodeBindAck` だけ。

## 重さの評価が割れた点

- high: 上の trap。サーバの応答でプロセスが落ちる
- low: 写しの本体はどれも同じで、endian の規則は変わらないので食い違わない。全部を throws にすると呼び出し元の約 150 か所に `try` が伝わり、hot path (header の decode・READ) の性能も測る必要がある。trap を示せたのは 1 件で、全部を置き換える根拠にはならない

この issue は trap の 1 件を直すことを必須にし、写しの置き換えは 2 段目にする。

## 対応方針

1. `decodeBindAck` を直す: `SMBByteReader` (`BinaryCodec.swift`。範囲を検査して `SMBCodecError.truncated` を投げる) のカーソルで書き直す。回帰テストは 24 byte と 25 byte の bind_ack。
   trap はテストのプロセスごと落とすので、修正の後に修正を外して落ちることを確かめる (修正の前のテストは赤ではなく crash になる)
2. decoder の全般に、正しい frame を長さ 0〜n-1 に切った全部の prefix を通し、trap せず `SMBCodecError` を投げることを確かめる表のテストを置く (DCERPC・NTLM・DFS referral・SMB2Header・READ・QUERY_DIRECTORY)。同じ形の漏れがほかにあれば、ここで crash として出る
3. 2 で落ちた decoder だけ、範囲を検査する読みに置き換える。位置を飛ぶ読みが要る codec (DFS referral の offset など) には `SMBByteReader` に位置指定の読みを足すか、カーソルで書き直すかを決める (評価が割れた。146)。
   `Array` と `ArraySlice` で別々に書くと写しが 2 つに戻るので、`RandomAccessCollection where Element == UInt8, Index == Int` の 1 つにする
4. hot path (`SMB2Header`・READ) を置き換えるなら、前後を `SMBeePerformanceRegressionTests` と Performance の gate で見る
5. SwiftLint の custom rule で写しを止める案は採らない (top-level の関数・`ArraySlice` を受けるもの・別名を通す)
6. `Sources/SMBee` を変えるので、テスト → commit → smoke → push → `bin/ci/verify-agent-push`

## 関連ファイル

- `Sources/SMBee/DCERPC.swift`: `decodeBindAck` / `decodeHeader` / `readUInt16LE`
- `Sources/SMBee/BinaryCodec.swift`: `SMBByteReader`
- `Sources/SMBee/SMBSession+Operations.swift`: bind_ack を読む 2 つの経路 (`listShares`・`lookupSIDs`)

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

崩せなかった主張: `decodeBindAck` の範囲外の読み、bind_ack を読む経路が `listShares` と `lookupSIDs` の 2 つであること。直した記述: 写しの数 (16 → 15)。

## 進捗

- [x] `decodeBindAck` の修正と回帰テスト (2026-12-05、commit「fix(rpc): bind_ack を範囲を検査する読みで decode し、短い応答で落ちないようにする (issue 138)」)。
  `SMBByteReader` のカーソルで書き直した。`testDCERPCBindAckRejectsEveryTruncatedPrefixWithoutTrapping` が、正しい bind_ack を長さ 0〜n-1 に切り
  (frag_length を切った長さに書き換え) 全部が `SMBCodecError.truncated` を投げることを見る。修正を外すと、このテストは `DCERPC.swift` の旧い
  `readUInt16LE` (位置 24) で crash した (Linux container)。E2E (Samba 4.19.5、smb302-encrypted-required・smb311-signing-required) で
  `listShares`・`lookupSIDs` を通す 2 本を含む `SMBeeE2ETests` が失敗 0
- 敵対的レビュー (opus 1 体、2026-12-05): 回帰と、まだ落ちる入力は見つからなかった。指摘を受けて、sec_addr が奇数長 (13 byte) の bind_ack・
  result が 0 以外・resultCount が 0 のテストを足した (`sec_addr` を飛ばす skip を消す・`result == 0` の検査を外す・`resultCount > 0` の検査を外す、の
  3 つの壊し方で、それぞれ足したテストが落ちることを確かめた)
- 残り (前からある形。この修正の退行ではない): `decodeBindAck` が本体を読む上限は frag_length ではなく `bytes.count`。frag_length の後ろに
  byte が続く応答では fragment の外を読んで受け入れる。`SMBByteReader.readBytes` の `offset + count` は count が Int.max 近くだと加算で trap する
  (`decodeBindAck` からは count が 65535 以下なので届かない。ほかの呼び出し元は未確認。2 段目の表のテストで見る)
- 同じファイルの残りの読み (`decodeResponseStub`・`validateResponseFragments`・`callId`) は、`decodeHeader` が frag_length を残りの長さ以下に限り、
  読む前に `fragmentEnd >= cursor + 24` か `count >= 16` を確かめるので範囲の外を読まない (コードを読んで確かめた。prefix の表のテストでは未確認)
- [x] prefix の表のテスト (2026-12-09): `SMBDecoderTruncationTests.testServerReplyDecodersSurviveEveryPrefixAndOneByteChange` (SMB2 header・NEGOTIATE・TREE_CONNECT・CREATE・READ・WRITE・QUERY_INFO の network open・QUERY_DIRECTORY・CHANGE_NOTIFY・IOCTL・DCERPC の bind_ack と response・NetrShareEnum の stub・NTLM の challenge) と `SMBIoctlCodecTests.testSMB2DfsReferralResponseSurvivesEveryPrefixAndOneByteChange`。共有の `assertDecoderSurvivesPrefixesAndOneByteChanges` が、正しい frame を長さ 0〜n に切り、それぞれをそのままと 1 byte を書き換えた形 (0x00・0xff・切った長さ) で decode する。書き換えた値に切った長さを入れるのは、長さの欄が切った長さと合って外側の検査を通り、その先の読みまで届くようにするため (最初に書いた「prefix だけ」と「全体の 1 byte だけ」の形は、旧い `decodeBindAck` を戻しても緑だった。frag_length が元の長さのままなので header の検査で先に断られる)
  - 変異 (Linux container): 旧い `decodeBindAck` の読み (24 byte 以上を確かめた後、位置 24 を範囲の検査なしで読む) を戻す → `Index out of range` で落ちる / DFS の `entryOffset + size <= bytes.count` の検査を外す → 同じく落ちる。今の実装では 15 の decoder のどれも落ちず、所要は 0.24 秒
- [x] 落ちた decoder の置き換え: 表のテストで落ちた decoder は無かったので、置き換えはしない (対応方針 3 の「落ちたものだけ置き換える」のとおり)。範囲を検査しない `readUInt*LE` の写しは残る (写しの統合は [146](../146-chore-duplication-audit-low-findings-and-rejections.md) の low)
- 残り (146 へ移した): 表に入れていない decoder (SMB3 の transform header・LSARPC の LookupSids・security descriptor・reparse point・copychunk・allocated ranges・validate negotiate・session setup の flags)。`decodeBindAck` が frag_length でなく `bytes.count` まで読むこと。`SMBByteReader.readBytes` の `offset + count` の加算の overflow (表のテストでは届かなかった)
