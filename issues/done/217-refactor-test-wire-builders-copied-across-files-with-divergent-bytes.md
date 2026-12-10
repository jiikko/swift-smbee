# 217 (refactor): テストの wire の組み立て (handshake の応答・frame の分割) がファイルごとに写され、bytes と失敗の扱いが割れている

起票日: 2026-12-05

## 概要

`Tests/SMBeeTests` (88 ファイル) で、SMB の応答を組み立てる関数と、DirectTCP の frame を分ける関数が、共有の `SMBeeTestHelpers` (`SMBeeTestSupport.swift`) とは別に、ファイルごとに写されている。
写しどうしで bytes と失敗の扱いが違っていて、違いの一部は意図したものではない (NTLM の CHALLENGE の ServerChallenge が 16 byte の写しが 2 つあり、共有の negotiate の応答は SecurityBufferOffset を 1 つずれた位置に書く)。

test-helpers 監査 (2026-12-05。forge Minimum+) の発見。3 体が同じ写しを独立に報告した。監査は共通化していない (候補を挙げただけ)。

## 詳細

### A. handshake の応答 (negotiate・SESSION_SETUP・NTLM の CHALLENGE) の写し

- 共有: `SMBeeTestSupport.swift` の `SMBeeTestHelpers.makeNTLMChallengeMessage(targetInfo:)` ほか
- 写し: `SMBSessionSetupStatusTests.swift` (private の `makeNTLMChallengeMessage`)、`SMBClientCloseReconnectTestSupport.swift` (`SMBIssue102WireFixtures.makeNTLMChallengeMessage`)、`SMBeePerformanceRegressionTests.swift` (private の free function)、`SMBNegotiateValidationTests.swift` (type2 を手で組む)。`makeNTLMChallengeMessage` の定義は 4 つ (`func makeNTLMChallengeMessage` で grep)
- **意図していない差 1 (ServerChallenge が 16 byte)**: 共有は ServerChallenge に `hexBytes("0123456789abcdef")` (8 byte) を書く。`SMBSessionSetupStatusTests` の写しと `SMBIssue102WireFixtures` の写しの 2 つは `Array("0123456789abcdef".utf8)` (16 byte) を書く。8 byte 多いので後ろの欄がずれ、本番の `NTLM.parseChallenge` は、テストが Reserved のつもりで書いた 0 (40 の位置) を TargetInfo の欄として読み、TargetInfo を `[]` で返す (error にはならない)。
  テストが緑のままなのは、TargetInfo が空になると MsvAvTimestamp が無くなり、includeMIC が false になって、MIC の経路を通らないため。つまりこの 2 つの fixture を使うテストは、MIC つきの認証の経路を試していない
- **意図していない差 2 (SecurityBufferOffset を書く位置)**: 共有の negotiate の応答は SecurityBufferOffset を 116 の位置に書く。性能のテストの写しは 120 の位置に書く。本番の `SMBNegotiate.decodeResponse` は 120 から読むので、正しいのは性能のテストの写しで、共有が誤り (値の違いではなく、書く位置の違い。どちらに揃えるかの判断は要らない)。本番が今この値を使う場面が限られるので緑のまま

### B. DirectTCP の frame の分割の写し

- 共有: `SMBeeTestHelpers.unframed`。呼び出しは 131 回・18 ファイル (`unframed(` の grep の 136・19 は、定義と性能のテストの写しを含む)
- 複数の frame を分ける関数は 13 (反証レビューが数え直した): 共有の `unframed`、`SMBeePerformanceRegressionTests` の `unframed`、`m1Unframed` (`SMBeeWireCharacterizationTests`)、`m2Unframed` (`SMBeePendingResponseStateTests`)、`frames(from:)` (`SMBValidateNegotiateScriptTransport`)、`SMBNegotiateValidationTests` の `unframe`、`deadlineUnframe` と static の `unframe` (`SMBOperationDeadlineTests`)、`SMBPathSeparatorE2ETests` の `unframe`、`directTCPFrames` (`SMBClientCloseReconnectTestSupport`)、`outboundCommands` 3 つ (`SMBClientCloseReconnectRaceTests`・`SMBResourceLifecycleTests`・`SMBSessionSetupStatusTests`)。
  `smbPacketInDirectTCPStream`・`smbM4PacketInDirectTCPStream` は 1 つの packet を取り出す関数で、分割には数えない
