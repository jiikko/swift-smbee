# 262: 通知コールバックの失敗を監視接続の切断として扱う

**優先度**: MEDIUM  
**作成日**: 2026-12-14  
**監査**: [#260](./260-design-maximum-audit-smbee-2026-12-14.md)

## 確認箇所

Sources/SMBee/SMBClientSession.swift の withChangeNotifications / isReconnectable、SMBSession+Operations の handle cleanup、SMBDebug の callback executor。

## 症状と確認結果

正常なファイル変更通知を受けた利用側コールバックが別処理の一時通信エラーを返すと、監視ループの catch が型だけで再接続を選び、正常な監視接続を閉じる可能性がある。合成overflowのcallbackは同じcatchの外にあり、同種の失敗の扱いが異なる。静的確認。接続テストは未実行。

## 改善案・受け入れ条件

利用側callbackが投げたエラーと監視接続自身のエラーを区別する。前者では元の失敗を返し、新しい接続や偽のoverflow通知を作らない。実際の監視切断に対する再接続は維持する。
