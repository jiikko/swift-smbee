# 302 (ux): 利用者に届くエラー文に内部の語・Swift の case の並び・10 進の status が入る

起票日: 2026-12-18

## 概要

288 の G6 (ux) の検出 (G6A-01・G6D-02・G6C-04・G6C-06・G6D-08・G6C-10・G6B-11) をまとめたもの。
`errorDescription` は人が読む文で、NT status は `0xC0000034 STATUS_...` の形で出す、と docs/api-stability.md は約束している (222)。
いくつかの経路はこれと食い違う。どれも error 自体は投げられる (握り潰しではない) ので、文の読みやすさと経路ごとの揃い方の問題。

## 詳細

1. **`SMBError.cleanupFailed` の `underlying`** (G6A-01・G6D-02)。`SMBErrorDescription` は `"Cleaning up \(resource) failed: \(underlying)"` をそのまま返す。
   - `SMBClient.swift` の `performTreeCleanup`: `diagnosticError(error)` で `"SMBee.SMBError: accessDenied(status: 3221225506, operation: \"TREE_DISCONNECT\")"`
     (型名・case の並び・10 進の status)。同じ関数の timeout の枝は `String(describing: SMBTransportError.timedOut)` で `"timedOut"` (型名なし)。
   - `unlockAfterLockedBody`: `"UNLOCK: \(error)"` (case の並び。型名なし)。
   - 内部の語: `"TREE_DISCONNECT cleanup owner is no longer current"`、`"TREE_DISCONNECT has no published Tree incarnation"`、
     `SMBOperationLease.swift` の `"operation lease barrier exceeded the cleanup soft deadline"`、`SMBClientTreeSession.swift` の `"could not register cleanup intent"`。
   - 既存のテスト (`SMBClientCloseReconnectRaceTests`・`SMBWarningTests`) は、ダンプに `accessDenied`・`timedOut`・`UNLOCK` が含まれることを部分一致で assert していて、今の形を固定する側に働いている。
   - 222 の P3 が受容したのは resource の値の並び (`file(treeId:…, fileId: [...])`) だけで、`underlying` の中身は扱っていない。
2. **socket の失敗の語** (G6C-04): POSIX は "recv failed: errno N"、NW は "receive failed: errno N"。
3. **`SMBCodecError.truncated`** (G6C-06): "A message ended before its fields did" に、どの応答・操作かが無い。投げる箇所は 77 (rg)。
4. **名前の検査** (G6D-08): `validateDirectoryEntryName` の "invalid directory entry name" に名前も理由 (空・`.`/`..`・区切り・NUL) も無い。
   smbcli の mget は 229 の記録 7 で名前と理由を出すようにしたが、ライブラリの再帰の copy / delete / download は直っていない。
   `SMBLocalFileSnapshot.init` の "unable to inspect local source file" は errno を捨てる。`SMBReadRange.bounds` の "read range starts past end of file" は数値を出さない。
5. **`operation` の語彙** (G6C-10・G6B-11): SMB のコマンド (`CREATE`)・RPC (`LsarLookupSids`)・上位の操作 (`LIST_SHARES`)・Swift のメソッド名 (`withTree`) が混ざる。
   one-shot の `copyDirectory` は "COPY" で、ファイルの copy と同じ名前になる (`connectionLost(operation:)` と `one_shot_connection_lost` で見分けられない)。

## 対応方針

- 1: `underlying` を `(error as? LocalizedError)?.errorDescription ?? String(describing: error)` で組む 1 つの関数に寄せる。内部の語の理由は利用者の語に書き直す。warning の `error=` は診断のダンプのままでよい。
  既存のテストの部分一致は status の名前 (`STATUS_ACCESS_DENIED`) に合わせて直す。`underlying` は 1 本の String なので、
  errorDescription を読みやすくすると `String(describing:)` の case dump も同じく変わる (222 のコメントは「logs and tests match on case dump」)。
  warning の `error=` に診断のダンプを残すなら、別の値を持つ必要がある。`underlying` を `any Error` にするのは公開の case の変更で、別に判断する。
- 2〜4: 文だけを直す。公開の case に文脈を足す (3) のは api-stability の Breaking changes の手続きが要るので、上の層で operation を添えて包む案と比べてから決める。
- 5: どの層の名前を入れるかを DocC に 1 行で決めてから、外れた値を直す。operation の文字列を照合しているテストを先に grep する。
- どれも文の変更で wire は変わらない。docs/api-stability.md の「Error contract」は errorDescription を「Its wording may change; do not parse it」とし、
  Breaking changes の範囲 (0.1 source contract・既存の呼び出しの挙動・smbcli --json のキーと型) に文言は入らないので、表に行は足さない。

## 外したもの (既に決めたもの)

- G6C-02 (`.unsupported` の説明文 "SMBee does not map" が、SMBFailureKind が分類する STATUS_BAD_NETWORK_NAME・アカウントの status でも出る): 223 の案 b が、写しを `.unsupported` のまま残し、
  smbcli の文には status 名が出て何が起きたかは読める、と判断した。`.unsupported` の DocC も「表に無い status は全部ここ」と書く。覆すなら 223 を名指しして理由を書く。
- G6C-03 (connect の失敗の "Could not connect: connect failed (refused): connect: 61"): 222 の P3 が「`connectFailed` の内訳は値の並びのまま文に入る」を受容した。

