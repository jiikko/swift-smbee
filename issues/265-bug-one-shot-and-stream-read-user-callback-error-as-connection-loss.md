# 265 (bug): one-shot の操作と session の stream が、利用側 callback の error を接続断として扱う

起票日: 2026-12-16
関連: [262](262-bug-watch-callback-error-triggers-reconnect.md)

## 概要

262 は `SMBClientSession.withChangeNotifications` だけを直した。同じ仕組み (利用側 callback が投げた error を、型だけで接続断と分類する) が、one-shot の `withSession` と `SMBClientSession` の stream の読み出しにも残る。
262 の敵対的レビュー (opus、2026-12-16) の P2。main はコードの形を確かめた。実行での再現はしていない。

## 詳細

- `Sources/SMBee/SMBClientAPI.swift` の `withSession`: `operation` が投げた error が `isSMBConnectionLoss` なら、`oneShotConnectionLost` の警告を出し、再試行しないときは `SMBError.connectionLost(operation: operationName)` に置き換える。`operation` の中で走る利用側 callback (one-shot の `withChangeNotifications` の `onChange`・`withDirectoryStream` の `onEntry`・read の stream の `onChunk`) が投げた error もここに来る
- `Sources/SMBee/SMBClientSession.swift` の stream の読み出し 2 か所 (`progress.startedYielding, error.isSMBConnectionLoss` の枝): `onChunk` が投げた接続断の型の error を `SMBError.connectionLost(operation: "READ")` に置き換える
- 再試行は `retry` の指定 (`.never`) と、渡し始めた後は再試行しない守り (`hasDeliveredData`) で止まる見込みなので、害は「利用者が投げた error が別の error に置き換わる」と「偽の `oneShotConnectionLost` の警告」 (どちらも読み合わせ。未実行)

### 発火条件

one-shot の `SMBClient.withChangeNotifications(host:…)` (と `SMBee.withChangeNotifications`・session を持たない `smbcli watch`) の `onChange` が、別の session の操作で受けた `SMBError.connectionLost` や `SMBTransportError.connectionClosed` を投げる。呼び出し側は自分の error ではなく `connectionLost(operation: "CHANGE_NOTIFY")` を受け取る。

## 対応方針

1. 先に、各入口で callback が接続断の型の error を投げたとき、その error がそのまま返り、警告が出ないことを見るテストを書いて赤を見る
2. 262 の `SMBWatchCallbackFailure` を利用側 callback 全般の印 (例: `SMBUserCallbackFailure`) にして、callback を渡す所で包み、`withSession` と stream の catch の先頭で解く。包みが利用者に漏れないこと (解く所を通らずに公開の API から出る経路が無いこと) を、包む所と解く所を数えて確かめる
3. `Sources/SMBee` を変えるが wire は変わらないので smoke は対象外。push の後に `bin/ci/verify-agent-push`

## 関連ファイル

- `Sources/SMBee/SMBClientAPI.swift` (`withSession`)、`Sources/SMBee/SMBClientSession.swift` (`withChangeNotifications`・stream の読み出しの catch)
