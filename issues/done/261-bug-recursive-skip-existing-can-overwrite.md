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

## 進捗 (2026-12-16)

- c70c364 (別のブランチにあった修正) を master へ取り込んだ。その commit の CI (run 49302248387) は macOS・TSan・ASan・Linux の unit が全部緑 (analyzer の job 1 本が cancelled)
- 契約の確認: smbcli の `--replace` の help が「--skip-existing comes first」と書いており、修正はこれに合う。download (`downloadDirectoryRecursive`) は resume でなければ既存の確認を先に行うので、前から skip が先だった
- 敵対的レビュー (opus 1 体、2026-12-16): P1・P2 なし。直した P3: 挙動の変更を `docs/api-stability.md` の Breaking changes に足した (`copyDirectory(overwrite: true, skipExisting: true)` は既にある dir を中身ごと飛ばす。前は中へ入って置き換えていた)。`SMBee.swift` の 3 か所と `SMBClientSession.copyDirectory` の `Throws:` の古い記述を直した
- 記録 (直していない): `skipExisting` と `dryRun` では、宛先の有無を見ないので、本番で飛ばすものも mkdir・copy・upload と計画する。`overwrite: false` では前から同じで、この修正で `overwrite: true` にも広がった。崩せなかった主張: skip-existing の copy が source を壊すこと (先祖への copy は root の mkdir が衝突し、子を読む前に飛ばす)
