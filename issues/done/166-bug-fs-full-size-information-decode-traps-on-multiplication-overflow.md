# 166 bug: FILE_FS_FULL_SIZE_INFORMATION の decode が掛け算の overflow で trap する

起票日: 2026-12-05
関連: [138](../138-bug-dcerpc-bind-ack-traps-on-short-input-unchecked-le-readers.md), [145](../145-bug-range-and-filetime-boundary-values-trap.md), [169](../169-chore-security-audit-low-findings-and-rejections.md)

## 概要

security 監査 (2026-12-05。forge Minimum+) の発見 (swiftui-test-expert が挙げ、architecture-reviewer が実コードで確かめた)。
`SMB2QueryInfo.decodeFullSizeInformation` (`Sources/SMBee/SMB2ReadCodecs.swift`) は、サーバが返した
`TotalAllocationUnits` / `CallerAvailableAllocationUnits` (UInt64) に `SectorsPerAllocationUnit × BytesPerSector` を `*` で掛ける。
Swift の `*` は overflow で trap するので、積が 2^64 を超える値を返すサーバは client のプロセスを落とせる。

- `sectorsPerAllocationUnit * bytesPerSector` (UInt32 どうしを UInt64 で掛ける) は overflow しない (最大でも 2^64 未満)
- `totalAllocationUnits * bytesPerAllocationUnit` と `callerAvailableAllocationUnits * bytesPerAllocationUnit` の 2 つが overflow しうる

## 発火条件

- 呼び出し元は `SMBSession.queryFilesystemFullSizeInfo` (→ `SMBee.volumeInfo`・`smbcli df` など、容量を問い合わせる経路)
- 悪意のあるサーバか壊れたサーバが、例えば `TotalAllocationUnits = 2^63`・`SectorsPerAllocationUnit = 8`・`BytesPerSector = 512` を返す
- 経路はサーバ自身のほか、応答を差し替えられる中間者も含む: 鍵の無い session (guest・匿名) と、署名の鍵があってもサーバが署名を必須にしていない session
  ([165](165-security-signed-session-accepts-unsigned-response-without-signing-required.md))。暗号の鍵がある session では書き換えられない
- エラーにならずプロセスが落ちる。ライブラリを組み込んだアプリ (obaket) では、容量の表示のためにアプリごと落ちる
- 実行では再現していない (コードを読んで導いた)

## 対応方針

`multipliedReportingOverflow(by:)` で掛け、overflow したら `SMBCodecError.invalidValue` を投げる (サーバの値が表せないことを呼び出し側へ返す)。
`UInt64.max` に丸める案もあるが、誤った容量を正しい値のように見せるので採らない方を推す。

同じ形 (サーバの値どうしの `*`) は、`rg` で `Sources/SMBee` を引いた範囲ではこの関数の 3 行だけだった (母集合: `read…LE` の結果に `*` を掛ける行。
オフセットの `+` は数えていない。反証レビューが `*` の全部と `readUInt64LE` の使用箇所から探し直しても他に無かった。DCERPC の `Int(actualCount) * 2` などは 64 bit では overflow しない)。decoder の中の算術を lint で拾う案は、オフセットの `+` が多く誤検出で埋まるので採らない (169 に記録)。
done/011 (encoder の UInt16 への cast) と 145 (`--range` と FILETIME) はこの箇所を含んでいない。

## テスト

- unit (`SMBFileInfoCodecTests`): 積がちょうど 2^64 になる入力と 2^64 − 1 に収まる入力。前者は `invalidValue`、後者は値が返る
- `*` に戻す変異はプロセスが落ちる (赤ではなく実行の中断になる) ので、overflow の検査を外して丸める形の変異で赤を確かめる
- codec を変えるので `make test` の後に `bin/e2e/container-samba.sh` を回す (正常な値で `df` が通ること)

## 進捗

- 2026-12-05: [165](165-security-signed-session-accepts-unsigned-response-without-signing-required.md) で解消 (継続): 署名の鍵がある session は、サーバが署名を必須にしているかに関わらず
  応答の署名を確かめるようになった。中間者が応答を差し替えられるのは鍵の無い session (guest・匿名) だけになる。サーバ自身が返す経路は残るので、この issue は継続
- [x] 修正とテスト
- [x] push と verify-agent-push (4233d83 で rc=0。2026-12-05)

## 結果 (2026-12-05)

commit `fix: FILE_FS_FULL_SIZE_INFORMATION の容量の掛け算が overflow したら断る (issue 166)` と `fix: FILE_FS_FULL_SIZE_INFORMATION の負の単位数も断る (issue 166)`:
- `SMB2QueryInfo.decodeFullSizeInformation` は、単位数 × 1 単位のバイト数を `byteCount(units:bytesPerUnit:field:)` で掛ける。`multipliedReportingOverflow` で溢れたら
  `invalidValue("FILE_FS_FULL_SIZE_INFORMATION <field> x bytes per allocation unit exceeds UInt64")`。丸めない (対応方針どおり)
- 単位数は MS-FSCC では符号付きの 64 bit なので、`Int64.max` を超える値 (負) も `invalidValue("... <field> is negative")` で断る。1 単位 = 1 バイトのとき、溢れないまま 2^63 を超える偽の容量になっていた (反証レビューの P3)
- 1 単位のバイト数 (UInt32 × UInt32 を UInt64 で掛ける) は溢れない

テスト: `SMBFileInfoCodecTests.testFileFsFullSizeInformationRefusesNegativeOrOverflowingCounts` (4096 バイト / 単位で 2^52 − 1 単位は通り 2^52 単位は断る、
1 バイト / 単位で `Int64.max` は通り `Int64.max + 1` は断る。total と available の両方)。
変異 (mutate-verify): 溢れの guard を常に通すと red、符号の guard を常に通すと red。正常な値の E2E は `SMBeeE2ETests` の volumeInfo と smoke の `df` (push の後の CI)。

反証レビュー (opus を 2 周):
- 1 周目: 壊せなかった。採った: P3 (符号付きの値) → 上の 2 つ目の commit
- 2 周目: 壊せなかった (正当なサーバで成功から失敗に変わるのは 1 単位 0 バイトのときだけで、単位数が負なのは仕様違反)。記録だけ:
  - doc comment に MS-FSCC の条番号が無い: レビュワーは 2.5.4 と記憶で挙げたが、手元で条文を開けていない (MS-FSA / MS-FSCC の節ページは WebFetch で取れなかった)。確かめていない番号は書かない
  - 同じく符号付きの EndOfFile・AllocationSize を、符号を確かめずに `readUInt64LE` で読む箇所が残る (`decodeFileInfo` の周辺・QUERY_DIRECTORY の解析)。
    最上位の bit が立つと巨大なサイズとして stat・一覧に出るが、`Int(...)` などへの変換で落ちる経路は見つからなかった (レビュワーの grep)。表示だけの問題なので、この issue では扱わない
