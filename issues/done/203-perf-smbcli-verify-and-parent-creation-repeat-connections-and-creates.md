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
- [126](../126-perf-library-recursive-transfer-reconnects-per-file.md) は転送の本体がファイルごとに接続する件で、検証の段は扱っていない。126 で再帰を session の層へ移すときに、同じ session で検証すれば一緒に閉じる

### B. 親ディレクトリの作成の繰り返し

該当: `Sources/smbcli/SMBCLI.swift` の `makeRemoteParentDirectories` (one-shot の `SMBee.makeDirectory` を祖先 1 段ごとに呼ぶ)、`Sources/smbcli/BatchCommands.swift` の `MPut` の `makeRemoteParentDirectories`・`sessionPathExists`

- `mput` はファイル 1 件ごとに `remoteParentDirectoryPaths` の全段へ `session.makeDirectory` を打ち、`nameCollision` を空の catch で捨てる (読み直した)。one-shot の側の `makeRemoteParentDirectories` も同じ空の catch
- 見積もり: 既にある祖先 1 段につき、失敗する CREATE が 1 往復 (作成は FILE_CREATE なので nameCollision で終わり、CLOSE は打たない)。1000 ファイル・深さ 3 で約 3000 往復に、新しく作った段の CREATE + CLOSE が足される
  (祖先には URL の path の段も入る。調査の報告の「約 6000 往復」は CLOSE を数えた分だけ多い)。同じディレクトリのファイルが続いても、毎回打ち直す
- `-r` ではファイルごとに stat もする。これは [140](140-bug-smbcli-mput-no-overwrite-existence-check-diverges-from-library.md) の方針 2 と同じ所
  - 140 で解消 (2026-12-09): `sessionPathExists` は消えた。`--no-overwrite` の本番の upload は stat を打たず、CREATE の衝突で skip を決める。stat が残るのは `--dry-run` と `--atomic-replace` のときだけ (ファイルごとに 1 往復の CREATE・QUERY_INFO・CLOSE。所要は未実測)

## 対応方針

1. A: `SMBClient.connect` の session を 1 本張り、`session.stat` と session の read stream で検証する (`withBatchSession` と同じ形)。`--verify size` で列挙の結果を使って stat を省く案は、大文字小文字・正規化の論点 (140) があるので後に回す
2. B: 1 回の実行の中で「作った、またはディレクトリだと確かめた」祖先の集合を持つ。
   `nameCollision` を受けただけで集合に入れない: 同じ名前の普通のファイルがあるときも `nameCollision` になるので ([195](../195-chore-error-handling-audit-low-findings-and-rejections.md) の記録 7)、祖先 1 つにつき 1 回だけ stat で種別を確かめ、ディレクトリなら集合に入れ、ファイルなら error にする。
   空の catch には warn を出すか、上の確認に置き換える
3. B は 140 の方針 2・195 の記録 7 (条件は [125](../125-refactor-operation-bodies-copied-across-three-entry-layers.md) で 4 か所を 1 つに寄せるとき) と同じ変更で決める。集合だけを先に足すと、その 2 つが決まった後に仕組みが 2 つ残る
4. 接続の数を unit で固定するには差し込み口が要る: `SMBClient` の one-shot (stat・read・connect など) は `makeTransport:` の引数を持つが、CLI が呼ぶ `SMBee` の facade (`SMBee.stat`・`SMBee.makeDirectory`) と `remoteSHA256Hex` は受けない。
   この経路の差し替えは `SMBTransportTestOverride` の static だけで、CLI のテストへ広げると並列の実行で順序に依る失敗になる。1 で session に載せれば、session を作る所 1 か所に引数で渡せる
5. `SHA256Accumulator` が chunk を `Data(chunk)` に写す点は、1 のついでに外す (SHA-256 の計算に比べて小さいので単独では扱わない)

## テスト

- CREATE と接続を数える fake で、「接続は 1 回」「親の CREATE は一意な祖先の数以下」を assert する。集合を外す変異で red を見る
- CLI の変更で wire の codec は変えないが、session の使い方が変わるので `bin/e2e/container-samba.sh` の CLI の smoke を回す

## 関連ファイル

- `Sources/smbcli/SMBCLI.swift`・`Sources/smbcli/BatchCommands.swift`
- `Sources/SMBee/SMBTransferVerification.swift`・`Sources/SMBee/SMBTransportTestOverride.swift`
- [125](../125-refactor-operation-bodies-copied-across-three-entry-layers.md) (入口の 3 層の写し。寄せる作業と重なる)

## 進捗

