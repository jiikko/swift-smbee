# 264: stdoutの出力待ちで割り込みの終了期限を登録できない

**優先度**: MEDIUM  
**作成日**: 2026-12-14  
**監査**: [#260](260-design-maximum-audit-smbee-2026-12-14.md)

## 確認箇所

Sources/smbcli/SMBCLI.swift の SMBCLIStandardError / SMBCLIInterruption。

## 症状と確認結果

同期stdout書き込みとstderr診断が同じロックを使う。stdoutだけが詰まってstderrは書けるケースで、テキストの Ctrl-C が診断ロックを待ってからキャンセル・期限登録を行う。別々のローカルpipeでロック順のモデルを確認したが、Swift CLI本体では未再現。#173/#253のstderr経路と切り分ける。

## 改善案・受け入れ条件

キャンセルと期限登録を出力より先に行い、強制終了も診断書き込み完了に依存させない。別sinkのstdoutだけを止めたローカルCLIテストで、初回/2回目・JSON/通常の終了契約を検証。

## 進捗

- [x] 確かめた (2026-12-16): `SMBCLIStandardError` は stdout と stderr の書き込みを同じ `lock` の中で行う。`SMBCLIInterruption.receiveInterrupt` は案内を stderr へ書いてから終了の予約と cancel をし、強制終了 (2 回目の Ctrl-C・5 秒の時間切れ) も `reportForcedExit` の書き込みを待ってから SIGINT で終わる。stdout の書き込みが読まれない pipe で止まると、どれも lock を待ち続ける
- [x] 直した (`Sources/smbcli/SMBCLIInterruption.swift`):
  - 1 回目の Ctrl-C は、終了の予約 → 案内 → cancel の順にし、案内は専用の queue (`smbcli.interrupt.notice`) で書く。signal の queue が塞がらないので、2 回目の Ctrl-C も受け取れる
  - 強制終了は報告の書き込みを `smbcliWait(atMost: forcedExitReportLimit)` (1 秒) だけ待ってから SIGINT で終わる。書けなければ報告 (JSON の error を含む) は出ないが、終わり方 (SIGINT・`$?` 130) は同じ。docs/smbcli-exit-codes.md に書いた
- [x] テスト (`SMBCLIHelperTests`): `testCtrlCActsWhileAStdoutWriteHoldsTheOutputLock` (stdout の sink だけを止めた `SMBCLIStandardError` で書き込み中に、1 回目で cancel と 5 秒の予約、2 回目で強制終了。案内は stdout が動いた後に出る)、`testForcedExitWaitsForItsReportOnlyUpToTheLimit`
- 子プロセスの smbcli で stdout の pipe を止めて Ctrl-C を送るテストは置いていない (既存の `SMBCLIInterruptProcessTests` は stdout を読む形)。JSON の 1 回目は案内を出さないので経路は同じ
- 敵対的レビュー (opus 1 体、2026-12-16) で直したもの:
  - P2: 案内を別の queue へ回したので、main の `Error: interrupted` や強制終了の報告が案内より先に出る・案内が出ないまま終わる順がありえた (`SMBCLIInterruptProcessTests` の 2 つの assert が落ちうる) → main と既定の強制終了は、案内の queue が空になるのを上限 (`reportLimit`、1 秒) つきで待ってから書く (`waitForNotice`)
  - P2: 既定の強制終了 (報告を上限つきで待ってから終わる) の配線を見るテストが無かった → 報告と終了を init で差し替えられる形にし、`testTheForcedExitEndsWhileItsReportIsBlocked` を足した
  - P3: docs/smbcli-json.md の「JSON の error は全部の終わり方で出る」に、読まれない pipe では出ないことを足した。テストが戻した実装で止まらないよう、`receiveInterrupt` を別の thread で呼び、上限つきで待つ形にした
- 変異 (Linux、2026-12-16): 案内を同期で先に書く (直す前の順) → `testCtrlCActsWhileAStdoutWriteHoldsTheOutputLock` が赤 (最初は 120 秒の見張りで落ちたので、判定に失敗したら後始末して返す形に直した)。既定の強制終了が報告を上限なしで待つ → `testTheForcedExitEndsWhileItsReportIsBlocked` が赤
- 2026-12-17: 05dde91 の CI で macOS の Test (build-test・macos-15・macos-tsan) と analyzer の 2 job がテストの build で落ちた: `testCtrlCActsWhileAStdoutWriteHoldsTheOutputLock` (async) の中の `DispatchSemaphore.wait` は Darwin では async の文脈から使えない (Linux の container では通っていた)。同期の helper `waitOutsideAsync` 経由にした。同じ形を macOS の `swiftc -typecheck` で確かめた (直接の呼び出しはエラー、helper 経由は通る)

## 検証 (2026-12-17)

- 手元: Linux の container の unit 全体 (1335 本・0 failures) と、Apple container の Samba 4.19 (smb311-signing-required) に当てた `SMBeeE2ETests` (29 本・0 failures)。新しいテストは、直す前の形に戻す変異で赤になることを Linux で確かめた (256 のテストは macOS だけなので CI で通ったことだけを確かめた)
- CI: f97bb5a の Test の run (49839263237) は macos-15 で 1359 本・0 failures (所要の上限の検査だけが赤で、beaa9db で直した)、E2E・Performance・Issues は success。beaa9db の run は (49848684769 ほか) で Test・E2E・Performance・Issues が success (Test は runner が割り当てられず 15 分で cancelled になった job を 2 回再実行した)。Performance の regression gate は PASS で、read_stream・write_stream の throughput と CPU はどれも within noise
