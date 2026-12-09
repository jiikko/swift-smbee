# 140 bug: smbcli の mput --no-overwrite の「リモートに同名があるか」の判定がライブラリと食い違い、stat の失敗を「無い」と読む

起票日: 2026-12-05
関連: [129](../129-bug-smbcli-mget-recursive-bypasses-library-guards.md), [146](../146-chore-duplication-audit-low-findings-and-rejections.md)

## 概要

`smbcli mput --no-overwrite` は、送る前に「リモートに同名があるか」を自分で調べる。調べ方が経路ごとに違い、ライブラリの upload (`CREATE` の結果の `nameCollision` で決める) とも違う。

- 再帰でない経路: 列挙した名前の `Set<String>` との完全一致 (`remoteExistingFileNames`)。ディレクトリは除く
- `-r` の経路: `sessionPathExists` が `session.stat` を呼び、**どんな error でも `false` (無い) を返す**

2026-12-05 の duplication 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の発見。実行での再現はしていない (コードを読んで導いた)。
main が確かめたこと: `Sources/smbcli/BatchCommands.swift` の `sessionPathExists` が `catch { return false }` であること。ログは出していない。
完全一致の照合・ディレクトリの除外 (`!$0.isDirectory`) は、反証レビューが確かめた。`upload` が `overwrite: !noOverwrite` で呼ばれることは main が確かめた。

## 発火条件

1. サーバが大文字と小文字を区別しない share で、リモートに `A.txt` があり、ローカルの `a.txt` を `mput --no-overwrite` で送る。事前の照合は「無い」と判定し、upload が `nameCollision` で失敗して、batch が途中で止まる (skip にならない)
2. 再帰でない経路で、リモートに同名のディレクトリがある。照合はディレクトリを除くので「無い」と判定し、同じく `nameCollision` で止まる (`-r` の経路は stat なので「在る」と判定して skip する)
3. `-r` で、stat が認証の失敗・接続断・時間切れで失敗する。「無い」と読んで upload へ進む。upload は `overwrite: !noOverwrite` で呼ばれ、`--no-overwrite` のときは FILE_CREATE になるので、上書きはしない。同名があれば `nameCollision` で batch が止まる (skip にならない)
4. 事前の照合と upload の間に別の client がファイルを作る (check-then-act)

## 対応方針

1. 先にテスト: 大文字と小文字だけが違う名前を、`CREATE` で衝突を返す fake に置き、mput の再帰でない経路・`-r`・ライブラリの `uploadDirectory` の 3 つで skip になることを assert する。stat が接続断で失敗する場合に upload へ進まないことも assert する
2. 事前の照合をやめ、ライブラリと同じく upload の `catch SMBError.nameCollision where noOverwrite` を skip として数える。check-then-act の窓も消える
3. `--dry-run` が事前の照合を要るなら、ライブラリの照合 (`SMBDirectoryEntrySelection`。`SMBClientSession.swift` にある) を package にして使う
4. 握り潰していた stat の失敗は、残すなら理由つきの warn を出す

## 関連ファイル

- `Sources/smbcli/BatchCommands.swift`: `MPut` の `remoteExistingFileNames` / `sessionPathExists` / `upload`

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

直した記述: 発火条件 3 (最初の本文は「上書きする」と書いたが、FILE_CREATE なので上書きはしない。起きるのは batch の停止)。足した事実: `-r` の経路は `--no-overwrite` が無くてもファイルごとに stat を打つ (余分な往復。レビューの指摘。main は未確認)。

## 進捗

