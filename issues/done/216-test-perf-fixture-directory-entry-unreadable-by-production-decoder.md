# 216 (test): 性能テストの directory entry の fixture を本番の decoder が読めず、list が 0 件でも緑になる

起票日: 2026-12-05

## 概要

`Tests/SMBeeTests/SMBeePerformanceRegressionTests.swift` は、応答を組み立てる関数を共有の `SMBeeTestHelpers` から使わず、ファイルの中に private で写している。
そのうち `makeDirectoryEntry` が作る entry は固定部が 64 byte で、本番の decoder (entry 1 つに 104 byte 以上を要求する) が読めない。
これを使う `testPersistentSessionReusesNegotiationSessionSetupAndTreeConnect` は `_ = try await session.list(path: "")` と結果を捨て、送った command の数だけを assert するので、`list` が 0 件を返していても緑になる。command の数の期待値も、0 件で終わった列 (2 回目の QUERY_DIRECTORY が出ない) を固定している。

test-helpers 監査 (2026-12-05。forge Minimum+) の発見。**実行では確かめていない** (コードの読み合わせ)。性能の gate には影響しない (下の「gate との関係」)。

## 詳細

### 該当箇所

- `SMBeePerformanceRegressionTests.swift` の private の `makeDirectoryEntry(name:isDirectory:fileSize:nextOffset:)`: NextEntryOffset (4)・FileIndex (4)・時刻 4 つ (32)・EndOfFile (8)・AllocationSize (8)・FileAttributes (4)・FileNameLength (4) の 64 byte の後に、すぐ名前を書く。EaSize・ShortNameLength・ShortName・FileId が無い。呼ぶのは `testPersistentSessionReusesNegotiationSessionSetupAndTreeConnect` の 1 か所で、entry は "a.txt" の 1 件 (64 + UTF-16 の 10 = 74 byte)
- 本番の decoder: `Sources/SMBee/SMB2ReadCodecs.swift` の `SMB2QueryDirectory.decodeResponse` の loop は `data.count - entryOffset >= 104` のあいだ回り、名前は `entryOffset + 104` から読む。74 byte では 1 回も回らず、error なしで空の配列を返す
- `Sources/SMBee/SMBClient.swift` の directory の列挙は `guard !entries.isEmpty else { return }` で終わるので、2 回目の QUERY_DIRECTORY は送られない。fixture に用意した次の応答 (これ以上ファイルは無い、の status) は、別の要求の応答として読まれるか、使われずに残る (反証レビューの報告。どちらになるかは messageId の対応を確かめていない)
- 共有の `SMBeeTestHelpers.makeDirectoryEntry` (`SMBeeTestSupport.swift`) は 104 byte の形 (FileId を 96、名前を 104 の位置に書き、nextOffset に合わせて padding する。反証レビューが読んだ)
- 同じファイルの private の関数は 37 件。うち応答の組み立ては 15 (共有と同じ名前が 12、共有に無いものが `smb302NegotiateResponse`・`performanceValidateNegotiateResponse`・`negotiateContext` の 3)。`framed`・`unframed` を足して 17 (反証レビューが数え直した)

### このテストが守っていないもの

- `list` が entry を読めること (0 件でも緑)
- persistent session で `list` を呼んだときの、本当の command の列 (entry のある応答の後に、2 回目の QUERY_DIRECTORY が出る)

本番の側で、104 byte に満たない余りを error にせず 0 件として返すことの是非は、この issue では扱わない (wire の挙動の変更で、smoke の対象になる。必要なら別に起票する)。

### gate との関係 (反証レビューで直した)

最初の本文は「fixture を直すと性能の gate が赤になりうる」と書いたが、誤りだった。`bin/ci/compare-resource-performance` が比べるのは `read_stream` と `write_stream` の値だけで、それを出すのは `SMBeeResourcePerformanceTests`。このテストは時間を測らず、command の数を assert するだけなので、fixture を直しても gate の値は変わらない。
`docs/testing.md` の「master と同じ条件」は、`PerformanceInMemoryTransport` の同期の読み出しについての記述で、応答の bytes の話ではない。

## 対応方針

1. fixture を 104 byte の形に直す (共有の `makeDirectoryEntry` を使う)。`list` の戻りが 1 件で名前が "a.txt" であることを assert する
2. command の数の期待値を、直した後の列に合わせて見直す (QUERY_DIRECTORY の回数が変わるはず)。変わる数を先に予測してから直し、予測と合うことを見る
3. private の写しを共有の組み立てへ置き換える変更 (挙動は変えない) は [217](../217-refactor-test-wire-builders-copied-across-files-with-divergent-bytes.md) で行い、1・2 と commit を分ける
4. `SMBeeNetworkPerformanceE2ETests` は、古い commit へ写して使う harness なので対象外

`Sources/SMBee` は変えないので smoke は不要。`make test` を回す。

## 関連

- [217-refactor-test-wire-builders-copied-across-files-with-divergent-bytes.md](../217-refactor-test-wire-builders-copied-across-files-with-divergent-bytes.md): 写しの全体
- [196-bug-performance-network-step-swallows-swift-test-exit-status.md](../196-bug-performance-network-step-swallows-swift-test-exit-status.md): 性能の workflow の偽の緑 (別の件)

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 1 件を反映した: gate が赤になりうるという主張は成り立たない (このテストは計測していない)。崩せなかった主張: `list` が 0 件を返すこと、呼び出しが 1 か所で戻り値を捨てること、共有の `makeDirectoryEntry` が 104 byte の形であること。足した記述: 2 回目の QUERY_DIRECTORY が出ないこと、17 関数の内訳。

## 進捗

- [x] fixture の修正と件数の assert (test(perf): persistent session の list の fixture を本番の decoder が読める directory entry にし、件数と QUERY_DIRECTORY の回数を見る)。
  `SMBTestWire.makeDirectoryEntry` (104 byte の形) に替え、`list` が "a.txt" の 1 件を返すことを assert した
- [x] command の数の期待値の見直し: QUERY_DIRECTORY の回数を assert に足した。直す前は 1 回、直した後は 2 回と予測し、
  元の 64 byte の写しを戻す変異で `[]` と `1` (assert 2 つが赤)、戻すと緑 (7 本・failures 0) を Linux container で見た (2026-12-10)。
  fixture の応答の列 (messageId 11 の noMoreFiles と 12 の CLOSE) は、もとから直した後の列に合っていたので変えていない
- [x] 写しの置き換え: 217 の refactor(test): 状態を持たない wire の組み立てを SMBTestWire に移し、bytes が同じ写しを消す で、
  perf のファイルの写しのうち bytes が共有と同じもの (hexBytes・NTLM・SESSION_SETUP 2 つ・TREE_CONNECT・QUERY_DIRECTORY・framed・unframed) を消した。
  negotiate の応答は MaxWriteSize が 65_536 の別の fixture なので `performanceNegotiateResponse` に改名して残した
