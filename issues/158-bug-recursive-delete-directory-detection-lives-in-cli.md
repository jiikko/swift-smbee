# 158 bug: 再帰の delete で対象が directory かを決める判断が CLI にしか無い

起票日: 2026-12-05
関連: [157](done/157-bug-recursive-delete-of-share-root-removes-contents.md), [163](163-chore-entry-parity-audit-low-findings-and-rejections.md)

## 概要

`smbcli rm` は `directory: directory || recursive` をライブラリに渡す (`Remove.run`)。`-r` を付けると、対象を directory として扱う判断を CLI が行っている。
ライブラリの `deleteRecursively` は `if directory { 列挙して子を消す }` で、`directory` が false なら中身を辿らずに対象の delete だけを行う。
再帰でない `deleteNonRecursive` は、`fileIsADirectory` を受けたら `directory: true` で開き直す。再帰の方には、この開き直しが無い。

2026-12-05 の entry-parity 監査 (forge Minimum+) の発見 (N1 + N2)。2 体が報告し、反証の担当が逆向きを足した。
main が `Remove.run` の該当行・`deleteRecursively`・`deleteNonRecursive` を読んで確かめた。実サーバの status は測っていない。

## 詳細

### 発火条件

- ライブラリを直接呼ぶ: `SMBee.delete(… path: "dir", recursive: true)` (`directory` を省く)。対象が directory なら、中身を辿らずに `.delete(path:directory: false)` で開く。createOptions に NON_DIRECTORY_FILE が入るので、空の directory でも `fileIsADirectory` で失敗するはず (未実測)。`dryRun: true` では、対象の delete 1 行だけを計画として出す (実際の実行と違う計画。silent)
- 逆向き (CLI): `smbcli rm -r smb://host/share/file.txt`。`directory: true` でファイルを開くので、`STATUS_NOT_A_DIRECTORY` で失敗するはず (未実測)。`-r` を付けない `rm` なら消える

### テスト

`Tests` の `recursive: true` の delete は 11 か所 (E2E 9・`SMBeeOperationTimeoutTests` 1・`SMBSessionOperationTests` の `deleteRecursively` の直呼び 2) で、全部 `directory: true` を渡している (反証レビューの grep)。`directory` を省いた再帰の経路を通るテストは無い。

## 対応方針

1. 種類の判定を `deleteRecursively` の頭に 1 つ置き、CLI の `|| recursive` を外す。`fileIsADirectory` からの開き直しだけを足すと、逆向き (ファイルに `directory: true`) が残る。両方向を 1 回で決める形 (開いて属性を見る・`fileIsADirectory` と `notADirectory` の両方で開き直す) を先に決める
2. reparse point の扱い (`.deleteReparsePoint`) を変えない
3. 往復が増えるかを `SMBeePerformanceRegressionTests` で見る
4. unit の台本 (`InMemoryTransport` に積む応答) に書く status (`STATUS_FILE_IS_A_DIRECTORY`・`STATUS_NOT_A_DIRECTORY`) を、E2E で実サーバが返す値と突き合わせる。fake は台本どおりに返すだけなので、台本が実サーバと違うと、テストは緑のまま実サーバで失敗する。E2E に `directory` を省いた再帰の delete を 1 本足す

wire に出る要求が変わるので、make test → commit → smoke の順で進める。

## 設計 (2026-12-06。opus の反証レビューの後)

depth 0 だけで種類を決める (depth > 0 は列挙の `entry.isDirectory` のまま)。申告 (`directory`) は往復を減らすための手掛かりにし、結果は申告に依らない。

- dryRun: 申告に関わらず list-open (読み取りの CREATE) で確かめる。通れば directory として計画、`notADirectory` ならファイルとして 1 行
- 申告が directory: list-open。`notADirectory` ならファイルとして消す
- 申告がファイル: delete-open。`fileIsADirectory` なら list-open から directory として再帰する
- 開き直しは `continueOnError` の collector の外に置く (list-open の失敗は、申告が directory のときと同じく必ず throw)。種類の判定は 1 つの helper に寄せる
- CLI の `directory || recursive` は残す (`rm -r dir` に 1 往復を足さないため)。CLI とライブラリで結果が同じことをテストで確かめる

### 反証レビュー (opus、設計) の扱い

- 採った: continueOnError と開き直しの順序 (P2)・dryRun を 1 つの規則にする (simpler shape)・CLI は true のまま (P2。delete の往復の契約は perf のテストに無いので新しく書く)・dryRun で無い path が error になることを DocC に書く (P2)
- 決めた (P1): Samba が辿る symlink が directory を指すとき、申告がファイルのライブラリの呼び出しも、その先の中身を消す。今の CLI (`rm -r` は常に申告 directory) と depth > 0 の子 (Samba が directory と見せる symlink は辿る) と同じ扱いで、
  サーバが返す属性からは symlink だと見分けられない。DocC に書く。E2E の fixture に POSIX の symlink が無いので、実サーバでは未実測 (fixture を足すときに確かめる)
- 記録: 消す権限が無いとき、型の検査より先に ACCESS_DENIED が来ると開き直しは働かない (順序は未実測。権限を絞った share の E2E が無い)。親の要素がファイルの path (`a.txt\b`) で NOT_A_DIRECTORY が来ると、ファイルとして 1 回開き直して同じ error で終わる (往復 1 本だけ)

## 進捗

- [x] 判定の形を決める (2026-12-06。上の設計)
- [ ] 修正・unit・E2E
- 157 で解消 (2026-12-05) したのは root の再帰の delete を断ることだけ (ライブラリの `SMBPath.validateRecursiveDeleteTarget`)。この issue の本題 (directory の判定が CLI にある) は継続
