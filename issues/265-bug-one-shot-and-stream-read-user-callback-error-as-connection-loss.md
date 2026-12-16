# 265 (bug): one-shot の操作と session の stream が、利用側 callback の error を接続断として扱う

起票日: 2026-12-16
関連: [262](done/262-bug-watch-callback-error-triggers-reconnect.md)

## 概要

262 は `SMBClientSession.withChangeNotifications` だけを直した。同じ仕組み (利用側 callback が投げた error を、型だけで接続断と分類する) が、one-shot の `withSession` と `SMBClientSession` の stream の読み出しにも残る。
262 の敵対的レビュー (opus、2026-12-16) の P2。main はコードの形を確かめた。実行での再現はしていない。

## 詳細

- `Sources/SMBee/SMBClientAPI.swift` の `withSession`: `operation` が投げた error が `isSMBConnectionLoss` なら、`oneShotConnectionLost` の警告を出し、再試行しないときは `SMBError.connectionLost(operation: operationName)` に置き換える。`operation` の中で走る利用側 callback (one-shot の `withChangeNotifications` の `onChange`・`withDirectoryStream` の `onEntry`・read の stream の `onChunk`) が投げた error もここに来る
- `Sources/SMBee/SMBClientSession.swift` の stream の読み出し 2 か所 (`progress.startedYielding, error.isSMBConnectionLoss` の枝): `onChunk` が投げた接続断の型の error を `SMBError.connectionLost(operation: "READ")` に置き換える
- 当たるのは `isSMBConnectionLoss` が真になる生の transport の失敗 (`SMBTransportError.connectionClosed`・`socketFailure`・`timedOut`) だけ。SMBee が包んだ `SMBError.connectionLost` は真にならず、そのまま返る (`isSMBConnectionLoss` の doc)
- 再試行は起きない (コードで確かめた): CHANGE_NOTIFY は `.never`、LIST は `onEntry` の前に `delivery.markStarted()`、READ と prefix の stream は `onChunk` の前に `progress.markYielding()` を呼ぶ。害は「利用者が投げた error が `connectionLost(operation:)` に置き換わる」と「偽の `oneShotConnectionLost` の警告 (`retry=false`)」 (読み合わせ。未実行)

### 発火条件

one-shot の `SMBClient.withChangeNotifications(host:…)` (と `SMBee.withChangeNotifications`) の `onChange` が、別の操作で受けた生の `SMBTransportError` を投げる。いちばんありそうなのは、callback の中で別の操作を `SMBOperationDeadline` で包み、`timedOut` を受けて投げる形。呼び出し側は自分の error ではなく `connectionLost(operation: "CHANGE_NOTIFY")` を受け取る。`smbcli watch` の `onChange` は JSON の encode の error しか投げないので当たらない

## 対応方針

1. 先に、各入口で callback が接続断の型の error を投げたとき、その error がそのまま返り、警告が出ないことを見るテストを書いて赤を見る
2. 262 の `SMBWatchCallbackFailure` を利用側 callback 全般の印 (例: `SMBUserCallbackFailure`) にして、callback を渡す所で包み、`withSession` と stream の catch の先頭で解く。包みが利用者に漏れないこと (解く所を通らずに公開の API から出る経路が無いこと) を、包む所と解く所を数えて確かめる
3. `Sources/SMBee` を変えるが wire は変わらないので smoke は対象外。push の後に `bin/ci/verify-agent-push`

## 関連ファイル

- `Sources/SMBee/SMBClientAPI.swift` (`withSession`)、`Sources/SMBee/SMBClientSession.swift` (`withChangeNotifications`・stream の読み出しの catch)

## 反証レビュー (2026-12-16、opus の read-only サブエージェント 1 体)

P2 を直した: 最初の本文は発火の例に `SMBError.connectionLost` を挙げていたが、包まれた error は `isSMBConnectionLoss` で偽になり当たらない。生の `SMBTransportError` (とくに `timedOut`) に直した。P3 を直した: `smbcli watch` は当たらない、再試行が起きないことはコードで確かめた。崩せなかった主張: 当たる callback は `onChange`・`onEntry`・`onChunk` の 3 つで、session の側の 2 か所は `withReadStreamCore` と `withPrefixReadStream`、`invokeAsyncUserCallback` は error を包まない、ほかに同じことを扱う open な issue は無い
