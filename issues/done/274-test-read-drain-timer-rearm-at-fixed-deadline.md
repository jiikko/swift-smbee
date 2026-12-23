# 274 (test): READ の drain 期限を、取り消されたタイマーの隙間で判定しない

起票日: 2026-12-17

## 現象と影響

対象は `12f7f8a0d3dd26fb432a21507b973906942d4250` の
`Tests/SMBeeTests/SMBTransferM4Tests.swift:755–858`、`testProductionReadDrainTimerUsesTheFixedDeadlineAfterALateFailure`。
2 本の READ を送って取り消し、片方の失敗を 1 秒後に返し、もう片方は応答待ちにする合成テスト。
最初の取り消しから 5 秒の回収期限 D を動かさないことを検査している。

- 観測: macOS arm64、Apple Swift 6.4.2、Debug。通常の `swift test --filter SMBTransferM4Tests/testProductionReadDrainTimerUsesTheFixedDeadlineAfterALateFailure`
  は 1 回成功したが、同じビルドを下記の単体起動で 30 回走らせると 25 回失敗した。
  9 回は 4 秒の待機が 1 件のはずが 0 件 (832 行)、16 回は D での close 待ちが時間切れ (840 行)。
  うち 15 回は試験側の強制終了後の close 回数検査でも失敗した (853 行)。合計には重ねて数えない。
- 影響はテストの偽陰性。逆に、最後の `catch` は取り消し以外のエラーや試験側の時間切れも通しており、誤った結果を見逃し得る。
  これは製品のソケットの遅延やサーバーの障害を観測したものではない。

```sh
xcrun xctest -XCTest SMBeeTests.SMBTransferM4Tests/testProductionReadDrainTimerUsesTheFixedDeadlineAfterALateFailure .build/debug/SMBeeTests.xctest
```

## 原因と修正案

- コードで確認: `Sources/SMBee/SMBTransferWindow.swift:730` は最初の stop で D を固定する。
  `SMBClient.swift` の `scheduleReadTransferDrainTimer` は同じ D でも前の Task を取り消し、残り時間を計算して登録し直す。
  失敗応答のほか、送信完了や、取り消し済みの読み手が再び stop を記録するときも呼ばれる。
- 仮説: 4 秒の登録確認と件数検査の間、または単発の `fire` の前後に差し替わると、0 件を読んだり、
  新しい待機だけが手動時計に残ったりする。各失敗でどの Task が先だったかは特定していない。
- 対応: 送信 Task の終了を待ってから取り消す。失敗応答が配信された後に残り 4 秒の待機が 1 件になるのを確認する。
  D で時計を固定し、t=1 で計算された残り 4 秒と D でのゼロだけを、close まで上限付きで発火する。
  期限が延びた 5 秒の待機は発火しない。呼び出し結果は `CancellationError` に限り、待機そのものの失敗は伝える。
  製品のタイマー、取り消しの優先順、テストの上限時間は変えない。
  → この直しの範囲の話。READ が drain のタイマーを毎回作り直す動作は、0326 の commit で無くした (2026-12-23。起きる時刻は同じ)。

## 完了条件と次のアクション

- D より前の close は 0、D で 1 回。読み手を join し、待ち・要求・転送・タイマー・slot lease が 0。
- 同じ単体起動の反復で成功し、期限延長と取り消し結果の取り違えを別々の負対照で検出する。
- 次の確認は、上記コマンドと `make test`、`make lint`。実共有・ネットワーク性能の確認はこのテストの対象外。

## 検証 (2026-12-17)

負対照は隔離した作業コピーで 1 つずつ適用して戻した。stop のたびに D を設定し直すと残り 4 秒の検査が失敗し、
取り消しに `SMBTransportError.timedOut` を返すと結果の型の検査が失敗した。
変異を戻して同じテストを再ビルドし、上の単体起動で 100 回中 100 回成功。サーバーとの通信や CI 全体の成功は、この結果から主張しない。

`make lint` と `bin/ci/test-issue-conventions` は成功。`make test` では本件を含む READ は成功したが、
別の `SMBWritePipelineTests.testSupplierWaitsForCreditBeforeChoosingTheNextWriteSize` が失敗した。
WRITE の修正取り込み後に全体と push 後の検査を確認してから、この記録を done へ移す。

## merge と検証 (2026-12-17)

- PR #12 を master へ rebase merge した (commit「test: READ の drain 期限で再登録中のタイマーを取りこぼさない (issue 274)」)。merge の前に opus の read-only の反証レビューを通し、止める指摘は無かった
- PR 7 本 (#9〜#15) を積んだ木で、`make lint` (strict) は違反 0、Linux の全 unit は 1,351 件・skip 34・失敗 0。master で落ちていた
  `SMBTransferM4Tests.testProductionReadDrainTimerUsesTheFixedDeadlineAfterALateFailure` と
  `SMBWritePipelineTests.testSupplierWaitsForCreditBeforeChoosingTheNextWriteSize` も、このとき通った (#12 と #14 で直った)
- merge した後の master (51bedac) で、macOS の `swift build` と Linux の E2E 2 プロファイル (smb302-encrypted-required: 117 件・skip 12、
  smb311-signing-required: 99 件・skip 33、どちらも失敗 0) が通った。この Mac では `make smoke` が動かないので、この 2 つで代えた
  (smoke の印は書かない)
- PR の CI のうち macOS の job の一部は runner が付かずに取り消された (issue 278)。`bin/ci/verify-agent-push` は 278 を積んだ後の最終の tip で回す
- レビューの P3 (直していない): 足した `XCTAssertEqual(cleanupSleeper.activeSleepCount, 0)` は共有の sleeper の全部の sleep を数えるので、drain のタイマー以外
  (`sessionTime` を通る回復の経路の sleep) が将来増えると、この主張と無関係に赤くなる。本文の行番号 (`:730` など) は symbol 名に直していない

## 完了 (2026-12-18)

- push した最終の先頭 75abe5b (master) の `bin/ci/verify-agent-push` が rc=0: Test run 50167964725・E2E run 50167964679・Performance run 50167964715 が success、
  性能の regression gate は PASS (監査のセッションが回した。run の結論は gh で確かめた)。この commit はこの issue の変更を含む
