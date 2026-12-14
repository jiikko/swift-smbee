# 261: 再帰 put と cp の既存スキップが上書き優先になる

**優先度**: HIGH  
**作成日**: 2026-12-14  
**監査**: [#260](../260-design-maximum-audit-smbee-2026-12-14.md)

## 確認箇所

Sources/smbcli/SMBCLI.swift の ReplaceOptions と Sources/SMBee/{SMBClientAPI,SMBClientSession,SMBSession+Operations,SMBUploadTarget}.swift。

## 症状と確認結果

非resumeの再帰putで共有直下へ保存すると、既存スキップを要求していても既定のoverwriteが下位に渡る。再帰cpでreplaceとskip-existingを併用すると既存dirの分岐も上書き側が先。通常のユーザー操作と公開契約の不一致。#225のresumeや#226のhelpとは別。実サーバでの上書きは未実行。

## 改善案・受け入れ条件

非resumeでskip-existingを最優先し、下位の作成処理を上書きしないモードへ固定。既存ルート・新規ファイル・既存ファイルが混在する隔離テストで、既存内容が保たれ、resumeの既定が変わらないことを確認。

## 対応と検証

- 非resumeの再帰putと再帰cpは、既存スキップが指定されている場合に非上書きで開く。cpはディレクトリ衝突もスキップ。resumeのサイズ比較と明示上書きは従来どおり。
- 修正前の回帰3件は失敗、修正後は関連76件合格。既存root、既存ファイルのcreate-only扱いと書き込みの不在をインメモリの通常転送で確認。
- Linux全体で同じ無関係の2テストが変更前後とも失敗。実Samba照合はリポジトリのCIで確認する。
