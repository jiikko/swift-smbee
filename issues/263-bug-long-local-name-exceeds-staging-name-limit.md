# 263: 有効なダウンロード名が一時ファイル名の上限を超える

**優先度**: MEDIUM  
**作成日**: 2026-12-14  
**監査**: [#260](./260-design-maximum-audit-smbee-2026-12-14.md)

## 確認箇所

Sources/SMBee/SMBClientAPI.swift の downloadCore、SMBClientSession.swift の atomic staging、SMBLocalTransferHelpers.swift の smbReplacementBackupURL。

## 症状と確認結果

宛先名に一時ファイル接尾辞（48 bytes）やバックアップ接尾辞（51 bytes）を足す。Linuxの一時領域でNAME_MAX=255。宛先208 bytesは作成可能な範囲だが、同形式の256 bytesはENAMETOOLONG。バックアップも205+51で同じ。ローカルOSで実測し、Swift/API実行は未実施。#149の重複回避や#192のremote側と別。

## 改善案・受け入れ条件

上限に近い名前では宛先名を含めない固有の短い一時名へ切り替える。204/205/207/208 bytes、マルチバイト名、通常・atomic、既存データ保持を回帰テストで照合。

## 進捗

- [x] 宛先の名前を一時の名前に入れていたのは 3 か所 (2026-12-16 に `grep -rn 'lastPathComponent).smbee\|makeSMBDownloadTemporaryFile(' Sources`): one-shot の download の一時ファイル (`SMBClient.downloadCore`)、atomic の `downloadDirectory` の staging の dir (`SMBClientSession`)、Linux の置き換えの backup (`smbReplacementBackupURL`)。リモートの一時の名前 (`SMBUploadTarget`) は宛先の名前を入れない
- [x] 3 か所を `smbSiblingItemName(of:generated:)` (`SMBLocalTransferHelpers.swift`) に寄せた: `.<宛先>.<生成部>` が 255 byte を超えるなら `.<生成部>` にする。UTF-8 の NFC と NFD の長い方で数える (HFS+ は分解した形で持つ)。`makeSMBDownloadTemporaryFile` の `prefix`/`suffix` の引数は `besideDestinationNamed:` にした。DocC の ErrorsAndCancellation に短い形を書いた
- [x] テスト (`SMBDownloadTests`): `testSiblingNamesKeepTheDestinationNameOnlyWhileTheyFitTheFileNameLimit` (backup の 204/205 byte、一時ファイルの 207/208 byte、68 文字の「が」(NFC 204 / NFD 408 byte) は短い形・「あ」は名前を残す)、`testADestinationNameNearTheLimitStillDownloadsAndKeepsTheOldContentsWhenTheInstallFails` (250 byte の宛先で一時ファイルを作り、install の失敗では元の中身が戻り、成功では置き換わって何も残らない)
- 未確認: atomic の `downloadDirectory` を長い名前で通しで回すテストは置いていない (staging の名前は同じ関数を通る)。macOS の `replaceItemAt` が自分で作る一時の名前は SMBee の外
