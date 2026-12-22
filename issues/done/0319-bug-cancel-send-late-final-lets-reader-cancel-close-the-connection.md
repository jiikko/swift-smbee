# 0319 (bug): 取り消しの CANCEL を送っている間に最終応答が届くと、接続が閉じて次の request が落ちる

起票日: 2026-12-22

監査の記録: [0318](0318-design-audit-smbee-sources-tests-2026-12-22.md) の A1 (operation-lifecycle O3、medium)

## 概要

request を取り消すと、client は CANCEL を送る。その送信が終わらないうちに元の request の最終応答が届くと、受信の loop (reader) が、待つ応答が無いのに次の `transport.receive` に入っていた。
CANCEL の送信が終わると `makeReaderDormantIfIdle` がその reader を cancel し、transport の `onCancel` (`POSIXSocketTransport`・`NWConnectionTransport`) が接続を閉じる。
session は使える状態のままなので、次の request が `SMBTransportError.connectionClosed` で落ちる。

- 該当: `SMBSession.hasReaderEligibleResponseOutstanding` (`Sources/SMBee/SMBClient.swift`)。送信済み (`.sent`) の request を、最終応答を受け終えていても「応答待ち」に数えていた
- 発火条件: 認証済みの session で request を取り消し、CANCEL の送信が詰まっている間に最終応答が届き、ほかに応答を待つ request が無い。利用者から見ると、読み取りの取り消しの直後の操作がまれに接続断で落ちる
- テストで気づけなかった理由: テストの transport は receive の取り消しで接続を閉じなかった

## 対応 (2026-12-22)

- 最終応答を受け終えた request を、reader が待つ応答に数えない
- テスト: `SMBSessionReaderLifecycleTests.testFinalDuringTheCancelSendKeepsTheConnectionForTheNextRequest`。receive の取り消しで接続を閉じる transport (`ControlledReceiveTransport(closesOnReceiveCancel: true)`) を使う

## 検証

- 条件を元に戻すと、次の ECHO が `connectionClosed` で落ちてテストが赤になる (不具合の再現)
- reader が止まったまま再開しない経路・古い reader との同時 receive・compound・STATUS_PENDING・wire drain の期限を、opus の読み取り専用のレビューが攻め、壊せなかった (2026-12-22)
