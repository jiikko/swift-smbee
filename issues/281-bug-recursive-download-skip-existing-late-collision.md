# 281 再帰ダウンロードの既存スキップが転送中に作られた宛先を上書きする

対象: `9a59bc4844e6a176ce6a388a73a435d2aa18f904`

## 症状と影響

非 atomic の `smbcli get -r --skip-existing` や公開 `downloadDirectory(skipExisting: true)` で、一覧を処理する時点に宛先が無く、転送完了前に別アプリが同じ名前の通常ファイルを作ると、そのデータを上書きし得る。CLI は成功としてダウンロードを数え、呼び出し元は既存ファイルが守られたと誤認する。

`SMBClient.downloadDirectoryRecursive` は `fileExists` を入口で一度確認するが、ファイルを保存するときのセッションには `overwrite` をそのまま渡す。1 ファイルの `overwrite: false` は拒否する（[issue 160](done/160-bug-download-overwrite-false-differs-between-one-shot-and-session.md)）。本件は再帰ダウンロードのスキップ方針の抜けで、[issue 261](done/261-bug-recursive-skip-existing-can-overwrite.md) の再帰 upload/copy と別の経路。

## 観測結果

macOS の隔離した作業ツリーで、既存の `beforeDestinationInstall` テスト seam から宛先を作った。修正前は API・CLI とも競合ファイルの 18 バイトが取得した 3 バイトで上書きされ、API の通知は `download` だった。`overwrite: false` 単独の拒否と `resume && overwrite` の優先は同じ修正前の実行で確認した。実共有には接続していない。

## 修正案

- 非 atomic の再帰ダウンロードで、`skipExisting` が優先されるファイルは、ステージしたデータを宛先に置くときも非置換とする。存在確認と置換を分けず、OS の非置換操作で保存する。macOS の排他的 rename、Linux の `renameat2(RENAME_NOREPLACE)` を優先し、Linux で未対応の場合だけ同じディレクトリのハードリンクに切り替える。どちらも使えなければ、上書きせず失敗にする。
- 宛先名が衝突した場合だけ、その衝突が確認できた通常ファイルを `skip` にする。転送、取消、権限、ストレージ等の失敗はスキップとせず、従来の失敗処理を通す。書き残した一時ファイルは従来どおり片付ける。
- 明示的な `overwrite: false` の失敗、上書きの既定、ドライラン、atomic staged tree、`resume && overwrite` 優先（[issue 225](done/225-bug-recursive-resume-overwrites-despite-no-overwrite.md)）を変えない。別コマンドや親アプリの依存更新は範囲外。

## 完了条件・次のアクション

- 実際の `Get` コマンドと公開 API から、既存テスト seam で操作の途中に作った合成ファイルの内容が保たれ、API でスキップが通知され、次のファイルを取得し、一時ファイルが残らないことを確認する。
- `overwrite: false`（スキップなし）が衝突を失敗扱いすること、`resume && overwrite` が既存契約どおりに優先すること、別のローカル失敗がスキップにならないことを確認する。
- macOS/Linux の検証結果と、最終 SHA の repo 所定ゲートを PR に記録する。実共有やユーザーのファイルは使わない。
