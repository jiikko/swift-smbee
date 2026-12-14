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
