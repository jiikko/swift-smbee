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

## 関連

222 (説明文を付けた)・223 (`.unsupported` を残した)・229 (smbcli の文)・209 (cleanupFailed の transport の喪失)・288 (監査の記録。G6)