- 途中で切れた入力の扱いが 4 通りある:
  - 範囲外の添字で trap する: 共有の `unframed`、性能のテストの写し
  - throw する: `m1Unframed`・`m2Unframed`・`frames(from:)`・`SMBOperationDeadlineTests` の static の `unframe`
  - 読めた分だけ返して打ち切る: `SMBPathSeparatorE2ETests` の `unframe`
  - 全部捨てて `[]` を返す: `directTCPFrames`
- 返す形も違う: `directTCPFrames` と `SMBOperationDeadlineTests` の static の `unframe` は、長さの 4 byte を含めて返す
- trap はテストのプロセスごと落ちるので、原因のテストが分かりにくい。131 回の呼び出しが通るのは trap する実装

### C. 写しが生まれる原因 (置き場)

共有の組み立ては protocol `SMBeeTestHelpers` の extension のメソッドとして置かれている。状態を持たない純粋な関数なのに、protocol に準拠した型のインスタンスからしか呼べない。
[done/119](119-refactor-split-smbclient-and-test-monoliths.md) の Phase 3c は、この置き方の理由を「他のテストファイルに同名の private の helper があり、free function にすると衝突するので protocol extension に置いた」と書いている。写しが先にあり、置き場はそれを避けて決まった (置き場が写しを生んだ、という順ではない)。
写しを持つクラスは今は準拠していないが、準拠を足せば共有を呼べる。static の文脈・fake の transport の中・free function からは、準拠を足しても呼べない。

## 対応方針

進める順 (どれも `Sources/SMBee` を変えないので smoke は不要。`make test` と `make lint-analyze` は回す):

1. **bytes の誤りを先に直す** (挙動が変わる commit。寄せる commit と分ける):
   - ServerChallenge が 16 byte の写し 2 つを 8 byte にする。直すと TargetInfo が読まれて MIC の経路に入るので、その fixture を使うテストの赤と緑を見る (赤になるものは、MIC つきの応答を fake が受けられるかを確かめる)
   - 共有の negotiate の応答の SecurityBufferOffset を 120 の位置に書く
2. **置き場を決める (ユーザー判断)**:

| 案 | 何が起きるか | 今から失われるもの・懸念 |
|---|---|---|
| a. protocol extension のまま、写しを持つクラスに準拠を足す | done/119 の置き方をそのまま保つ。クラスの中の写しは消せる | static の文脈・fake の中・free function からは引き続き呼べない。そこの写しは残る |
| b. 純粋な関数を名前空間の enum (例 `SMBTestWire`) か接頭辞つきの top-level の関数に移し、extension は転送だけにする (`SMBTestWireBytes.swift` と同じ置き方) | どの文脈からも呼べる | done/119 の置き方を改める。同名の private の free function が残っているファイルではそちらが先に選ばれるので、移す commit で同名の写しを全部消す必要がある (done/119 が避けた衝突そのもの)。同じ名前を extension と free function の両方に置くと、準拠した型の中では member が先に選ばれる |

   推奨は b (監査の 2 体)。
3. **正本を 1 つにする** (挙動を変えない commit): 足りない引数 (sessionId・securityMode・contexts・maxWrite) を正本に足し、写しを置き換える。共有の組み立ての出力を本番の decoder に通して欄を assert するテストを 1 本置く (1 の 2 つの誤りは、この検査があれば赤になっていた)。性能のテストの directory entry は [216](216-test-perf-fixture-directory-entry-unreadable-by-production-decoder.md) で先に直す
4. **frame の分割を throw する 1 関数に寄せる**: 先に、throw できない文脈 (fake の `send` の中・init) から呼ぶ箇所を数えて、throws にする影響を決める。`SMBPathSeparatorE2ETests` の打ち切りと `directTCPFrames` の `[]` が、途中の frame を許す意図かを確かめてから揃える。長さの 4 byte を含めて返す 2 つは、呼び出し側がその形を前提にしているかを読む。寄せ先は本番の `DirectTCPFraming` を使わず、4 byte の big-endian の長さを自分で読む実装にするかを先に決める (本番の framing を使うと、自分で作ったものを自分で読む検査になる)。壊れた入力で throw することの自己検査を 1 本足す
5. **寄せた後の再発防止** (寄せが済んでから): helper のファイルの外での `framed`・`unframed`・`makeNTLMChallengeMessage` の定義を落とす SwiftLint の custom rule。名前を変えれば通る字句の検査なので、何を検出しないかを rule に書く。2 の b (どこからでも呼べる置き場) の方が再発防止としては強い

