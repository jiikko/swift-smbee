# 162 bug: smbcli mput の再帰でない走査だけが symlink を辿って中身を送る

起票日: 2026-12-05
関連: [141](../141-design-local-recursive-walk-differs-between-put-and-mput.md), [done/028](028-security-recursive-upload-may-follow-local-symlinks.md), [163](../163-chore-entry-parity-audit-low-findings-and-rejections.md)

## 概要

ローカルのファイルを選んで upload する入口は 3 つある。
- ライブラリの再帰の upload (`SMBClientAPI.swift`): `isSymbolicLink == true` を飛ばす (done/028)
- `smbcli mput -r` (`BatchCommands.swift` の `localRecursiveBatchGlobEntries`): `.isSymbolicLinkKey` を見て飛ばす
- `smbcli mput` (再帰でない。`localBatchGlobEntries`): `FileManager.fileExists(atPath:isDirectory:)` で directory でないものを選ぶ。`fileExists` は symlink を辿るので、link の先がファイルなら選ばれ、中身が送られる

2026-12-05 の entry-parity 監査 (forge Minimum+) の発見 (N2)。main が `localBatchGlobEntries` と、symlink を見る 2 か所 (`grep -n isSymbolicLink`) を読んで確かめた。

## 詳細

### 発火条件

upload 元の dir に、dir の外のファイル (例: `~/.ssh/id_ed25519`) を指す symlink が glob に当たる名前で置かれている。`smbcli mput` はその中身をリモートへ送る。`mput -r` と `put -r` は飛ばす。silent。
攻撃者が制御できる経路: upload 元の dir に書ける別の利用者・展開した archive に含まれる symlink。自分で作った dir だけを送る利用者には当たらない。

### 同じ関数のほかの差 (反証レビューの読み。重さは symlink より低い)

- `fileExists` は directory でないものを全部選ぶので、FIFO・socket・device も選ばれる (FIFO は upload の読み取りで止まりうる)。`mput -r` の走査は `isRegularFile == true` に限る
- `*` が dotfile にも当たる (`fnmatch` に FNM_PERIOD が無い)。`mput -r` は隠しファイルを飛ばし、ライブラリの再帰の upload は含める (141 の判断と同じ話)
- upload の段で symlink をもう一度断る検査は無い (`FileHandle(forReadingFrom:)` が辿る)。単一の `put <symlink>` も辿るが、利用者が名指ししたものなので、ここでは数えない

## 対応方針

1. ローカルのファイルを選ぶ処理を 1 つの関数にまとめ、symlink を飛ばす判定を 1 か所に置く。再帰でない走査も、深さ 1 の走査として同じ関数を通す (141 の走査の統合に含める)
2. テスト: 既にある `testLocalRecursiveBatchGlobEntriesSkipsSymlinks` の再帰でない形を足し、判定を外すと赤になることを見る

CLI だけの変更。smoke は要らない。

## 進捗

- [x] 修正とテスト (最小の対応。141 の走査の統合は 141 に残す。ユーザーのキューの指示 2026-12-05)
- [x] 872cc60 の verify-agent-push (rc=0、2026-12-06)

## 結果 (2026-12-05)

commit `fix(smbcli): mput は -r が無くても通常のファイルだけを送り、symlink の先を送らない (issue 162)`:
- 通常のファイルの判定を `isLocalBatchUploadCandidate` (`Sources/smbcli/BatchCommands.swift`) に置き、`localBatchGlobEntries` と `localRecursiveBatchGlobEntries` の両方から呼ぶ。
  symlink・FIFO・socket・device は選ばない
- resource values は link 自身を表すので、symlink は `isRegularFile == false` になる (2026-12-05 に Darwin (Swift 6.4。`swift` script) と Linux (container の corelibs) で実測。
  壊れた link も同じ)。再帰の走査にあった `isSymbolicLink` の判定は、外しても緑のままの等価な分岐だったので外した
- テスト `testLocalBatchGlobEntriesPickOnlyRegularFiles` (再帰だけを見ていた前のテストを広げた): ファイルへの link・dir の外の dir への link・壊れた link・FIFO・sub dir を置き、
  両方の走査が `plain.txt` だけを選ぶ。変異: 再帰でない走査を `fileExists` に戻す / 再帰の走査を `fileExists` に置き換える / 判定を `isSymbolicLink != true` だけにする、の 3 本とも red
- 「詳細」の dotfile (`*` が隠しファイルに当たる) は直していない (141 の判断)

### 反証レビュー (opus、1 周。P1 なし)

- 採った: dir の外の dir への link を辿らないことを fixture で固めた (enumerator の今の挙動を固めるだけで、変異は作れなかった)
- 記録 (P2): 再帰でない走査は、一覧の後・判定の前に消えたエントリで `resourceValues` が throw し、mput 全体が止まる (前は `fileExists == false` で黙って飛ばしていた)。
  何も送る前に止まるので途中の状態は残らず、再帰の走査は前から同じ挙動。窓はマイクロ秒で再現できないので直していない。
  再提起の条件: 回転するログなどで実際に mput が止まった報告 (そのときは `CocoaError.fileReadNoSuchFile` だけを飛ばし、warn を出す)
- 記録 (P3、前からある): 選ぶのは lstat の結果でも、upload は `FileHandle(forReadingFrom:)` で開き link を辿る (`O_NOFOLLOW` 無し)。選んだ後に symlink へ差し替える TOCTOU が残る。
  直すなら `O_NOFOLLOW` で開いて `fstat` する。141 の走査の統合と一緒に見る
- 壊せなかった: `standardizedFileURL` (`..` が無ければ link を解かない)・platform (macOS と Linux だけ)・hard link やネットワークの mount の通常のファイル
