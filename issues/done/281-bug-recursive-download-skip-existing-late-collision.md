# 281 再帰ダウンロードの既存スキップが転送中に作られた宛先を上書きする

対象: `9a59bc4844e6a176ce6a388a73a435d2aa18f904`

## 症状と影響

非 atomic の `smbcli get -r --skip-existing` や公開 `downloadDirectory(skipExisting: true)` で、一覧を処理する時点に宛先が無く、転送完了前に別アプリが同じ名前の通常ファイルを作ると、そのデータを上書きし得る。CLI は成功としてダウンロードを数え、呼び出し元は既存ファイルが守られたと誤認する。

`SMBClient.downloadDirectoryRecursive` は `fileExists` を入口で一度確認するが、ファイルを保存するときのセッションには `overwrite` をそのまま渡す。1 ファイルの `overwrite: false` は拒否する（[issue 160](160-bug-download-overwrite-false-differs-between-one-shot-and-session.md)）。本件は再帰ダウンロードのスキップ方針の抜けで、[issue 261](261-bug-recursive-skip-existing-can-overwrite.md) の再帰 upload/copy と別の経路。

## 観測結果

macOS の隔離した作業ツリーで、既存の `beforeDestinationInstall` テスト seam から宛先を作った。修正前は API・CLI とも競合ファイルの 18 バイトが取得した 3 バイトで上書きされ、API の通知は `download` だった。`overwrite: false` 単独の拒否と `resume && overwrite` の優先は同じ修正前の実行で確認した。実共有には接続していない。

## 修正案

- 非 atomic の再帰ダウンロードで、`skipExisting` が優先されるファイルは、ステージしたデータを宛先に置くときも非置換とする。存在確認と置換を分けず、OS の非置換操作で保存する。macOS の排他的 rename、Linux の `renameat2(RENAME_NOREPLACE)` を優先し、Linux で未対応の場合だけ同じディレクトリのハードリンクに切り替える。どちらも使えなければ、上書きせず失敗にする。(→ 下の「レビューとユーザー決定」の 1・3 で変えた)
- 宛先名が衝突した場合だけ、その衝突が確認できた通常ファイルを `skip` にする (→ 決定 2 で、種類に関わらず skip に変えた)。転送、取消、権限、ストレージ等の失敗はスキップとせず、従来の失敗処理を通す。書き残した一時ファイルは従来どおり片付ける。
- 明示的な `overwrite: false` の失敗、上書きの既定、ドライラン、atomic staged tree、`resume && overwrite` 優先（[issue 225](225-bug-recursive-resume-overwrites-despite-no-overwrite.md)）を変えない。別コマンドや親アプリの依存更新は範囲外。

## 完了条件・次のアクション

- 実際の `Get` コマンドと公開 API から、既存テスト seam で操作の途中に作った合成ファイルの内容が保たれ、API でスキップが通知され、次のファイルを取得し、一時ファイルが残らないことを確認する。
- `overwrite: false`（スキップなし）が衝突を失敗扱いすること、`resume && overwrite` が既存契約どおりに優先すること、別のローカル失敗がスキップにならないことを確認する。
- macOS/Linux の検証結果と、最終 SHA の repo 所定ゲートを PR に記録する。実共有やユーザーのファイルは使わない。

## レビューとユーザー決定 (2026-12-17)

PR #19 の反証レビュー (opus) で、ボリュームの種類によって全部のファイルが失敗する形と、途中で現れたものの扱いが時刻で分かれる形が出た。ユーザーの決定:

1. **macOS でも、排他の rename が使えなければ hard link に切り替える** (上の修正案の「Linux だけ」を変えた)。
2. **途中で現れたものは、種類に関わらず skip する** (ファイル・ディレクトリ・symlink (たどらない)・一覧の前からあった壊れた symlink)。インストールの時点で名前が取られていれば (EEXIST)、`.skip` と通知する。
   上の修正案の「確認できた通常ファイルだけ skip」は採らない。#17 (issue 280) のディレクトリを断るエラーと、同じ衝突で別のエラーになる形も、これで無くなる。
3. **排他の rename も hard link も使えないボリュームでは、名前が空いていることを確かめてから普通の rename で置く** (master と同じ窓が残る。上の修正案の「使えなければ失敗」は採らない)。
   使い捨てのディスクイメージで測った (macOS、2026-12-17。`renamex_np(RENAME_EXCL)` / `link()`): APFS は両方できる、FAT (MS-DOS) は排他の rename だけ、exFAT はどちらもできず ENOTSUP。
   2 を勧めたときに「exFAT でも link で通る見込み」と書いたのは誤りで、実測の後に 3 を聞いた。

## 進捗

- [x] 1〜3 を実装 (`smbInstallDownloadedFileSkippingExisting`。macOS の rename 未対応は ENOTSUP、link 未対応は macOS ENOTSUP・Linux EPERM / EOPNOTSUPP)。errno は path の領域を解放する前に読む
- [x] テスト: link への切り替え・確かめてから rename・断られた rename / link は skip にしない・途中のディレクトリ / symlink / 壊れた symlink を skip。
  変異で赤を確かめた: 確かめる段を外す → check-then-rename のテストが赤 / EEXIST を通常ファイルだけに戻す → ディレクトリ・symlink・壊れた symlink の 3 本が赤
- [x] `make lint`・macOS の `swift build`・Linux の全 unit (1363 件、失敗 0)。macOS のテストはこの Mac で build できないので CI に委ねる
- 範囲の外 (Fable の反証で出た): リモートのディレクトリの名前でローカルに壊れた symlink かファイルが途中で現れたときは、`createDirectory` が失敗として記録する (skip にならない)。ファイルだけを扱うこの issue では直していない
- 未実測: SMB・NFS でマウントしたフォルダの rename / link の対応
- 2 回目の反証 (Fable、1e908a5): P1 なし。採った: Linux の「未対応」の errno (rename の ENOSYS / EINVAL / EOPNOTSUPP、link の EPERM / EOPNOTSUPP) を全部テストで回す
  (テストは値を自分で並べ、実装の一覧を読まない) / 確かめてから移す間に現れたディレクトリ (rename が EISDIR) も skip にし、seam `beforeCheckedRename` で窓を作るテストを足した /
  壊れた symlink のテストを 2 つの切り替え先でも回す / 古い言い方の直し。Linux の errno は renameat2(2)・link(2) の記述で、実ボリュームでは未実測。
  記録だけ: install の失敗が skip の経路だけ POSIXError になる (Cocoa のエラーと同じく `SMBFailureKind.unclassified` なので continueOnError は変わらない。互換性の行に書く) /
  `resume && skipExisting && !overwrite` の途中の衝突のテストは無い (issue 225 のテストが分岐を守る。未確認) / link の後に staged の名前を消せないと 2 つ目の名前が残る (warning は出る)

## 完了 (2026-12-18)

- push した最終の先頭 75abe5b (master) の `bin/ci/verify-agent-push` が rc=0: Test run 50167964725・E2E run 50167964679・Performance run 50167964715 が success、
  性能の regression gate は PASS (監査のセッションが回した。run の結論は gh で確かめた)。この commit はこの issue の変更を含む
