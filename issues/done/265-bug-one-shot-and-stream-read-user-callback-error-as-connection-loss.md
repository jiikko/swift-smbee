# 265 (bug): one-shot の操作と session の stream が、利用側 callback の error を接続断として扱う

起票日: 2026-12-16
関連: [262](262-bug-watch-callback-error-triggers-reconnect.md)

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

## 進捗 (2026-12-17)

- [x] 回帰テストを先に書いて赤を見た: `SMBUserCallbackErrorTests.testEveryCallbackEntryReturnsAConnectionLossTheCallbackThrewAsItIs` (callback を受ける 7 つの入口 × `timedOut`・`connectionClosed`)。直す前は 16 failures で、落ちたのは one-shot の 3 入口 (戻る error と `one_shot_connection_lost` の警告) と session の `withReadStream`・`withPrefixReadStream`。session の `withDirectoryStream` (置き換えをしない) と `withChangeNotifications` (262 で直した) は直す前から緑
- [x] 直した: 利用側 callback が投げた error を `SMBCallerCallbackError` (SMBClientAPI.swift) で包み、分類する 4 か所 (one-shot の `withSession`・session の `withReadStreamCore`・`withPrefixReadStream`・`withChangeNotifications` の loop) で、接続断の型を読む前に解いて `underlying` をそのまま返す。262 の `SMBWatchCallbackFailure` はこれに置き換えた。包む所は 5 か所 (`SMBCallerCallbackError.marking`)、それぞれの error は上の解く所のどれかを通ってから公開の API を出る
- [x] `SMBOneShotListRetryTests.testListDoesNotReconnectWhenEntryCallbackThrowsTransportError` の assert を、`connectionLost(LIST)` から `onEntry` が投げた `connectionClosed` に直した。123 が決めたのは「callback の後は再試行しない」で、`connectionLost` への置き換えは決めていない (123 の本文の 90 行目付近の「`connectionLost("LIST")` になる」は当時の結果の記述。この issue で変わる)
- [x] docs: `docs/api-stability.md` の Breaking changes に行を足した。DocC の Callbacks に、`onEntry`・`onChange`・`onChunk` が投げた error はそのまま返ることを書いた

### 設計を変えた理由 (反証レビューの P2)

最初は error を包まず、「この呼び出しで callback が投げた」という印 (呼び出しごとの flag) を立てて、分類する箇所で印を見る形にした。opus の反証レビューが崩した: READ の窓は、callback が投げた後も飛んでいる READ を流し終えるまで待ち、その間に接続が切れると `SMBTransferWindow.selectedStopReason` が `.sessionFailure` を `.offsetFailure` (callback の error) より先に選ぶ。届く error は本物の接続断なのに、印が立っているので `connectionLost(READ)` にならず生の `connectionClosed` が返る (HEAD では `connectionLost`)。
テスト `SMBReadPipelineTests.testConnectionLossWhileDrainingAfterCallbackThrowIsReportedAsConnectionLost` で、印の形は `connectionClosed` を受けて赤、包む形は緑を確かめた。包む形では、本物の接続断に負けた包みは窓の中で消えるので、届いた error が callback のものかを error ごとに見分けられる。
包みは、callback から解く所までの間のコードにも見える。間で error の型を見ているのは READ の `SMBReadTransferShortRead` (内部の型) だけで、利用者の error が包まれても結果は変わらない (`SMBClient.streamRead` の後半)。

### 検証

- Linux の unit (包む形): 1337 本・0 failures。対象の 9 本は 3 回続けて緑。`make lint` も通った
- 変異 (Linux の container。どれも狙ったテストが赤):
  - `withSession` の解く所を外す → one-shot の 3 入口と list の既存のテスト
  - stream の 2 か所の解く所を外す → session の read・prefix の行と `testCallbackThrowDrainsOtherCommittedReadsAndPreservesCallbackError`
  - watch の解く catch を外す → 262 のテストと session の watch の行
  - 包まずにそのまま投げる (HEAD の挙動) → 全部の入口
- macOS: 製品の target の `swift build` は通った。テストの build はこの Mac (CommandLineTools に XCTest が無い) ではできないので CI で見る
- wire は変わらないので smoke は対象外

### 反証レビュー (opus 2 体、2026-12-17)

- 壊す観点: P2 (上の設計の変更) を採った。P3: watch の再接続で `info.credentialProvider()` が `SMBTransportError` の接続断を投げると、`isReconnectFailureRetryable` が再試行に数え、`watch_reconnect_failed` の警告と backoff の後にやり直す。`withChangeNotifications` の doc の「a credential provider that throws propagates at once」と食い違う。コードで確かめた (`performReconnect`)。HEAD から同じ挙動で、直すには reconnect の経路 (`performReconnect`) に手が入るので (2026-12-17 訂正: 前は「watch 以外の reconnect も通る」と書いたが、production の呼び出し元は watch の loop だけ。0267 の反証レビューが確かめた)、この issue では直さず記録する (ユーザー指示 2026-12-17「issue にして」で 0267 に起こした)
- 素通り・回帰の観点: P2 (Breaking changes の行が無い) を採った。P3 の 4 件:
  - 123 の記述との関係 → 上に書いた
  - 警告の assert だけが捕まえる変異が無い → 包む形では、解き忘れは包みが公開の API に漏れて error の assert が先に落ちる。警告だけが出る形 (解いた後で分類を続ける) は「包まずにそのまま投げる」変異と同じ結果で、そちらでは警告の assert も落ちた (one-shot の行が 2 件ずつ)
  - 再接続の後の `.overflow` を `onChange` に渡す呼び出しは包まない → catch の中から投げるので loop に戻らず、そのまま関数の外へ出る。HEAD と同じで、直さない。`.overflow` の呼び出しを `do` の中へ動かすと callback の error で再接続するようになる
  - doc → Callbacks に書いた
- 崩せなかった主張: callback を受ける入口は上の 7 つで足りる (facade・credentialProvider と operationTimeout の overload・tree session の list・upload の supplier・download の内部の sink は、分類する catch を通らないか、利用側 callback ではない)、取り消しの挙動は HEAD と変わらない、各行は callback まで届いている (`timedOut` を出せるのは callback だけ)
- CI: c83a1e7 で Test・E2E・Performance・Issues が成功 (`bin/ci/verify-agent-push` rc=0、2026-12-17)。性能の gate は PASS (read_stream・write_stream はどちらもノイズの範囲内)