## 関連

- [216-test-perf-fixture-directory-entry-unreadable-by-production-decoder.md](216-test-perf-fixture-directory-entry-unreadable-by-production-decoder.md)
- [202-perf-create-response-attributes-discarded-then-requeried.md](202-perf-create-response-attributes-discarded-then-requeried.md): CREATE の応答の fake が 8 か所にある件 (こちらに数えない)。→ 202 で一部解消 (2026-12-09): `makeSMB2CreateResponse` に寄せた。`SMBClientCloseReconnectTestSupport.swift` の 3 か所は header の credits・FileId の作り方が違うので寄せていない
- [done/119-refactor-split-smbclient-and-test-monoliths.md](119-refactor-split-smbclient-and-test-monoliths.md): テストの support の分割と置き方の決定
- [220-chore-test-helpers-audit-low-findings-and-rejections.md](../220-chore-test-helpers-audit-low-findings-and-rejections.md): 寄せないと決めた範囲

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

反映した指摘: 16 byte の写しの 2 つ目の特定 (`SMBIssue102WireFixtures`) と、緑のままになる理由 (MIC の経路を通らない)。SecurityBufferOffset は値でなく書く位置の差で、共有が誤り。共有の `unframed` は throw せず trap する。分割の関数は 13 で、扱いは 4 通り (「定義は 5 つ」「本文に書いた分割」は誤りだった)。呼び出しは 131 回・18 ファイル。C の因果の向き (done/119 の記録では写しが先)。
崩せなかった主張: `makeNTLMChallengeMessage` の定義が 4 つあること、共有が protocol extension に置かれていること。
実行では確かめていない (コードの読み合わせ): 1 を直したときに赤になるテストの数。

## 進捗

- [x] 1: 16 byte の写し 2 つと SecurityBufferOffset の位置を直す (test(wire): NTLM の CHALLENGE の写し 2 つの ServerChallenge を 8 byte に、共有の negotiate 応答の SecurityBuffer を 120 の位置に直す)。
  どちらの fixture の TargetInfo も AvId 7 (MsvAvTimestamp) を持つので、直した後は MIC つきの経路に入る。Linux container の unit 全体は 1213 本・failures 0 で、赤になったテストは無かった (2026-12-10)
- [x] 2: 置き場は案 b。ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った (ユーザー自身の決定ではない)。
  レビューで崩れたのは「extension は転送だけ」の部分: Swift の転送は default の値を引き継がないので、default を写すと値が 2 か所に分かれる。
  そこで、default を持たない組み立て (`hexBytes`・`makeNTLMChallengeMessage`・`smb2QueryDirectoryResponse`・`framed`・`unframed`) は extension に転送を残し、
  default を持つもの (`negotiateResponse`・`appendContext`・`sessionSetupSuccessResponse`・`smb2TreeConnectResponse`・`makeDirectoryEntry`。同じ組の `sessionSetupChallengeResponse` も) は転送を置かずに `SMBTestWire.x(...)` と修飾して呼ぶ。
  案 a は perf の 2 クラスに準拠を足すと、修飾なしの 56 か所の呼び出しが bytes の違う共有の member に知らせずに移るので採らない (member が top-level より先に選ばれる)
- [x] 3 (一部): handshake の正本を 1 つにした (refactor(test): 状態を持たない wire の組み立てを SMBTestWire に移し、bytes が同じ写しを消す)。
  bytes が共有と同じ写しを perf・`SMBSessionSetupStatusTests`・`SMBIssue102WireFixtures`・`SMBNegotiateValidationTests` から消した。
  残した写し (bytes か引数が違う): perf の negotiate 応答 (`performanceNegotiateResponse` に改名。MaxWriteSize 65_536)・`smb302NegotiateResponse`、
  `SMBSessionSetupStatusTests` と `SMBIssue102WireFixtures` の `negotiateResponse()` (120 の位置に SecurityBufferOffset を書かない)、
  `SMBNegotiateValidationTests` の negotiate 応答と SESSION_SETUP の成功応答 (securityMode・serverGuid・contexts・署名の flag を取る)。
  unit 全体は 1213 本・failures 0 (refactor の前と同じ)。等価の根拠はテストの本数と結果だけで、bytes を比べる検査は無い。
  残り: 共有の組み立ての出力を本番の decoder に通して欄を assert するテスト (下の 3b)