- [x] --verify を 1 本の session に載せる (2026-12-09): `get -r` / `put -r` / `cp -r` の検証は `withRemoteVerifySession` が張る 1 本の session で、全部のファイルを stat・read stream で読む (`RemoteVerifyReader`)。`cp -r` は `sameShareEndpoints` で同じ share に限られるので、コピー元とコピー先を同じ session で読む。単体の get / put / cp は今までどおり one-shot (`RemoteVerifyReader.oneShot`。1 回だけなので接続を分けても差が無い)。`SMBTransferVerification.remoteSHA256Hex(session:path:)` を足し、`SHA256Accumulator` の `Data(chunk)` の写しを外した (`SHA256.update(data:)` は `[UInt8]` を受ける)
- [x] 親の作成の集合 (2026-12-09): `RemoteParentDirectoryMaker` (BatchCommands.swift) に `mput` と `put --create-dirs` の 2 か所を寄せた。1 回の実行の中で作った・ディレクトリと確かめた祖先を覚え、同じ祖先へ CREATE を打ち直さない。`nameCollision` のときは 1 回 stat し、ファイルなら `notADirectory` で止める (195 の記録 7 の CLI の 2 か所)。`put --create-dirs` は祖先 1 段ごとの one-shot の接続をやめ、1 本の session で作る。library の `createDirectoryIfNeeded`・`copyDirectory` の 2 か所 (宛先そのもの) は 125 で寄せるときのまま残る。集合の鍵は path の文字列そのもので、大文字小文字だけが違う祖先は別に数える (往復が 1 つ増えるだけで誤りにはならない)
- [x] 接続の数を固定するテスト (2026-12-09): 既存の CLI のテストと同じ `SMBTransportTestOverride` の差し込み口 (SMBCLIAtomicReplaceTests の `run` が「接続は 1 回」を assert する) で足した。`verifyRecursiveUploads`・`verifyRecursiveCopies` を internal にして直接呼ぶ
  - テスト: `testRecursiveVerifyReadsEveryFileOnOneConnection` (upload 2 件・copy 2 件の size の検証が 1 接続)、`testRecursiveMPutMakesEachParentOnceAndConfirmsAnExistingOneIsADirectory` (`sub` は衝突して stat 1 回、`sub\deep` は作る、後のファイルは祖先に CREATE を打たない)、`testMPutStopsWhenAParentNameIsAFile`。3 回続けて緑
  - 変異: 集合を外す → 祖先のテストが赤。空の catch に戻す → 2 本が赤。再帰の upload の検証を one-shot に戻す → 接続のテストが赤
  - CLI の smoke (container Samba、smb302-encrypted-required・smb311-signing-required): `put -r --verify hash`・`put -r --replace --verify size`・`mput -r` を 2 回 (2 回目は祖先が既にある)・`put --create-dirs --verify hash`・祖先の名前がファイルのとき `STATUS_NOT_A_DIRECTORY` で止まる・`cp -r --verify hash`・`cp -r --replace --verify size`・`get -r --verify hash` の読み戻しが元と一致。両プロファイルとも Samba の起動待ちが 1 回時間切れになり、回し直しで通った
  - 全体 1201 本 (skip 31) 失敗 0 (Linux container)、make lint rc=0、macOS の swift build rc=0
  - 往復の数の前後の実測は無い (手元の container は RTT が小さい)。見積もりは本文の「詳細」のまま
- [x] 反証レビュー (opus、read-only、e39d252 を読んだだけ。2026-12-09)。指摘 P2 2 件・P3 4 件。2 件を直し、残りは記録
  - 直した (P2): 再帰の --verify が、接続が切れたときの再試行を失っていた。以前は 1 ファイルごとの one-shot が `SMBClient.withSession` の再試行 (`isSMBConnectionLoss`) を通っていた。大きなローカルのファイルを hash する間に NAS が idle の session を切ると、次のファイルで exit 5 になって残りが照合されない。`RemoteVerifyConnection` (SMBCLI.swift) で、transport が閉じた・時間切れのときに新しい session で 1 度だけ照合し直す。テスト `testRecursiveVerifyChecksAFileAgainOnANewConnectionAfterALoss` は、再試行を外す変異で赤
  - 直した (P2): 親の名前がファイルのとき、作った status `notADirectory` (exit 1) を返していた。Samba で測ると (2026-12-09、smb302-encrypted-required)、ファイルを通るパスの CREATE も MKDIR も `STATUS_OBJECT_PATH_NOT_FOUND` (exit 4) を返す。`RemoteParentDirectoryMaker` を `notFound` (0xC000003A) に変え、exit code を以前と同じ 4 に戻した (`put --create-dirs --json` は `"exitCode":4`)。Windows・macOS SMBX は測っていない
  - 直した (P3): doc コメントの位置 (`withBatchFileContext` の説明が `makeRemoteParentDirectories` の上へずれていた)
  - 記録 (P3): 既にある祖先は、失敗する MKDIR に加えて stat (CREATE・QUERY_INFO・CLOSE。ディレクトリでは Samba が最初の CREATE を FILE_IS_A_DIRECTORY で断るので CREATE が 2 回) が 1 回の実行に 1 度かかる。以前はファイルごとに祖先 1 段あたり MKDIR が 1 往復だった。数ファイルを深い既存の木へ送る `mput` では往復が増える。ディレクトリとファイルを見分けるための費用として受け入れ、`RemoteParentDirectoryMaker` のコメントに書いた。前後の往復の数は測っていない
  - 記録 (P3): hash の検証・`verifyRecursiveDownloads`・`put --create-dirs` の 1 本の session は unit のテストが固定していない (one-shot に戻しても緑のまま。CLI の smoke でだけ通る)
  - 記録 (P3): `--operation-timeout` は 1 ファイルの照合ごとに掛かり、最後の session の close は deadline の外で走る。照合が時間切れになった後、close の待ちの分だけ上限を超えうる。以前は one-shot の close が deadline の中だった。close の待ちは transport の上限で止まるので、ここでは直していない
  - 反証できなかったもの: 1 ファイルごとの deadline、`--continue-on-error` の扱い、`cp -r` が同じ share に限られること、集合の鍵、dry run、symlink の stat、消した helper の呼び出し元が 0 件であること
- 2026-12-09: [202](../202-perf-create-response-attributes-discarded-then-requeried.md) で stat が CREATE と CLOSE だけになった (ディレクトリは CREATE が 2 回)。上の記録の「CREATE・QUERY_INFO・CLOSE」は 202 の前の数
