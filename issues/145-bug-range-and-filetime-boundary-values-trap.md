# 145 bug: smbcli の --range の上端と dateToFiletime の上端の値で、整数の変換が範囲を超えて落ちる

起票日: 2026-12-05
関連: [146](146-chore-duplication-audit-low-findings-and-rejections.md)

## 概要

範囲の端の値で trap する箇所が 2 つある。重複の監査の途中で見つかった、重複とは別の不具合。

1. `parseRange` (`Sources/smbcli/SMBCLI.swift`): `--range 0-18446744073709551615` で `end - start + 1` が `UInt64` の上限を超えて落ちる。main がコードで確かめた (`guard … end >= start` の後に `SMBReadRange(offset: start, length: end - start + 1)`)
2. `dateToFiletime` (`Sources/SMBee/SMB2ReadCodecs.swift`): `guard ticks.isFinite, ticks >= 0, ticks <= Double(UInt64.max)` の後に `UInt64(ticks)`。`Double(UInt64.max)` は 2^64 に丸まるので、`ticks` がちょうど 2^64 のとき guard を通り、`UInt64(ticks)` が落ちる。main がコードで確かめた

2026-12-05 の duplication 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の発見。実行での再現はしていない (コードを読んで導いた)。

## 発火条件

1. `smbcli cat --range 0-18446744073709551615 …` (`--range` を持つのは `cat`。main が `parseRange` の呼び出し元で確かめた)。start が 0 で end が `UInt64.max` の 1 通りだけで起きる。検証の error ではなく crash になる
2. `SMBee` の時刻を設定する API に、西暦 60056 年ごろ (FILETIME の上端) の `Date` を渡す。普通の入力では起きない。ちょうど 2^64 になる `Date` を作れるかは未実行 (2^64 の近くの `Double` の刻みは 4096 で、秒 × 10^7 の刻みは約 2441 なので、作れる見込みが高いというのが反証レビューの見積もり)

## 対応方針

1. `parseRange`: `end - start < UInt64.max` を guard に足すか `addingReportingOverflow` を使い、`ValidationError` に写す。境界の 2 値 (`UInt64.max - 1`・`UInt64.max`) でテストする。修正の前は crash になるので、修正の後に修正を外して落ちることを確かめる
2. `dateToFiletime`: 比較を `ticks < 18446744073709551616.0` (2^64) にする。境界のテストは、2^64 以上の `ticks` になる `Date` で `invalidValue` を期待する
3. 2 は `Sources/SMBee` の codec なので、テスト → commit → smoke → push → verify

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

崩せなかった主張: 2 つの範囲外の変換。直した記述: 発火するコマンド (`get` ではなく `cat`)。

## 記録の監査から移したもの (2026-12-10)

- [163](done/163-chore-entry-parity-audit-low-findings-and-rejections.md): 長さ 0 の byte-range lock を断る判断が CLI にしか無い (`ByteRangeLock.validateOptions` の `guard length > 0`。ライブラリの `withFileLock` は受け付ける)。
  offset + length のあふれを直すとき、`withFileLock` の doc に長さ 0 の意味を書き、CLI の検査の理由をコメントに書く。Samba・Windows が長さ 0 をどう扱うかは未実測。
  ライブラリで断る案は採らない (MS-FSA では長さ 0 の lock は正当な操作とされた。条番号は引かれていない)。再提起するなら、Samba か Windows で長さ 0 の LOCK が拒否される実測か条文を添える

## 進捗

- [ ] `parseRange`
- [ ] `dateToFiletime`
