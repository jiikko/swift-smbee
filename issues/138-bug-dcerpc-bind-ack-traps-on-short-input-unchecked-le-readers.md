# 138 bug: DCERPC.decodeBindAck が 24〜25 byte の bind_ack で範囲外を読んで落ちる (範囲を検査しない LE 読みの写しが 6 ファイルにある)

起票日: 2026-12-05
関連: [146](146-chore-duplication-audit-low-findings-and-rejections.md), [121](121-refactor-smbsession-state-collaborators.md)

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

- [ ] `decodeBindAck` の修正と回帰テスト
- [ ] prefix の表のテスト
- [ ] 落ちた decoder の置き換え
