# 0318 (design): Sources と Tests の品質・テスト監査の記録（2026-12-22）

起票日: 2026-12-22

## 概要

audit skill の品質 10 タイプ (security・resource-leaks・broken-code・dead-code・comment-cleanup・error-handling・false-green・performance・concurrency・operation-lifecycle) を `Sources` 全体に、テスト 2 タイプ (test-cleanup・test-helpers) を `Tests` にかけた記録。テストのコードは変えず、候補を issue に書くだけにする (ユーザー決定 2026-12-22)。

- 起点: 6243113
- 母集合: `git ls-files Sources` の 73 本 (Swift 67 本と DocC 6 本、合わせて 39,137 行) と、`git ls-files Tests` の Swift 130 本
- 検出は fable の読み取り専用のサブエージェントを 1 体ずつ直列で起こす。採否は main が実コードで確かめて決める。codex は使わない
- 前回の監査: 288 (2026-12-17〜18)。comment-cleanup と operation-lifecycle はこの repo で初めて回す

## タイプごとの結果

(まとまりを終えるごとに追記する)

### operation-lifecycle / concurrency / resource-leaks / error-handling / broken-code

担当を 3 つに分けた: G1 = `SMBClient.swift` (11,502 行)、G2 = session と転送の 12 本 (11,069 行)、G3 = 残りの 60 本 (16,566 行)。

#### G1・G2 の結果 (2026-12-22、全部読んだ。未読なし)

発見 1 件。

- **A1** (operation-lifecycle O3、medium): 取り消した request の CANCEL を送っている間に元の request の final が届くと、`hasReaderEligibleResponseOutstanding` が
  `.sent` で `finalSeen` の pending を数えるので、reader が応答待ちの無いまま `transport.receive` に入る。CANCEL の送信が終わった turn の `makeReaderDormantIfIdle` がその reader を cancel し、
  transport の `onCancel` が接続を閉じる。session は `.dormant` のままで、次の request が `connectionClosed` で落ちる。main がコードで成立を確かめた (実行しての再現は未実施)。
  148 の「再提起するなら、receive で待っている reader を止める経路を先に示す」に当たる

未確認 (発火条件を示せていない。どれも low):

- `cancelPostAuthRequest` の `cancelledBeforeEnqueue` に、credit grant の ack 待ちの間の遅い取り消しで 1 件 (数十 byte) が session の終わりまで残る
- `performTreeCleanup` の soft 期限切れの枝で `treeCleanupIntents` と `softExpiredCleanupOwners` の entry が残るように読める (admission を止め続ける意図かは未確認)
- `prepareTreeCleanupIntent` の準備の途中の intent を 2 本目の呼び出しが受け取る入口 (示せていない)
- `SMBClientTreeSession.closeReporting` を 2 本重ねると、成功した `closeOutcome` を `.notAttempted` で上書きしうる (その順を作る await が見つからない)
- `SMBClientSession.withTree` で `treeIdentity(treeId:)` が nil のとき tree を切らずに `protocolError` を投げる (nil になる経路が見つからない)

却下 (検出役の判断。防いでいる仕組み):

- `closeTransportAndWait` の retirement pump の待ちが回り続ける: pump は抜ける前に自分を nil に戻し、worklist が残っていれば起こし直す
- `runSenderLoop` が `caller` の済んだ item を resume せずに捨てる: `caller` を変える経路は全部、queue から外して呼び出し元を返している
- transfer の drain timer の付け替え・自己 join: 古い timer は `drainTimerIdentity` の照合で捨てる。join は driver から timer への向きだけ
- `performClose` が drain の失敗で transport を残す: reader が terminal なら自分で閉じてから false を返す。待ちの取り消しは、close の worker が detached で誰も cancel しないので起きない
- `close()` の待ちが返らない: 取り消した要求には取り消しの時点で `wireDrainGrace` の期限が付く
- reconnect の古い結果が新しい session を差し替える・候補の session が漏れる: `reconnectTaskID` の照合と、`close()` / task の catch の両方が候補を閉じる
- `SMBTransferWindow.stop` の期限の判定・`reclaimSlotsAfterTerminalJoin`・`waitForBarrier`: 準備の遷移までに await が無い / 持ち主の戻りで slot が空く / barrier の開始は close の前に終わっている
- atomicReplace の upload で応答を失うと失敗で返る・`SMBOperationDeadline.run` が成功の後に `timedOut` を返しうる: どちらも doc comment に書いた決めた仕様
- resume download の再試行で同じバイトを 2 回追記する: `progress.markYielding()` が引き渡しの前に呼ばれ、引き渡し後は再試行しない
- upload の `defer` の close が読み取り中の handle を閉じる: `write` は supplier が戻ってから返る
