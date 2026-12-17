# 309 (docs): 公開の型と DocC に、欠けた説明・日本語・内部の参照が残っている

起票日: 2026-12-18

## 概要

288 の G6 (ux) の検出 (G6B-03 の一部・G6B-07・G6B-09・G6B-13・G6C-08・G6C-09・G6D-06・G6D-07) をまとめたもの。どれも文書だけで、挙動は変わらない。

## 詳細

- G6B-09: 公開の doc に日本語と、利用者が辿れない参照がある。`SMBee` の enum の冒頭と `version` の「(暫定)」、`SMBProbe` の enum の doc の issue 146・`SMBClient.withSession`、`SMBClient.defaultRequestTimeout` の doc の issue 010・別 repo の issue・internal の
  `requestDidTimeOut`・`CommandSequenceWindow`、`SMBClientSession.read` / `withReadStream` の `knownSize` の doc の internal の `SMBSession.readFile`。
- G6B-13: 公開のモデル `SMBFileChange`・`SMBFileChangeAction` (`.other(UInt32)`)・`SMBChangeNotifyFilter`・`SMBChangeNotifyEvent` (`requiresRescan` と `.overflow`) と、
  `SMBee.resolveDFS`・`listFollowingDFS`・`readFollowingDFS` に doc が無い。`.overflow` で再走査することは、api-stability の表と、`SMBClientSession.watch` の `autoReconnect` の doc (再接続の後の `.overflow`) にしか無い。サーバの overflow と名前が読めない場合の扱いは型に書かれていない。
- G6C-08: `SMBDfsReferralResult.pathConsumed` の単位 (UTF-16 の byte 数) が書かれていない。`SMBClientTreeSession` とその操作、`SMBCredential` ("DOMAIN\\user" を分割しない)、
  `NWConnectionTransport`・`POSIXSocketTransport` に型の doc が無い。
- G6C-09: `public struct SMB2Header` (公開の宣言 18 個) に doc が無く、DocC の目次にも api-stability の「Not currently guaranteed」にも無い。
  `init` で不変条件を破った値を作れ、`encode()` がそれを投げる。internal にするか、保証外の一覧に載せるかは判断が要る (外の利用者は未確認)。
- G6D-06: `SMBDirectoryEntry.fileId` (FILE_ID_BOTH_DIR_INFORMATION の 8 byte の index。0 は nil) と `SMBCleanupFailureResource.file` の `fileId` (16 byte の open の handle) が同じ名前で別のもの。
  大きさが一覧では `fileSize`、stat では `size`。`SMBShareInfo.type`・`SMBAccessControlEntry.type/flags`・`SMBSecurityInfo.controlFlags` などの生の値の欄に doc が無い。
- G6D-07: DocC (SMBee.md・SessionsAndTrees) は `withTree` を「別の share へのアクセス」と案内するが、`SMBClientTreeSession` の公開の操作は一覧・stat・readlink・listShares・dfsReferral と close だけで、
  読み書きはできない (docs/coverage.md の「Full server/tree session split is future work」は session の分け方の話で、tree の読み書きを指してはいない)。`withTree` にも doc comment が無い。
- G6B-07: one-shot の download は親のディレクトリを作るが、session の download は作らない。done/125 は 2 つの downloadCore の差の表にこれを記録し、
  「寄せると挙動が変わるので、どちらに揃えるかを決めてから寄せる」と書いた (決定はしていない)。どちらの DocC にも書いていない。揃えるかは 125 の続きとして決め、それまでは差を DocC に書く。
- G6B-03 の一部: `SMBProbe.probe(host:port:makeTransport:)` に doc comment が無い。何も渡さないと `POSIXSocketTransport(timeout: nil)` を使うので、TCP は受け付けるが NEGOTIATE に答えないホストでは戻らない。
  上限は `SMBOperationDeadline.run(timeout:)` で包めば付く (`POSIXSocketTransport` の受信は取り消しで `interruptBlockingIO()` を呼ぶ。実測はしていない) ので、それを doc に書く。
  smbcli の `probe` は `--timeout` と `--operation-timeout` を既に通している。`timeout:` 引数を足すかは 306 の overload の揃えと一緒に決める (done/305 に却下の理由)。

## 対応方針

- 英語に直し、利用者に要る事実だけを残す (経緯はソースの `//` コメントへ移す)。
- 欠けた doc を 1〜2 行ずつ足す。`pathConsumed` の単位、`.overflow` で再走査すること、tree の session でできる操作、親のディレクトリの扱いを優先する。
- `SMB2Header` と `fileId` の名前の扱いは、公開の API の判断として別に決める (名前を変えるなら api-stability の Deprecated names の方針に従う)。

## 関連

124・125・130 (保証外の一覧)・155・195・305・288 (監査の記録。G6)

## 進捗

- [x] commit「docs: 公開の型と DocC の欠けた説明を足し、日本語と内部の参照を外す (issue 309)」
  - G6B-09: `SMBee` の冒頭と `version`、`SMBProbe` の enum の設計のメモ (`//` に移した)、`defaultRequestTimeout` (経緯は `//` に英語で移した)、`knownSize` の 2 つ
  - G6B-13: 変更通知の 4 つの型 (`.overflow` を出す 3 つの場面を書いた)、`SMBee` と `SMBClient` の DFS の関数 (path の形 `\\server\share[\path]`)
  - G6C-08: `pathConsumed` の単位、`SMBDfsResolvedPath`・`SMBDfsConnection` の `hops`、`SMBDfsReferral`、`SMBClientTreeSession`、`SMBCredential` (`DOMAIN\user` を分割しない)、2 つの transport
  - G6D-06: `fileId` が open の handle でないこと、`fileSize` と `size` が同じ値であること、`attributes`・`controlFlags`・ACE の `type`/`flags`・`SMBShareInfo.type`
  - G6D-07: `withTree` の doc と DocC (SMBee.md・SessionsAndTrees) に、tree の session は読み書きしないことを書いた
  - G6B-07: `SMBClientSession.download` と one-shot の `SMBClient.download` の doc に親のディレクトリの差を書いた
  - G6B-03 の doc: `SMBProbe.probe` に、上限が無いことと `SMBOperationDeadline.run` での付け方を書いた
  - 確かめたこと: macOS の swift build rc=0、make lint rc=0。DocC の build の検査は repo に無いので、symbol の link は宣言と手で突き合わせた
- [x] 残り (公開の API の判断): 下の「決定」の節。`SMB2Header` の型の doc に、1.0 まで仮の低水準の API であることを書いた。
  どちらも 306 (公開 API の揃え) と一緒に 1.0 の前に決める

## 決定 (2026-12-18。ユーザー指示で fable に判断を聞いて決めた)

- `SMB2Header` は公開のまま残し、「Not currently guaranteed」にも足さない。api-stability の 0.1 source contract が既に「raw SMB headers remain provisional low-level APIs until 1.0」と書いている。internal にするかは、ほかの wire codec と一緒に 1.0 で決める。
- `fileId` と `fileSize` / `size` は改名しない。改名には Deprecated names の手続き (deprecated の別名を 1.0 まで残す) が要り、doc に違いを書いたので、誤用の報告が来るまで据え置く。覆すなら deprecated の別名つきの改名にする。
