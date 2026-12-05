# 173 bug: smbcli の転送コマンドが Ctrl-C で一時ファイルを残す

起票日: 2026-12-05
関連: [139](../139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [149](../149-bug-linux-replace-item-backup-name-is-fixed-literal.md), [174](../174-chore-resource-leaks-audit-low-findings-and-rejections.md)

## 概要

resource-leaks 監査 (2026-12-05。forge Minimum+) の発見 (2 体が挙げ、残りの 1 体が確かめた。重要度は medium 1 / low 1)。
`smbcli` で SIGINT を受けて Task を取り消すのは `watch` だけ (`makeSIGINTSource` の呼び出しは `Sources/smbcli/SMBCLI.swift` に 1 か所。main が grep で確かめた)。
`get` / `mget` などの download の途中で Ctrl-C を押すと、SIGINT の何も指定しないときの動作でプロセスが即座に終わり、ライブラリの catch / defer の後片付けは走らない。

残るもの:

(反証レビューがコマンドごとに辿った)

- `get` (単一ファイル): `SMBClient.downloadCore` が作る `.<名前>.smbee-<UUID>.tmp` のファイル
- `get -r`: ファイルごとの `.<名前>.smbee-<UUID>.tmp`。staging の dir は `downloadDirectory(atomic: true)` のときだけ作られ、`smbcli` は `atomic` を渡さないので作らない
  (ライブラリの利用者が `atomic: true` で使い、プロセスが途中で終わると dir ごと残る)
- `mget`: `SMBClientSession.downloadCore` が作る `.smbee-<UUID>.part` (`makeSMBDownloadTemporaryFile` の何も渡さないときの名前)
- `cp` はサーバの中のコピーで、ローカルの一時ファイルを作らない (対象外)
- 名前に UUID が入るので、次の実行は同じ名前を使わず、残った分は誰も消さない。途中まで落とした大きなファイルが宛先の dir に溜まる

サーバ側の open は接続の断でサーバが片付ける。`kill -9` で残るのは構造上避けられない (対象外)。実行では再現していない (コードを読んで導いた)。

## 対応方針

- `watch` の「SIGINT → `task.cancel()`」を CLI 共通の helper に出し、転送のコマンド全部に通す。取り消しでライブラリの後片付けが走る
- 2 回目の Ctrl-C は待たずに終わる (後片付けがサーバの応答待ちで止まったときの逃げ道)
- 終了コードは [139](../139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md) の分類に合わせる (取り消しを何番で返すかを 139 と一緒に決める。
  shell の慣習は 130)
- 取り消しの後の削除 (反証レビューが読んだ): 2 つの `downloadCore` の削除はどちらも同期の `try? removeItem` で、session の方は `defer` も持つ。ワンショットの方は
  `withSession` の `closeTransportAndWait` (await) の後に走るので、transport を閉じ終わるまで待つ
- upload は宛先へ直接書くので、取り消しで途中までのファイルがサーバに残るのは今も同じ (resume の前提)。`put` の `.upload(overwrite: true)` は CREATE の時点で既存のファイルを
  切り詰めるので、Ctrl-C で元の中身も失う (この issue では直さない。記録)
- 判断が要る点: Ctrl-C の後、後片付けを待つ時間 (サーバへ CLOSE を送る分) だけ終了が遅れる。待つ上限を決める。
  失うもの: 今は Ctrl-C で即座に終わる。変更後は、サーバが応答しないと上限まで待つ (2 回目の Ctrl-C で即座に終わる)

## ユーザー決定 (2026-12-06)

1 回目の Ctrl-C の後、後片付け (一時ファイルの削除・サーバへの CLOSE) を最大 5 秒待つ。過ぎたら一時ファイルの削除だけをして終わる。2 回目の Ctrl-C は待たずに終わる。
終了コードは 130。

## 実装

- ライブラリ: `SMBDownloadTemporaryFileRemoval` (`SMBLocalTransferHelpers.swift`) を 2 つの `downloadCore` (`SMBClientAPI` のワンショット・`SMBClientSession`) に通した。
  `withTaskCancellationHandler` の `onCancel` で、取り消しの瞬間 (`cancel()` の中) に一時ファイルを消す。error の経路の削除は transport を閉じ終わるのを待った後に走るので、
  CLI が 5 秒で終わっても一時ファイルが残らないようにするため。宛先への install を始めた後は消さない (Linux の `smbReplaceItem` は宛先を退避してから移すので、途中で消すと宛先を失いうる)。
  install の直前に `beginInstall()` が取り消し済みを見て `CancellationError` を投げる
- CLI: `SMBCLIInterruption` (`Sources/smbcli/SMBCLIInterruption.swift`) が `main` のコマンド全部を 1 つの Task で走らせる。1 回目の Ctrl-C で Task を取り消し、5 秒後に終わる予約をする。
  2 回目の Ctrl-C は待たずに終わる。取り消した後にコマンドが error で終わったら、error の種類に関わらず `SMBCLIInterrupted` (終了コード 130、JSON の category は `interrupted`) にする。
  `watch` は取り消しを正常な終わりとして扱うので、今までどおり 0 で終わる (`watch` が自分で持っていた SIGINT の source は外し、外側の取り消しを内側の Task に伝える形にした)
- `SMBCLIExitCode.interrupted` = 130 を足し、`docs/smbcli-exit-codes.md` に書いた
- 入口を `main` 1 か所にしたので、`get`・`get -r`・`mget`・`put` などコマンドごとの配線は無い (転送のコマンドを足しても漏れない)

## 反証レビュー (2026-12-06、opus 1 体。壊す・終了の経路・回帰・テストの素通りの 4 観点)

データを失う・宛先を壊す指摘 (P1) は無し。P2 3 件・P3 5 件・未確認 4 件。

採ったもの:

- P2-1 `exit(130)` で終わると、bash / zsh の `for` の中の `smbcli get` を Ctrl-C しても loop が次へ進む (shell は「子が SIGINT で死んだか」で loop を抜けるかを決める)。
  後片付けの後は `SIGINT` を `SIG_DFL` に戻して自分に送り直して終わる。shell の `$?` は 130 のままで、JSON の `exitCode` も 130。waitpid で見る親 (Python の subprocess など) には
  終了コード 130 ではなく SIGINT による終了として届く (ユーザー決定の「終了コード 130」は shell の `$?` の意味で守る。2026-12-06 のユーザー指示「推奨を opus の敵対レビューの上で選んでよい」により、レビューの推奨を採った)
- P2-2 Ctrl-C の後にコマンドが error でなく正常に返ると 0 で終わり、中身が誤った出力が残る (`mput --no-overwrite --dry-run` の `sessionPathExists` が取り消しを「無い」と読む・
  `acl --resolve-sids` が取り消しを警告にして ACL を出す)。`main` は正常に返ったときも取り消し済みなら中断として終わる (取り消しで止まるのが正常な `watch` だけ 0)。
  取り消しを握る 2 か所は `CancellationError` を投げ直す
- P2-3 本物の SIGINT の配線を通るテストが無い (main を前の形に戻す・`SIG_IGN` を消す・130 の分岐を消す変異が全部緑)。子プロセスで smbcli を起こし、
  応答しない TCP の相手に繋がった状態で SIGINT を送り、終わり方と stderr を見るテストを足す (Linux の container で、corelibs-dispatch の signal source が届くことも確かめる)。
  download のテストは、取り消しを stream の途中 (chunk を書いた直後) で起こす形と、install を始めた後の取り消しで宛先が残る形を足す。`beginInstall` の直前の `Task.checkCancellation()` は
  `beginInstall` と同じことを見るので消す (残すと `beginInstall` を消す変異が緑のまま)
- P3 2 回目の Ctrl-C と 5 秒の時間切れの経路が `--json` の error の JSON を出さない・時間切れでも「もう一度押せ」と出たまま。forced の経路でも JSON を出し、文言を経路ごとに分ける。
  `docs/smbcli-json.md` の category に `interrupted` を足す
- P3 `task.cancel()` が 5 秒の予約より先で、onCancel (一時ファイルの削除) が応答しない mount で止まると予約も 2 回目の Ctrl-C も処理されない。signal source を main queue から
  専用の queue へ移し、予約を cancel より先に置き、予約は別の queue で走らせる
- P3 起動時に SIGINT が `SIG_IGN` (非対話の script の `&` で起こした背景のジョブ) なら、今までどおり無視したままにする (signal source を張らない)
- P3 stdout の pipe が詰まると `exit()` の flush で止まる: 時間切れと 2 回目の経路は flush せずにシグナルで終わるので、詰まっても終わる
- 未確認のうち、handler が走る前の 2 回の Ctrl-C が 1 回に数えられる点: `source.data` の回数だけ数える

採らなかったもの:

- P3 watch の終了コード: `--reconnect` の `close()` が 5 秒を超えると 130 で終わる。5 秒はユーザー決定の上限で、watch だけ例外にする理由が無いので受容する。
  取り消しの後に内側の task が `CancellationError` 以外を投げたときは、P2-2 の「取り消しで止まるのが正常な watch」の扱いで 0 にする (今までの 5 より docs の 0 に合う)
- 未確認: macOS の `getpass` (readpassphrase) の入力中の Ctrl-C で空のパスワードが返る可能性。取り消し済みの task の要求は送られない (`SMBClient` の
  `transferTicket == nil && Task.isCancelled`) ので、空のパスワードで認証を送ることは無い、と読んだ (実測は無し)。端末の echo が戻らない形は BSD の古い実装の話で、手元の macOS では未確認
- 未確認: 時間切れの終了が他の thread の動作中に atexit を走らせる競合: 時間切れはシグナルで終わり、atexit を走らせないので当たらない

## テスト

- 子プロセスで `smbcli get` を起こし、転送の途中 (fake のサーバが READ を止めた状態を合図にする。時間で待たない) で SIGINT を送り、宛先の dir に
  `*.smbee-*` と `.part` が残らないこと・終了コードを見る
- helper を外す変異で赤くなること
- production の wire は変えないが、取り消しの経路の後片付け (CLOSE) が CLI から通るようになるので `bin/e2e/container-samba.sh` を回す

## 検証 (2026-12-06)

- Linux container (swift 6.2): 対象のテスト 45 件 (`SMBCLIInterruptProcessTests`・`SMBCLIHelperTests`・`SMBDownloadTests`) と全体 998 件 (skip 30) が通った。strict lint は 0 件
- 変異 (`mutate-verify-list`、9 本。各 `--expect` は狙ったテストの名前):

| 変異 | 当てた形 | 結果 |
|---|---|---|
| main-direct | `main` が `interruption.run` を通さずに `command.run()` を呼ぶ | red (`testCtrlCStops…`) |
| exit-130 | 中断の終了を `smbcliTerminateByInterrupt()` から `Foundation.exit(130)` に戻す | red |
| no-begin-session / -oneshot | download の核から `removal.beginInstall()` を消す | red (`testCancellingADownloadBeforeTheInstall…`) |
| installing-guard | `removeOnCancel` の `guard state == .writing` を `state != .removed` に緩める | red (`…AfterTheInstallBegan…`) |
| no-cancel-stream-session / -oneshot | 取り消しの経路の `removal.removeOnCancel()` を消す | red (`…DuringTheStream…`) |
| schedule-order | 1 回目の Ctrl-C で `task?.cancel()` を上限の予約より先にする | red (`testFirstCtrlCSchedulesTheCleanupLimitBeforeCancelling`) |
| no-ignore | `signal(SIGINT, SIG_IGN)` を `SIG_DFL` にする | **緑のまま** |

- no-ignore が緑の理由: 変異の run でも stderr に `Interrupted: cleaning up` が出て SIGINT で終わった。Linux の corelibs-dispatch では signal source が自分の handler を入れるので、SIG_IGN が無くても source に届く (handler を入れる仕組みは観測からの推定で、dispatch のソースは読んでいない)。macOS の kqueue の signal source は disposition を変えないので、SIG_IGN が無ければ既定の動作で即座に終わり、このテストは赤になるはず。Mac に XCTest が無いので **macOS では未確認**
- macOS のビルド: 統合した tip を macOS で `swift build` したところ、`withTaskCancellationHandler` の closure が外の `fileManager` を捕捉していて `sending 'fileManager' risks causing data races` で落ちた (Linux の corelibs では通る)。closure の中では `FileManager.default` を使う形に直した (fix(transfer): 取り消しの handler の closure で FileManager を捕捉しない (issue 173))。macOS の製品の target のビルドは通る。テストのコードの macOS での型検査と、子プロセスの SIGINT のテストの macOS での結果 (SIG_IGN の分岐) は CI の macOS の job で見る
- CI (ca9e4a3) の SwiftLint analyzer の job が落ちた: Watch の SIGINT の source を `SMBCLIInterruption.swift` へ移した後、`SMBCLI.swift` の `import Dispatch` が使われないまま残った (unused_import)。Mac に XCTest が無く `make lint-analyze` を手元で回せなかったのが取りこぼしの経路。import を消した (fix(smbcli): SMBCLI.swift の使われない import Dispatch を消す (issue 173))。同じ run の macOS の build-test・macos-tsan は成功
- テストで固定していないもの (未検証):
  - `main` が通常の return の後に `wasInterrupted` を見て中断として終える経路 (反証レビューの P2-2)
  - `source.data` が 2 以上のときの数え方
  - 親から SIG_IGN を受け継いだときに handler を入れない分岐
  - 強制終了 (2 回目の Ctrl-C・5 秒の上限) の JSON の出力
  - `watch` が中断で 0 を返すこと
  - 「テスト」節の最初の案 (子プロセスで `smbcli get` を中断し、宛先の dir に一時ファイルが残らないこと) は、子プロセスの probe の SIGINT のテストと、library の取り消しの 3 本のテストに分けて置いた。`smbcli get` を子プロセスで中断する通しのテストは置いていない
- push: verify-agent-push 43c2af9 rc=0 (Test・E2E・Performance 成功。ca9e4a3 の analyzer の失敗は 43c2af9 で直した)
