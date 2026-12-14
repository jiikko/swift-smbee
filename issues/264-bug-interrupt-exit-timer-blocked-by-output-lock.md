# 264: stdoutの出力待ちで割り込みの終了期限を登録できない

**優先度**: MEDIUM  
**作成日**: 2026-12-14  
**監査**: [#260](./260-design-maximum-audit-smbee-2026-12-14.md)

## 確認箇所

Sources/smbcli/SMBCLI.swift の SMBCLIStandardError / SMBCLIInterruption。

## 症状と確認結果

同期stdout書き込みとstderr診断が同じロックを使う。stdoutだけが詰まってstderrは書けるケースで、テキストの Ctrl-C が診断ロックを待ってからキャンセル・期限登録を行う。別々のローカルpipeでロック順のモデルを確認したが、Swift CLI本体では未再現。#173/#253のstderr経路と切り分ける。

## 改善案・受け入れ条件

キャンセルと期限登録を出力より先に行い、強制終了も診断書き込み完了に依存させない。別sinkのstdoutだけを止めたローカルCLIテストで、初回/2回目・JSON/通常の終了契約を検証。
