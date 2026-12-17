# 290 refactor: ローカルダウンロードの確定処理を切り出す

起票日: 2026-12-17

対象: `c0022a2e85d5682931ad76b588cc4cea9cb4c88e` の `SMBLocalTransferHelpers.swift` と、単一ファイル・atomic ディレクトリのダウンロード経路。

## 背景と根拠

転送のチャンク、進捗、ローカル入出力などを持つファイルが、転送完了後にローカルの宛先へ確定する判断も受け持つ。実際に確定処理は異なる理由で変更された。退避名の衝突回避 (149, `d52003b`)、転送中に作られた宛先を非上書きで残す (160, `8575eda`)、Linux で置換前の mode を引き継ぐ (243, `7961fd5`)、ファイルでディレクトリを置き換えない (280, `6aeddf2`)。この部分は SMB コマンドや progress に依存しない同期処理で、転送本体から独立してレビューできる。

## 修正案と維持する契約

- `smbInstallDownloadedItem` と置換時の退避・復元・権限引き継ぎを、確定専用ファイルに移す。関数シグネチャと呼び出し側は変えない。宛先の判定、既存の FileManager 呼び出し、失敗時の warning と返す error の順序を保つ。
- 一時ファイル・staging の所有と取り消し、`SMBLocalCleanup` の汎用警告、仮名生成、skipExisting の競合方針は元の責務に残す。282 のキャンセル対策や 281 の変更は扱わない。136 が挙げたチャンク・progress・reporter・glob の分割も含めない。
- `replaceItemAt` の例外は旧ファイルから外し、確定処理だけに移す。custom rule の fixture で新しい場所だけが許可され、旧ファイルや他の実装からの直接呼び出しが拒否されることを確認する。

## 完了条件と次のアクション

- 一時領域に閉じた既存の `SMBDownloadTests`／`SMBDirectoryTransferTests` で、file/dir／非上書き・復元・mode・cleanup warn を含む契約を再確認する。
- `make lint`、`make test-lint-rules`、`make lint-analyze`、`make test` と、clean な最終ソースの Mac の `make smoke`。push 後の規定検証と Draft PR に結果を記録する。動作変更・速度改善は主張しない。

## 検証記録

- 同一ソースの Mac `make test`: 1,332成功、34 skip、失敗0。対象のダウンロード2 suiteは60成功、1 skip、失敗0。 `make lint`: 189ファイルで指摘0。 `make test-lint-rules`: 18ルール・11fixture、期待64件と実測64件が一致。
- 移動の前後を比較し、確定処理127行と元ファイルに残した処理の両方が変わっていないことを確認した。先行する #19 の head との仮想マージは旧ファイルの1か所で競合するため、マージ順が決まったら対象を合わせて再検証する。#19の仕様・ブランチは変更しない。
- analyzer、MacのSamba 3プロファイル、push後の状況は個別PRの検証欄で追跡する。

## #19 (281) の後に載せ直した (2026-12-18)

- #19 を先に master へ merge し、その上で #24 を載せ直した。上の「281 の変更は扱わない」「確定処理127行」は、載せ直す前の記述。
- #19 が足した確定の関数 (`SMBDownloadDestinationCollision`、`smbInstallDownloadedFileSkippingExisting`、errno の集合 2 つと判定の関数、`smbPOSIXCall`、`smbRenameWithoutReplacing`、Linux の `SMBLinuxNoReplaceRename`) も新しいファイルへ移した。master の 161〜376 行をそのまま移した形で、本文の変更は `smbInstallDownloadedFileSkippingExisting` の `private` を外したことだけ (呼び出し元の `smbDownloadThroughTemporaryFile` が元のファイルに残るため)。テスト用の TaskLocal (`SMBDownloadTestSeams`) と skipExisting の分岐は、元のファイルに残る。
- 反証レビュー (Fable 1 体、読み取りだけ): P1 なし。移した本文は 1 字も違わない。`no_direct_replace_item_at` の除外は新しいファイルへ移り、fixture も合わせてある。記録だけの P3: issue 280 の本文が `smbInstallDownloadedItem` を古いファイルで指している / fixture の冒頭にあった runner (`bin/ci/test-swiftlint-custom-rules`、issue 239) の案内が消えた。

## 完了 (2026-12-18)

- push した最終の先頭 75abe5b (master) の `bin/ci/verify-agent-push` が rc=0: Test run 50167964725・E2E run 50167964679・Performance run 50167964715 が success、
  性能の regression gate は PASS (監査のセッションが回した。run の結論は gh で確かめた)。この commit はこの issue の変更を含む
- Mac の `make smoke` とテストを含む `make lint-analyze` は、この Mac では動かないので回していない。同じ verify の CI の E2E と SwiftLint analyzer rules の job で代えた
