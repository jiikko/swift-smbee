# 257 (test): テストが decode した値を force unwrap し、退行で test の process ごと落ちる

起票日: 2026-12-10

## 概要

本番のコードが作った値 (NTLM の AUTHENTICATE・AV pair・`SMBCredential`) を、テストが force unwrap や検査しない添字で読んでいた。
本番が退行すると、そのテストは assert の失敗にならず、trap で XCTest の process ごと落ちる。落ちた後のテストは走らず、結果が出ない。

起きたこと: 217 で CHALLENGE の fixture をわざと 16 byte の ASCII に壊し、unit 全体を回したとき、
`SMBNTLMTests.swift` の `avPairs.first { $0.id == 6 }!` が
`Fatal error: Unexpectedly found nil while unwrapping an Optional value` で落ちた。suite を絞らないと赤を読めなかった。

## 対象 (同じ仕組みを全部数えた結果)

テストの中の force unwrap は 25 行あった (最初の grep は `! }` の形を拾わず、反証レビューが `.first!` と `baseAddress!` 2 行を足した)。全部を読んで分けた。

| 箇所 | 形 | 扱い |
|---|---|---|
| `SMBNTLMTests.testNTLMType3MICPathUpdatesExistingRequiredAVPairsWithoutDuplicates` | `avPairs.first { $0.id == 6 }!` と `readUInt32LE(…value, at: 0)` | 直した (`?.value` を配列ごと比べる。隣の id 9・10 の行と同じ形) |
| `SMBIoctlCodecTests.testDfsReferralCacheKeySeparatesCredentialIdentities` | `try? SMBCredential(ntHash:)` の後の `!` | 直した (`try` にする) |
| `SMBTestTransportTests.testInMemoryTransportSupportsConcurrentSendAndReceive` | `transport.receive(maxLength: 1).first!` (本番の `InMemoryTransport` は入力が尽きると `[]` を返す) | 直した (`XCTUnwrap`) |
| テストの helper `readSecurityBuffer` (`SMBTestWireBytes.swift`) | header の length / offset を確かめずに添字で切る。helper の外の呼び出しは 11 か所 (NTLM 2・SessionSetupSecurity 7・facade 2) で、どれも本番が組んだ message を読む | 検査して `SMBCodecError.truncated` を throw する 1 本にまとめた (`readValidatedSecurityBuffer` を消した) |
| `SMBSessionSetupSecurityTests.testMSNLMPSection424NTLMv2SessionKeyExchangeRegressionVector` | NT response の offset を `readUInt32LE` で読み、自分で配列を切る | `readSecurityBuffer(…, at: 20).prefix(16)` にした (下の m4 で見つけた) |
| `UUID(uuidString: "…")!` (9 行)・hex の `UInt8(…, radix: 16)!` と `Int(lengthField)!` (3 行) | リテラルの fixture を parse する | 残す。本番の退行では nil にならない |
| `record!`・`session!` (7 行) | weak 参照のテストが、わざと nil にする局所の変数 | 残す |
| `POSIXLoopbackTestSupport.swift` の `buffer.baseAddress!` (2 行) | loop の条件で buffer は空にならない | 残す |
| `SMBUnsentRequestActivationTests` の `"record.transferOwner!…"` | 文字列の中の `!` | 対象外 |

## 確かめたこと (Linux, Swift 6.2.4)

suite は `SMBNTLMTests|SMBIoctlCodecTests|SMBeeFacadeTests|SMBSessionSetupSecurityTests` (67 本)。baseline は 67 本・失敗 0。
本番の実装をわざと壊した 4 通り (m1〜m4) のどれでも 67 本を走り切り、赤は assert の失敗か throw として出た (trap は 0)。

| `Sources/SMBee/NTLM.swift` の壊し方 | 結果 |
|---|---|
| m1: `makeMICCompatibleTargetInfo` の case 6 で、`hasFlags = true` にしたまま pair を書かない | `…UpdatesExistingRequiredAVPairsWithoutDuplicates` だけが赤 (3 件。121 行目は `nil` と期待値の差) |
| m2: case 6 の flags を 2 byte で書く | 同じテストだけが赤 (`[3, 0]` と `[3, 0, 0, 0]` の差) |
| m3: `SMBCredential.init(ntHash:)` の長さの検査を 32 にする | `testDfsReferralCacheKeySeparatesCredentialIdentities` と `testNTLMv2CredentialCanUseNTHashInsteadOfPassword` が throw で赤 |
| m4: `makeType3` が NT response の security buffer の offset を 4096 ずらして書く | 17 本が赤 (NTLM 2・SessionSetupSecurity 3・facade 12)。facade は fake の server が `SMBTestWireBytes` で AUTHENTICATE を読む |
| m5: `Sources/SMBee/SMBTransport.swift` の `InMemoryTransport` が 1 byte 多く取る (`min(maxLength + 1, …)`) | `SMBTestTransportTests` (7 本) を走り切り、`testInMemoryTransportSupportsConcurrentSendAndReceive` が `XCTUnwrap` の失敗 64 件で赤。baseline は 3 回とも緑 |

m4 は、helper をまとめた最初の形で回すと `testMSNLMPSection424…` が `Array index is out of range` で落ちた。上の表の 4 行目を直してから回し直した結果が表の値。

## lint で止めない理由

SwiftLint の `force_unwrapping` は採らない。理由は 2 つ。

- 残す 14 行 (リテラルの parse 12・`baseAddress!` 2) と weak 参照のテストの 7 行は、本番の退行では trap しない。`// swiftlint:disable:next` で外せる数だが、rule は「本番が作った値か」を見分けないので、外す行を増やすだけになる
- 本番の退行でテストが trap する形は `!` だけではない。`readUInt16LE` / `readUInt32LE` と配列の直接の添字も同じように落ちる (下の「範囲の外」)。`!` だけを止めても、この issue の失敗の形は閉じない

今回止めたのは、security buffer を helper で読む経路だけ (検査せずに切る helper を消した)。
再提起の条件: 本番の退行で、テストの `!` がもう一度 process を落としたとき。そのときは `try?` の直後の `!` を拾う custom rule と、テストの `!` を `XCTUnwrap` に寄せる案を比べる。

## 範囲の外 (未着手)

本番の出力を添字で直接読むテストは他にもある。たとえば `SMBDirectoryListingTests.swift` の frame の length の読み取りと、`SMBPathSeparatorTests.swift` の CREATE の name。
`readUInt16LE` / `readUInt32LE` も範囲を確かめない。これらが本番の退行で trap するかは確かめていない (未確認)。

## 進捗

- [x] force unwrap 3 か所と、検査しない security buffer の読み取り 12 か所 (helper 経由 11・手で切る 1) を直す
- [x] 実装を m1〜m5 の形で壊し、trap せずに赤になることを確かめる
- [x] 反証レビュー (opus): 素通りは反証できず。取りこぼし 1 件 (`.first!`)・件数の誤り 2 件・lint の節の言い過ぎ 1 件を直した
- [x] unit 全体 (Linux, Swift 6.2.4): 1219 本・skipped 32・失敗 0。`make lint`: 165 ファイルで違反 0
