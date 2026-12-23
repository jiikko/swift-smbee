# 0333 (refactor): 応答の検証を `SMBResponseValidator` に出す (0326 の候補 4)

起票日: 2026-12-23

> 順番: [121](121-refactor-smbsession-state-collaborators.md) の候補 3 の S5 の後に、その S6 として行う。[0326](0326-refactor-extract-domains-from-large-types.md) の「子 issue」に、全体の順を書いた。

## 概要

サーバの応答を受け取る前に行う検証を、`SMBSession` から型に出す。まとまりは 7 メソッド・321 行で、どれも同期で、actor の状態を書き換えない。
出すのはそのうち 4 つ・276 行 (`validateResponseSlice`・`validateResponseHeader`・`verifyTransformResponseSessionId`・`splitResponseChain`)。121 の候補 3 の設計で決めた。
親は [0326](0326-refactor-extract-domains-from-large-types.md)。型の大きさの計測・候補を選んだ理由・共通の進め方と受け入れ条件は、親に書いてある。

出すと、検証が状態を書かないことをコンパイラが守れる。応答 1 つの検証は、session なしでテストできる。
変わる理由は分かれず、検証は既に 1 か所にあるので、探す範囲は狭くならない。

- READ / WRITE の経路: 受信の frame ごと
- 危険: 中

## 121 の候補 3 が先に要る理由

[121](121-refactor-smbsession-state-collaborators.md) は、応答の照合を候補 3 の範囲に入れ、`validateResponseSlice` の 2 段の確定を表せる API を候補 3 の難所に挙げている。先に境界を決めると、作り直しになりうる。そこで、候補 3 と同じ設計の中で境界を決める。

- 121 の候補 3 の S5 より先に出すと、S5 までの変更のたびに、値の写しを作る所を書き直すことになる
- 応答ごとに通る所を変えるので、性能の計測も要る

## actor に残すもの

- `validateResponseFrame`・`validateResponseChain`・`logReceivedResponseHeader`
- テスト用の `responseSliceValidatedHookForTesting`

これも 121 の設計による。設計は S1 の前のコードを読んだものなので、始めるときに、S5 の後のコードで確かめ直す。

## 保つこと

- 要求を引けない応答も、署名を検証してから捨てる (検証に落ちれば接続を切る)。先に捨てると、テストが 2 本落ちる (`testAResponseForNoRequestWithAWrongSignatureEndsTheConnection`・`testCleanupDispatchSignatureFailureClosesTransportAndClearsLedger`)
- 検証に渡す値には、要求の表 (121 の S5 で作る `SMBWireRequestTable`) にある `finalSeen` と、同じ chain の途中の状態 (`asyncId`・`pendingCount`・`finalSeen`) を別の欄で入れる。1 つの欄にすると、同じ compound の中の重複を断れず、`testDuplicateFinalCompoundRejectsBeforeAnyGrantOrCallerCompletion` が落ちる見込み
- chain を要素に分ける `splitResponseChain` を外へ出すと、壊れた chain で途中までの `[wire] recv` の行が消えうる。`private` の型 4 つ (`SMBPendingResponseSendPhase`・`SMBValidatedResponseEffect`・`SMBResponseSlice`・`SMBResponseCorrelationState`) は internal になる

## 受け入れ条件

[0326](0326-refactor-extract-domains-from-large-types.md) の「受け入れ条件」にある共通の 3 つを当てる。この候補だけの条件は、境界を決めるときに書く。
