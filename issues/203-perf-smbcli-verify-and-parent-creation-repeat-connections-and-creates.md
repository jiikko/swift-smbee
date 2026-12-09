# 203 (perf): smbcli の --verify と親ディレクトリの作成が、1 件ごとに接続と CREATE を繰り返す

起票日: 2026-12-05

## 概要

`smbcli` の再帰の転送の後の検証 (`--verify`) は、ファイル 1 件ごとに one-shot の API を呼び、そのたびに接続・認証・tree connect をやり直す。
`put --create-dirs` の親ディレクトリの作成も、祖先 1 段ごとに one-shot で接続する。`mput` は 1 本の session を使うが、ファイル 1 件ごとに親の全段へ CREATE を打ち直す。

performance 監査 (forge Minimum+。2026-12-05) の発見。調査の 3 体が一致した。**効果は見積もりで、実測は無い**。

## 詳細

### A. --verify が 1 件ごとに接続する

該当: `Sources/smbcli/SMBCLI.swift` の `verifyRecursiveDownloads`・`verifyRecursiveUploads`・`verifyRecursiveCopies`・`statForVerify`・`remoteHashForVerify`、`Sources/SMBee/SMBTransferVerification.swift` の `remoteSHA256Hex`

- `statForVerify` は `SMBee.stat(host:port:...)`、`remoteHashForVerify` は `SMBTransferVerification.remoteSHA256Hex(host:port:...)` を呼ぶ (どちらも one-shot。読み直した)。get / put の hash の検証 (`verifyLocalRemoteHash`) は `remoteSHA256Hex` を直接呼ぶ
- `cp -r --verify` は、size でも hash でも、ファイル 1 件につき 2 接続 (`verifyRemoteCopyPair`。コピー元とコピー先)
- 発火条件: `get -r` / `put -r` / `cp -r` に `--verify` を付けたとき、ファイルの数だけ
- [126](126-perf-library-recursive-transfer-reconnects-per-file.md) は転送の本体がファイルごとに接続する件で、検証の段は扱っていない。126 で再帰を session の層へ移すときに、同じ session で検証すれば一緒に閉じる

### B. 親ディレクトリの作成の繰り返し

該当: `Sources/smbcli/SMBCLI.swift` の `makeRemoteParentDirectories` (one-shot の `SMBee.makeDirectory` を祖先 1 段ごとに呼ぶ)、`Sources/smbcli/BatchCommands.swift` の `MPut` の `makeRemoteParentDirectories`・`sessionPathExists`

- `mput` はファイル 1 件ごとに `remoteParentDirectoryPaths` の全段へ `session.makeDirectory` を打ち、`nameCollision` を空の catch で捨てる (読み直した)。one-shot の側の `makeRemoteParentDirectories` も同じ空の catch
- 見積もり: 既にある祖先 1 段につき、失敗する CREATE が 1 往復 (作成は FILE_CREATE なので nameCollision で終わり、CLOSE は打たない)。1000 ファイル・深さ 3 で約 3000 往復に、新しく作った段の CREATE + CLOSE が足される
  (祖先には URL の path の段も入る。調査の報告の「約 6000 往復」は CLOSE を数えた分だけ多い)。同じディレクトリのファイルが続いても、毎回打ち直す
- `-r` ではファイルごとに stat もする。これは [140](done/140-bug-smbcli-mput-no-overwrite-existence-check-diverges-from-library.md) の方針 2 と同じ所
  - 140 で解消 (2026-12-09): `sessionPathExists` は消えた。`--no-overwrite` の本番の upload は stat を打たず、CREATE の衝突で skip を決める。stat が残るのは `--dry-run` と `--atomic-replace` のときだけ (ファイルごとに 1 往復の CREATE・QUERY_INFO・CLOSE。所要は未実測)

## 対応方針

1. A: `SMBClient.connect` の session を 1 本張り、`session.stat` と session の read stream で検証する (`withBatchSession` と同じ形)。`--verify size` で列挙の結果を使って stat を省く案は、大文字小文字・正規化の論点 (140) があるので後に回す
2. B: 1 回の実行の中で「作った、またはディレクトリだと確かめた」祖先の集合を持つ。
   `nameCollision` を受けただけで集合に入れない: 同じ名前の普通のファイルがあるときも `nameCollision` になるので ([195](195-chore-error-handling-audit-low-findings-and-rejections.md) の記録 7)、祖先 1 つにつき 1 回だけ stat で種別を確かめ、ディレクトリなら集合に入れ、ファイルなら error にする。
   空の catch には warn を出すか、上の確認に置き換える
3. B は 140 の方針 2・195 の記録 7 (条件は [125](125-refactor-operation-bodies-copied-across-three-entry-layers.md) で 4 か所を 1 つに寄せるとき) と同じ変更で決める。集合だけを先に足すと、その 2 つが決まった後に仕組みが 2 つ残る
4. 接続の数を unit で固定するには差し込み口が要る: `SMBClient` の one-shot (stat・read・connect など) は `makeTransport:` の引数を持つが、CLI が呼ぶ `SMBee` の facade (`SMBee.stat`・`SMBee.makeDirectory`) と `remoteSHA256Hex` は受けない。
   この経路の差し替えは `SMBTransportTestOverride` の static だけで、CLI のテストへ広げると並列の実行で順序に依る失敗になる。1 で session に載せれば、session を作る所 1 か所に引数で渡せる
5. `SHA256Accumulator` が chunk を `Data(chunk)` に写す点は、1 のついでに外す (SHA-256 の計算に比べて小さいので単独では扱わない)

## テスト

- CREATE と接続を数える fake で、「接続は 1 回」「親の CREATE は一意な祖先の数以下」を assert する。集合を外す変異で red を見る
- CLI の変更で wire の codec は変えないが、session の使い方が変わるので `bin/e2e/container-samba.sh` の CLI の smoke を回す

## 関連ファイル

- `Sources/smbcli/SMBCLI.swift`・`Sources/smbcli/BatchCommands.swift`
- `Sources/SMBee/SMBTransferVerification.swift`・`Sources/SMBee/SMBTransportTestOverride.swift`
- [125](125-refactor-operation-bodies-copied-across-three-entry-layers.md) (入口の 3 層の写し。寄せる作業と重なる)

## 進捗

- [ ] --verify を 1 本の session に載せる
- [ ] 親の作成の集合 (140・195 の記録 7 と一緒に)
- [ ] 接続の数を固定するテストの差し込み口
