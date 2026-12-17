# 282 (bug): 再帰 download の最後の通知で取り消すと staging を宛先に反映してしまう

起票日: 2026-12-17

## 発生条件と影響

対象: master の `9a59bc4844e6a176ce6a388a73a435d2aa18f904`。
`SMBClient.downloadDirectory` / `SMBee.downloadDirectory` / `SMBClientSession.downloadDirectory` の `atomic: true`。
転送済みの最後のファイルの `onAction` が戻る前に Task が取り消されると、呼び出し元が取り消したはずの
ツリーで既存の宛先を置き換えるか、存在しなかった宛先を作る。取り消しはディレクトリ全体の確定処理より前に届いている。
ローカルの合成データとスクリプト transport で確認するもので、実環境での発生率やプロセスの強制終了は対象外。

## 実装上の根拠と修正案

[SMBClientAPI.swift](../Sources/SMBee/SMBClientAPI.swift) の `downloadDirectoryRecursive` は各項目の
処理を始める前には `Task.checkCancellation()` を呼ぶ。最後の `onAction` が戻った後は次の項目がなく、
[SMBClientSession.swift](../Sources/SMBee/SMBClientSession.swift) の `downloadDirectory` に正常に戻る。
そこでエラーのない staging をそのまま `smbInstallDownloadedItem` に渡していた。

`failures.throwIfNeeded()` の後、atomic な staging の確定処理に入る直前に `Task.checkCancellation()` を置く。
取り消しなら既存の catch で staging を削除し、`CancellationError` を返す。すでに集約された失敗を
取り消しで置き換えない。配置に入った後の移動・置換は中断／ロールバックしない。
非 atomic、dry run、`overwrite`、通信やタイムアウトの契約は変更しない。

## 完了条件・次のアクション

- 公開の一括 download API と 2 ファイルの合成応答を通す。最後の `onAction` で確定前の宛先を確認して
  取り消し、両ファイルの action を観測し、`CancellationError`・既存内容の保持（宛先なしなら作られない）・
  staging の不在を確認する。`continueOnError: true` でも取り消しを成功扱いしない。
- 同じ応答で取り消さなければ既存ディレクトリが最後に全体置換される。既存の単一ファイル用の
  「配置開始後の取り消しは戻さない」対照も維持する。意図的にチェックを外した旧挙動では追加テストが失敗すること。
- 最終版の単体テストと strict lint、実 Samba の smoke と push 用 CI を区別して確認する。
  未完了の検証がある間はこのファイルを `issues/done/` へ移さない。

関連: [173: Ctrl-C 時の一時ファイル](done/173-bug-smbcli-transfers-leave-temp-files-on-ctrl-c.md)、
[253: ローカル後片付けの警告](done/253-bug-local-cleanup-failures-leave-files-without-warning.md)。


## 検証の経過

- macOS arm64 / Apple Swift 6.4.2、旧実装に回帰テストだけを追加。両条件で Task は取り消されているのに成功し、既存の `old.txt` が失われ、
  宛先がないケースでは新しい宛先が作られた（XCTest 1 件・狙った 5 assertion が失敗、`swift test` rc 1）。
- atomic の確定直前にチェックを追加し、DocC と API の挙動変更欄に境界を追記。
- `swift test --filter 'SMBDirectoryTransferTests|SMBDownloadTests.testCancellingADownload'`: 28 件成功・skip なし。
  追加テストの単独反復は 20/20 回成功。取り消しなしの既存ツリー置換、`overwrite: false`、通常の失敗の後始末、単一ファイルの配置前・開始後を含む。
- macOS の `make lint` は 188 ファイルで違反 0、`bin/ci/test-issue-conventions` は成功。
  `make test` は XCTest 1,363 件のうち 1,329 件成功・34 件 skip・失敗 0。
- 残り: commit した状態の smoke と push 後の CI。最終の実行結果は PR に記録する。