## 方針の反証 (opus, 2026-12-18)

- 1・2・4 を先に直す範囲は反証されなかった。訂正:
  - 1: warning の `treeCleanupFailed … error=` も同じ `SMBCleanupFailure.description` を読むので、`underlying` を読みやすくすると warning の文も変わる。
    warning に診断のダンプを残すなら、`SMBCleanupFailure` (internal) に 2 つの文字列を持たせる。
  - smbcli の `--json` の `"error"` は `cliErrorMessage` (errorDescription) から作るので文は変わるが、キーと型は変わらない。この repo に文を解析する呼び出し側は無い (`Sources/smbcli` を grep)。
  - 文に依存するテスト: `SMBClientCloseReconnectRaceTests` (`accessDenied`・`timedOut`・`lease barrier exceeded` の部分一致)、`SMBWarningTests` (`UNLOCK`)、
    `POSIXSocketTransportReceiveTests` (`recv failed: errno 5`)、`NWConnectionTransportTests` (`receive failed: errno …`)、`SMBSessionCopyTests`・`SMBPathAndURLTests` (`invalid directory entry name`)、
    `SMBEntryLayerParityTests` (`read range starts past end of file`)。
  - 4 の危険: サーバの名前をそのまま `errorDescription` に入れると、NUL・ESC などの制御文字が入る (ライブラリはエスケープしない。smbcli は出力の時点でエスケープする。167)。
    smbcli の `validateRemoteEntryName` (`BatchCommands.swift`) は既に `componentProblem` を理由の文に写している。理由の写しはライブラリへ寄せ、二重に持たない。

## 関連

222 (説明文を付けた)・223 (`.unsupported` を残した)・229 (smbcli の文)・209 (cleanupFailed の transport の喪失)・288 (監査の記録。G6)

## 進捗

- [x] 1・2・4 を commit「fix: 利用者に届くエラー文から case の並びと内部の語を外し、名前と数値を入れる (issue 302)」で直した。
  - 1: `SMBCleanupFailure` (internal) に `reason` (人が読む文) を足し、`description` (診断のダンプ) は warning の `treeCleanupFailed … error=` に残した。
    `cleanupFailed` の `underlying` は `smbReadableDescription(of:)` (errorDescription か case dump) で組む。UNLOCK も同じ。
    production で届く内部の語 (`owner is no longer current`・`could not register cleanup intent`・`lease barrier exceeded`・`cleanup started`) を利用者の語に書き直した。
    `bestEffortTreeDisconnectForTesting` の 2 つの理由はテストからしか届かないので据え置いた。
  - 2: POSIX の受信の失敗を NW と同じ `receive failed: errno N` に揃えた (`recv returned invalid byte count` も `receive returned an invalid byte count`)。
  - 4: `validateDirectoryEntryName` の文に名前 (`debugDescription` で C0 制御文字と DEL を逃がす) と理由を入れ、理由の語は `SMBPathComponentProblem.reason` に寄せて smbcli の `validateRemoteEntryName` もそれを読む。
    `SMBReadRange.bounds` の文に offset と file size、`SMBLocalFileSnapshot.init` の fstat の失敗に errno を入れた (負の size は別の文)。
  - 変異で red を確認: `underlying` を `failure.description` に戻す (5 件 red)・名前を逃がさずに入れる (新しいテスト red)。
  - 敵対的レビューは省いた: 文だけの変更で、判定・状態遷移・wire は変わらない。
- 残る限界: `debugDescription` は双方向の制御文字 (U+202E) を逃がさない (smbcli は出力の時点で逃がす。167)。
- [ ] 3 (`SMBCodecError.truncated` に文脈を足す) と 5 (`operation` の語彙) は未着手。どちらも公開の case か語彙の方針を決めてからにする (対応方針の節)。

## 決定と対応 (2026-12-18。ユーザー指示で fable に判断を聞いて決めた)

- 項目 5 (`operation` の語彙): 2 層の規約にした。status を写した case は wire の名前 (`CREATE`・`SET_INFO rename`・RPC は `LsarLookupSids`)、
  `connectionLost` / `treeUnavailable` は公開の呼び出しの名前を大文字の snake で書く。`SMBError` の DocC に書き、外れた値を 3 つ直した:
  `SMBClientSession` の withTree の断り `"withTree"` → `"WITH_TREE"`・one-shot の `copyDirectory` の `"COPY"` → `"COPY_DIRECTORY"`・
  resume の uploadDirectory の衝突 `"resume upload size check"` → `"UPLOAD"`。文字列の照合は api-stability が求めないので Breaking changes の行は足さない。
  commit「fix: 利用者に届く error の operation を公開の呼び出しの名前に揃える (issue 302)」。
- 項目 3 (`truncated` の文脈): 見送る。投げる箇所が 77、テストの参照が 35 あり、case に値を足すと `catch SMBCodecError.truncated` と比較が全部壊れる。
  上の層で `SMBError` に包むと `SMBFailureKind` が変わる。壊れた応答でしか出ず、どの応答かは wire の診断で追える。
  理由は `SMBCodecError.truncated` の直近のコメントに残した。再提起の条件: 実サーバで `truncated` が出た報告か、1.0 の前の error の見直し。
  そのときは新しい case `truncatedResponse(operation:)` を足す形にする。
