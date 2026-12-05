# 160 bug: download の overwrite: false の仕上げが、one-shot と session で違う

起票日: 2026-12-05
関連: [125](../125-refactor-operation-bodies-copied-across-three-entry-layers.md), [149](../149-bug-linux-replace-item-backup-name-is-fixed-literal.md), [163](../163-chore-entry-parity-audit-low-findings-and-rejections.md)

## 概要

download は、一時ファイルに書いてから宛先へ置く。置く処理が 2 つの入口で違う。
- one-shot (`SMBClientAPI.swift` の `SMBClient.downloadCore`): `if overwrite, fileExists(destination) { smbReplaceItem } else { moveItem }`。`overwrite: false` で、転送の間に宛先が作られていたら `moveItem` が失敗する
- session (`SMBClientSession.swift` の `downloadCore`): `if fileExists(localFile) { smbReplaceItem } else { moveItem }`。`overwrite` を見ずに置き換える

2026-12-05 の entry-parity 監査 (forge Minimum+) の発見 (N2)。2 体が独立に同じ差を報告した (medium 1・low 1)。
main が 2 つの仕上げの行を読んで確かめた。転送の前の検査は両方にある (session は `if !overwrite && fileExists { throw … "local destination already exists" }`、one-shot は `guard overwrite || resume || !fileExists`)。差は、転送の間に宛先が作られた場合だけ。

## 詳細

### 発火条件

session の download を `overwrite: false` で呼び、転送の間に別のプロセスが宛先を作る。one-shot は失敗し (宛先は残る)、session は後から作られたファイルを置き換える (silent)。

## 対応方針

1. 一時ファイルを宛先へ置く処理を 1 つの internal の関数 (`overwrite` を引数に取る) にして、両方の `downloadCore` から呼ぶ。125 で download を 1 本にするときの最初の一歩になる
2. テスト: `SMBDownloadTestSeams.beforeDestinationInstall` で宛先を作り、`overwrite: false` のとき両方の入口が失敗して宛先が残ることを確かめる
3. smbcli の `mget --no-overwrite` も同じ窓を持つ (監査のエージェントの読み)。140 と一緒に見る

ローカルのファイル操作だけの変更。wire は変わらない。

## 進捗

- [x] 仕上げの関数を 1 つにする
- [x] テスト
- [x] push と verify-agent-push (a420120 で rc=0。Test・E2E・Performance)
- [x] ディレクトリの download (`atomic: true`) で `overwrite: false` の拒否を見るテストを足し、呼び出しに `overwrite: true` を渡す変異で red を確かめる (反証レビューの指摘)。
  commit `test: atomic のディレクトリの download も overwrite: false なら既にある宛先を残す (issue 160)`: `testDownloadDirectoryAtomicWithoutOverwriteKeepsExistingDestination`。
  変異 (`downloadDirectory` の `smbInstallDownloadedItem` に `overwrite: true`) は最初の XCTFail で red。成功のテストの台本は `twoFileDirectoryDownloadTransports` に寄せた。
  反証レビュー (opus) は壊せなかった (`downloadDirectory` には staging の前の存在の検査が無いので、error は仕上げの関数からしか出ない)。記録: 2 本のファイルの transport が使い切られたことは見ていない
- [x] 872cc60 の verify-agent-push (rc=0、2026-12-06)

## 結果 (2026-12-05)

commit `fix: session の download も overwrite: false なら転送の間にできた宛先を置き換えない (issue 160)`:
- `smbInstallDownloadedItem(_:at:overwrite:fileManager:)` (`Sources/SMBee/SMBLocalTransferHelpers.swift`) に、一時ファイル (ディレクトリの download では staging のディレクトリ) を宛先へ置く処理をまとめた。
  宛先があれば `overwrite` のときだけ `smbReplaceItem`、無ければ `invalidValue("local destination already exists")` (転送の前の検査と同じ error)。宛先が無ければ `moveItem`
- 呼び出し元は 3 つ: one-shot の `SMBClient.downloadCore`、session の `downloadCore`、ディレクトリの download (同じ判定の写しだった `replaceDownloadedDirectory` は消した)
- 挙動の変化: session は `overwrite: false` で転送の間にできた宛先を置き換えなくなった。one-shot は同じ場面の error が `moveItem` の Foundation の error から `invalidValue` に変わった
- smbcli の `mget --no-overwrite` は `session.download(overwrite: false)` を通るので、転送の間にできた宛先を置き換えなくなった。ただし、その場面では error になり、batch 全体が途中で止まる (skip には数えない)。skip にするかは 140 と一緒に決める

テスト: `SMBDownloadTests.testDownloadWithoutOverwriteKeepsADestinationCreatedDuringTheTransfer`。`SMBDownloadTestSeams.beforeDestinationInstall` で宛先を作り、
one-shot と session の両方が `invalidValue("local destination already exists")` で失敗し、宛先の中身が残り、一時ファイルが残らないことを見る。
変異 (mutate-verify): session の呼び出しに `overwrite: true` を渡すと session の段で red、one-shot の呼び出しに渡すと one-shot の段で red。

ローカルのファイル操作だけの変更で wire は変わらない (smoke は要らない)。

反証レビュー (opus 1 周):
- 壊せなかった: 古い error (Foundation の file-exists) に合わせている呼び出し元は無い (Sources・Tests・smbcli を grep して 0 件)。`overwrite: true` の真理値表は新旧で同じ。resume の枝は helper を通らない。
  ディレクトリの download は旧 `replaceDownloadedDirectory` と分岐の順も同じ。失敗の経路は 3 か所とも一時ファイル / staging を消してから投げる。テストの catch は error の完全一致で、seam まで届かない失敗は別の error で落ちる
- 採る (未着手): ディレクトリの download の `overwrite: false` の拒否にテストが無く、呼び出しに `overwrite: true` を渡す変異は緑のまま通る見込み (レビュワーの読み。実行していない) → 進捗の残り
- 記録だけ:
  - 宛先が辿れる symlink なら、`overwrite: false` で断るようになった。壊れた symlink は旧も新も「無い」と判定して `moveItem` に進む。悪化は無い
  - 拒否の判定 (`fileExists`) と `moveItem` の間の小さな窓は、one-shot では前からある。閉じるなら `renamex_np(RENAME_EXCL)` / `renameat2(RENAME_NOREPLACE)` の領域
  - Linux の `smbReplaceItem` の backup の名前の不具合は 149 の範囲。session の `overwrite: false` はこの枝に入らなくなったので、踏む経路は減った
