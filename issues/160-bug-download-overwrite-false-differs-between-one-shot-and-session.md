# 160 bug: download の overwrite: false の仕上げが、one-shot と session で違う

起票日: 2026-12-05
関連: [125](125-refactor-operation-bodies-copied-across-three-entry-layers.md), [149](149-bug-linux-replace-item-backup-name-is-fixed-literal.md), [163](163-chore-entry-parity-audit-low-findings-and-rejections.md)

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

- [ ] 仕上げの関数を 1 つにする
- [ ] テスト
