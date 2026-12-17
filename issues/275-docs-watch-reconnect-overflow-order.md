# 275 (docs): watch の再接続で届く overflow は再購読の完了通知ではない

対象: `master` の `12f7f8a0d3dd26fb432a21507b973906942d4250`（初回調査 `f646f160ea3381f30bf9bef58422ad19738ed72f` の後、issue 271 の変更を取り込んで順序を再確認）。対象のイベントは `SMBClientSession.withChangeNotifications(autoReconnect: true)` が再接続後に作る `.overflow`。通常のサーバー由来の overflow とは分ける。

## 発生条件と影響

監視の接続が切れ、接続と共有への接続をやり直せたときに、API の説明は「再購読が成功してから overflow が来る」と読める。実装は逆で、この callback の中ではまだ対象を開き直していない。通知を「この時点以後はすべての変化を受け取れる」という合図に使うと、再一覧と次の購読の隙間に生じた変更を見落とし得る。これは誤記から予想される利用側のリスクで、実データの取りこぼしを観測したわけではない。

## 根拠

- `Sources/SMBee/SMBClientSession.swift` の `autoReconnect` と `maxReconnectAttempts` の DocC はともに成功の基準を再購読としている。実装は接続の再確立後に失敗回数を 0 に戻し、合成の `.overflow` を渡す。callback が戻って次のループに進んだときに監視ディレクトリの CREATE と CHANGE_NOTIFY を試みる。callback 内で close すれば次の CREATE はない。
- `Sources/smbcli/SMBCLI.swift` の `watch --reconnect` はこの API を使い、`--json` では通常の overflow と同じ形を出す。再購読の完了を示す属性はない。
- `docs/coverage.md` の change notify 行には実サーバーの再接続確認がないと書かれているが、issue 189 の `SMBOperationalCoverageE2ETests.testAWatchReconnectsAfterTheServerDropsItAndTurnsAwayTheFirstReconnect` は Samba の手前のテスト用 proxy で切断と初回の再接続拒否を模擬する。`test/e2e/required-tests/` の smb302-encrypted-required と smb311-signing-required が対象。Samba プロセス自体の再起動や Windows・NAS の確認ではない。
- issue 108 はソケットの期限、189 は再接続の待機方針、262 と 267 は callback と資格情報取得のエラーの扱い。ここではそれらの動作を変えない。

## 修正案・維持する契約

DocC と CLI の JSON 説明を現行のイベント順に合わせ、検証表に確認した範囲を書き分ける。受信側は一覧を取り直す必要を示す合図として使い、切れ目のない監視や再購読の成功を仮定しない。公開 API、出力の形、再接続の回数、通信順は変えない。

## 完了条件と次のアクション

既存の再接続テストで、合成の overflow 時点に新しい接続の TREE_CONNECT があり、監視の CREATE と CHANGE_NOTIFY はないこと、続いて変更を受け取れることを確かめる。誤った順序が通らないことを負対照で確認する。単体試験、lint、コミット後の smoke と push 後の最終 SHA の検証を区別して残す。

## 修正と検証 (2026-12-17)

- DocC、`README.md`、`docs/smbcli-json.md`、`docs/coverage.md` を修正した。切断後の通知を待つテストのタイムアウト時の説明も「再接続後、再購読前」にそろえた。製品の実行コードは変更していない。
- `SMBeeFacadeTests.testWatchAutoReconnectResubscribesAfterReconnectableFailureAndEmitsOverflow` に、新しい接続で送信したコマンドを callback の中で調べる検査を足した。`testCloseFromReconnectOverflowCallbackStopsBeforeNextWatchIteration` と合わせた模擬通信の単体試験は 2 件成功、skip なし。
- 負対照: 同じ合成通信で、通知を再接続前に移すと TREE_CONNECT がなく 1 検査が失敗。最初の変更を受け取るまで遅らせると CREATE と CHANGE_NOTIFY があり 2 検査が失敗。両方を元に戻して 2 件の成功を再確認した。
- `make lint` の違反は 0 件。初回調査時の Mac の `make test` は当時の master と同じ 1,355 件中 34 件 skip、`testProductionReadDrainTimerUsesTheFixedDeadlineAfterALateFailure` と `testSupplierWaitsForCreditBeforeChoosingTheNextWriteSize` の 2 テストで 3 failures。これらを成功に数えない。
- issue 271 取り込み後も同じ 2 種の負対照が失敗し、復元後の watch・再接続・中断に関する 14 件はすべて成功した（skip なし）。
- 続き: 上記 2 件の解消後に全体を再確認する。コミット後に `make smoke` で両プロファイルの watch 再接続テストが skip ではなく passed であることを確認し、push 後に `bin/ci/verify-agent-push` を最終 SHA で確認する。