- [x] 修正 (2026-12-09): 事前の照合を、再帰でない経路と `-r` の両方で `session.stat` の 1 つにした (`remoteNameIsTaken`)。stat が `SMBError.notFound` を返したときだけ「無い」と読み、ほかの失敗 (Ctrl-C・接続断・権限) は batch を止める。大小だけが違う名前・同名のディレクトリは、サーバの判定で「在る」になる。upload の `nameCollision` は `--no-overwrite` のとき skip として数える (`uploadUnlessNameIsTaken`。ライブラリの `uploadDirectory(skipExisting:)` と同じ)。これで check-then-act の窓も skip になる。stat は `--no-overwrite` のときだけ打つ (前は `-r` で `--no-overwrite` が無くても打っていた)
  - 対応方針 2 (事前の照合をやめる) は採らなかった: `--dry-run` は照合が要り、`--atomic-replace` は一時ファイルへ全部を送った後の rename で衝突に気づくので、照合が無いと送り終わってから skip になる。1 ファイルに 1 往復の stat を残し、照合はサーバに任せた。対応方針 3 (`SMBDirectoryEntrySelection` を package にする) は、stat に寄せたので要らなくなった
  - テスト: unit 2 本 (`testNoOverwriteReadsOnlyNotFoundAsAFreeName`・`testNoOverwriteCountsANameCollisionAtUploadAsASkip`)。scripted transport で mput を通す `testMPutNoOverwriteSkipsANameTheServerHasAndCountsACollisionAtUploadAsASkip` (stat が見つける → upload しない / stat は無い・upload の CREATE が衝突 → 成功で終わる / stat が access denied → 止まる)。smoke (`bin/e2e/smbcli-smoke.sh`) に、リモートの `one.txt` に対するローカルの `ONE.txt` と、リモートのディレクトリ `dir.txt` に対するローカルのファイル `dir.txt` を、再帰でない経路と `-r` で `--no-overwrite` で送り、2 件とも skip になる段を足した
  - 変異 (Linux container): 衝突の catch を外す → 2 本が赤 / stat のどの失敗も「無い」と読む (前の挙動) → 2 本・5 assert が赤 / 事前の照合を外す → 2 本が赤。smoke は、commit 済みの `BatchCommands.swift` で build した smbcli だと `ONE.txt: The name already exists (… STATUS_OBJECT_NAME_COLLISION)` で落ち、直した後は通る (Apple container の Samba、smb302-encrypted-required。container-samba.sh の `swift test` はこの Mac で動かないので、Samba の container だけを同じ設定で起こし、macOS で build した smbcli で smoke を回した)
  - 全体 1181 本 (skip 30) 失敗 0、make lint rc=0、macOS の swift build rc=0
- 実装の反証レビュー (2026-12-09、opus の read-only 1 体。4126aba に対して) と、それを受けた直し:
  - P2 (直した): 再帰でない経路で、読めない既存のファイル (mode 000・他人の所有) と他の client が共有なしで開いているファイルは、前の列挙では skip だったのに、stat が ACCESS_DENIED・SHARING_VIOLATION で batch を止めるようになった (stat は FILE_READ_DATA で開く)
  - P2 (直した): skip するファイルごとに stat の往復 (CREATE・QUERY_INFO・CLOSE) が増え、量を測っていなかった
  - 直した形: 本番の upload は stat を打たず、upload の FILE_CREATE が名前の使用を判定する (対応方針 2 に戻した)。stat を打つのは、CREATE を送らない `--dry-run` と、rename まで衝突に気づかない `--atomic-replace` だけ。stat の SHARING_VIOLATION は「在る」と読む
  - smoke で分かったこと: Samba 4.19 は、ディレクトリがある名前への FILE_CREATE に衝突ではなく `STATUS_FILE_IS_A_DIRECTORY` を返す。`--no-overwrite` のときは、これも skip として数える (stat の経路でもディレクトリは「在る」になる)。ライブラリの `uploadDirectory(skipExisting:)` は衝突だけを skip にするので、同名のディレクトリでは失敗する (ライブラリはこの issue では変えていない)
  - テスト: scripted transport で mput を通すテストを、stat なしの本番の upload (CREATE の衝突 → skip、CREATE 1 本だけ)・`--dry-run` の stat が見つける・`--atomic-replace` の rename の衝突 (temp を CLOSE して delete-on-close の CREATE と CLOSE で消し、skip で終わる)・`--dry-run` の stat が access denied で止まる、の 4 つにした。unit に sharing violation と FILE_IS_A_DIRECTORY を足した。smoke の大小・ディレクトリの段は、本番の upload・`-r`・`--dry-run` の 3 つで回す
  - 変異 (Linux container): stat をいつも打つ → 赤 / `--dry-run` で stat を打たない → 赤 / sharing violation を「在る」と読まない → 赤 / 衝突の catch を外す → 赤。smoke は、FILE_IS_A_DIRECTORY を skip にしない形で `dir.txt: The path is a directory (… STATUS_FILE_IS_A_DIRECTORY)` で落ちた (Apple container の Samba、smb302-encrypted-required)。全体 1183 本 (skip 30) 失敗 0、make lint rc=0
  - 受容 (P3): DELETE_PENDING のファイルへの stat・CREATE は `unsupported` で batch を止める (前の列挙で skip になっていたかは未確認)。`--progress` では、衝突で skip になるファイルも名前と進捗の行を先に出す。ローカルの名前の `:` は stream の書式としてサーバへ届く (前からある)。`--dry-run --no-overwrite` は、ファイルごとに stat の往復を打つ (所要は未実測)