- [x] 3b: 共有の組み立ての出力を本番の decoder に通すテスト (refactor(test): direct TCP の frame を分ける写し 7 つを SMBTestWire.unframed に寄せ、共有の組み立てを本番の decoder で読み戻す)。
  `SMBTestWireTests` に、negotiate (3.0.2 と 3.1.1)・SESSION_SETUP の challenge・TREE_CONNECT・QUERY_DIRECTORY を本番の decoder で読み戻すテストを置いた。
  1 の 2 つの誤りを戻す変異で赤を見た: SecurityBuffer を 116 / 118 に戻すと unit 全体で negotiate のテスト 1 本だけが赤。
  ServerChallenge を 16 byte の ASCII に戻すと challenge のテストが赤 (unit 全体では `SMBNTLMTests` が force unwrap で process ごと落ちるので suite を絞って見た)。
  本番の negotiate の decoder は SecurityBufferOffset を読まないので、その位置は MS-SMB2 §2.2.4 の offset で bytes を読んで見ている
- [x] 4: frame の分割を寄せた (同じ commit)。`SMBTestWire.unframed` に、途中で切れた入力で `SMBCodecError.truncated` を投げる guard を足し、
  同じ形 (長さを読んで payload だけを返す・throws) の写し 7 つ (m1Unframed・m2Unframed・`SMBValidateNegotiateScriptTransport.frames(from:)`・
  `SMBNegotiateValidationTests.unframe`・deadlineUnframe・2 つの outboundCommands) を寄せた。command の列は `SMBTestWire.commands` に置いた。
  寄せずに残した 4 つ (形が違う): `directTCPFrames` (`SMBContinuationScriptTransport.init` から呼ぶ。throw しない・header ごと返す・壊れたら `[]`)、
  `SMBOperationDeadlineTests` の `unframe` (header ごと返す)、`SMBPathSeparatorE2ETests.unframe` (lock の中の計算から呼ぶ。throw しない・途中の frame で打ち切る)、
  `SMBUnsentRequestActivationTests.unframe` (1 frame だけ)。
  長さは本番の `DirectTCPFraming.length` で読む (自分で読む実装にしない)。理由: 読むのは 3 byte の big-endian と reserved の 0 だけで、自分で書くと本番の式の写しが 1 つ増える (185 と同じ形)。
  本番の framing と対称な誤りはこの検査では捕まらない。捕まえるのは E2E (実サーバ) の smoke。
  unit 全体は 1219 本・failures 0
- [x] 5: 再発防止 (test(lint): テストの frame と NTLM CHALLENGE の組み立ての写しを、SMBTestWire の外で定義させない)。
  SwiftLint の custom rule `no_copied_test_wire_frame_builders`。別の名前の写しは検出しない (rule のコメントに書いた)。
  fixture は expect 2・clean 2。regex を狭める変異で `make test-lint-rules` が赤
- 検証: `make lint` は 165 ファイルで違反 0。`make lint-analyze` はこの Mac で回せないので CI の swiftlint-analyze に任せる (関数を消したので unused_declaration を見る)
- 2026-12-10 反証レビュー (opus の read-only サブエージェント 1 体。範囲は 212・213・216・217 の commit 全体): P1・P2 なし、P3 5 件。全部直した (test(lint): 反証レビューの P3 を直す)。
  直したもの: lint の regex が generic つき・backtick の名前を通していた / fixture に framed の expect、コメントと文字列の clean、212 の `@_private` の expect が無かった /
  download の skip のテストが最後の action しか見ていなかった / rule のコメントに、closure の変数・`SMBeeTestSupport.swift` の中の写し・negotiate の応答の写しを検出しないと書いた。
  未確認で残したもの: 213 で消した cancel のテスト 2 本は署名つきの transport を通していた。署名つきの session の cancel を別のテストが見ているかは確かめていない (cancel の wire の形は署名の有無で変わらない)。
  壊せなかったもの: 寄せた 7 か所の挙動 (旧の 4 つは途中で切れた入力で trap していたのが throw になっただけ)、消した写しと共有版の bytes、`whenExhausted` を渡さない既存の呼び出しの挙動
