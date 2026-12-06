# 139 bug: 接続断の分類が 3 通りあり、smbcli の終了コードが入口ごとに 5 と 1 に割れる

起票日: 2026-12-05
関連: [130](../130-design-cli-only-types-in-library-public-api.md), [146](../146-chore-duplication-audit-low-findings-and-rejections.md), [done/123](123-bug-one-shot-list-retry-duplicates-entries.md)

## 概要

「この error は接続断か」の判定が 3 か所に別々にある。

- `Error.isSMBConnectionLoss` (`SMBClientAPI.swift`): one-shot の再試行の判定
- `isReconnectable` (`SMBClientSession.swift`): watch (`withChangeNotifications`) の再接続の loop の判定
- `SMBCLIExitCode.code(for:)` (`SMBCLIOutput.swift`): smbcli の終了コード。`SMBError` の case だけを見る

one-shot の経路は接続断 (`.connectionClosed`・`.socketFailure`・`.timedOut`) を `SMBError.connectionLost` に包むので終了コードは 5 になる (`.invalidAddress` は包まず 1)。
session の経路は、一部 (read の stream で chunk を渡した後・`ensureOpen`・再接続の経路) だけが `connectionLost` に包み、ほかは `SMBTransportError` をそのまま外へ出す。smbcli の `exit(with:)` は `SMBError` でなければ 1 を返すので、そのまま出た接続断は 1 になる (反証レビューが `exit(with:)` を読んで確かめた。main が確かめたのは、`code(for:)` の接続断の行が `.connectionLost, .transport, .networkNameDeleted, .cancelled` であること)。
どの session の操作がそのまま出すかの一覧は作っていない。
終了コードの決定も `exit(with:)` と `errorJSONString` の 2 か所にある (`Sources/smbcli/SMBCLI.swift`)。

2026-12-05 の duplication 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の発見。実行での再現はしていない (コードを読んで導いた)。

## 発火条件

同じ接続断 (サーバが TCP を切る) で、`smbcli get` は終了コード 5、`smbcli mget` は 1 になる。終了コードで再試行を決める script が、入口によって別の分岐に入る。
`--json` の category も `"smb"` と `"other"` に割れる (反証レビューが `errorJSONString` で確かめた)。

## あわせて見つかったこと

- `docs/smbcli-exit-codes.md` の表が実装と合っていない: `cancelled`・`treeUnavailable`・`cleanupFailed` が 5 の行に無く、`lockConflict`・`recursiveOperationIncomplete`・`securityPolicyNotMet` が 1 の行に無い (反証レビューが確かめた)
- `SMBError.transport` を作るコードが `Sources` に無い (`grep -rn '\.transport(' Sources` が 0 件。main が確かめた)。case を消すか deprecated にするかは公開 API の判断
- `SMBCLIOutputTests` が `code(for:)` の一部を固定するだけで、`isSMBConnectionLoss` と `isReconnectable` の分類を固定するテストは無い (反証レビューが確かめた)

## 対応方針 (2 案。評価が割れた)

- 案 A: 分類を `SMBee` に 1 つ置く (package。名前空間の static 関数。`extension Error` の computed property は増やさない)。「再試行してよいか」「再接続してよいか」「終了コード」は方針が別なので、分類を共有した上で方針は別々に書く (例: `cancelled` は終了コード 5 だが、再接続してはいけない)
- 案 B: session の経路が `SMBTransportError` を公開の境界の外へ出すのをやめ、境界で `SMBError` に揃える。変更が小さく、130 (CLI 専用の型の置き場) を広げない。`SMBError.transport` の扱いを先に決める必要がある

どちらでも行うこと:

1. 先に、同じ注入した接続断 (fake の transport の `connectionClosed`・`timedOut`) を one-shot (get・stat) と session (mget・mput・watch・lock) の両方に通し、終了コードと JSON の category が揃うことを assert する表のテストで赤を見る
2. `isReconnectable` の `default` を外して、全部の case を並べる switch にする
3. smbcli の側は、(code, category) を返す関数 1 つに `exit(with:)` と `errorJSONString` を寄せる
4. `SMBCLIExitCode` に公開の口を足すなら、130 の判断を先にする
5. docs/smbcli-exit-codes.md を実装に合わせる

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

崩せなかった主張: 終了コードが 5 と 1 に割れること、`SMBError.transport` を作るコードが無いこと、docs の表のずれ。直した記述: `isReconnectable` の範囲 (watch だけ)、session の経路の一部は既に包んでいること、one-shot でも `.invalidAddress` は 1 になること。

## concurrency 監査からの追記 (2026-12-05)

`SMBClientSession.isReconnectable` は `SMBError.networkNameDeleted` も再接続の理由に数える。これは share が消えたという status で、接続そのものは生きていることがある。そのとき `performReconnect` は生きている共有の session を `reconnect_old_session` で閉じるので、同じ session のほかの操作と、`withTree` の子の tree (別の share) も一緒に切れる (監査の 1 体の指摘。未再現)。share が本当に消えていると、新しい session の TREE_CONNECT も失敗し、`session` は閉じた古いもののまま残るので、監視のほかの操作も失敗し続ける。[189](../189-bug-watch-auto-reconnect-has-no-backoff-and-retries-non-connection-errors.md) の再試行の件と組み合わさる (反証レビューの指摘)。`isReconnectable` の case を並べ直すときに、`networkNameDeleted` を接続断に数えるかも決める。

## 進捗

- [x] 案 A / B を決める (130 と一緒に) → 案 A (下のユーザー決定)
- [x] 表のテストで赤を確認
- [x] 修正と docs (commit「fix(cli): 接続断はどの入口でも終了コード 5 / category smb にし、分類を SMBFailureKind 1 つに寄せる (issue 139)」)

### 実装 (2026-12-06)

- 分類: `package enum SMBFailureKind` (`Sources/SMBee/SMBFailureKind.swift`)。`SMBTransportError` と `SMBError` を default の無い switch で写す (case を足すと compile が止まる)。ほかは `CancellationError` → `.cancellation`、それ以外 → `.unclassified`
- 方針は 4 つとも `SMBFailureKind` を default の無い switch で受ける。中身は今までと同じ:
  - `Error.isSMBConnectionLoss` (one-shot の再試行・stream の途中の断を包む): transportClosed / transportTimedOut
  - `SMBClientSession.isReconnectable` (watch の再接続。テストから読むため private → internal): transportClosed / transportTimedOut / connectionLost / shareUnavailable
  - `Error.isExpectedDuringCleanup` (187 の後片付けの警告): cancellation / transportClosed
  - `SMBCLIExitCode.code(for: SMBFailureKind)` (package): 公開の `code(for: SMBError)` はこれに寄せた (SMBError の写しは同じ値)
- smbcli: `cliErrorOutcome(_:)` が (code, category) を返し、`exit(with:)` と `errorJSONString` の両方がこれを読む。順は usage → interrupted → `SMBFailureKind` (cancellation / unclassified は 1 / other、ほかは `code(for: kind)` / smb)。`--help` / `--version` は ArgumentParser の成功の終わり方なので `SMBCLI.exit(withError:)` に渡す
- 変わる挙動: 素の `SMBTransportError` を通す経路 (session を持つ mget・mput・lock・sparse・watch --reconnect と、one-shot でも包まない shares) の接続断と時間切れ 1 / other → 5 / smb。素の `watch --operation-timeout` の時間切れも 1 → 5。one-shot の `invalidAddress` (名前を引けない host) も 1 / other → 5 / smb
- `networkNameDeleted` を再接続の理由に数えるかは 139 では変えず (真のまま)、`isReconnectable` のコメントに「189 で backoff と組で決める」と書いた。189 に同じことを書き足した
- docs: `docs/smbcli-exit-codes.md` の表 (5 の行に cancelled・treeUnavailable・cleanupFailed と全部の `SMBTransportError`、1 の行に lockConflict・recursiveOperationIncomplete・securityPolicyNotMet) と、`--continue-on-error` の注記。`docs/smbcli-json.md` の category の説明
  - JSON の形 (キー・型) は変えていないので、smbcli-json.md の「JSON の出力を変えたら同じ commit で更新するもの」のうち Samba CLI smoke の assert は該当しない (`bin/e2e` と `test/e2e` に category・終了コード 5 を照合する assert は無い。grep で確かめた)。
    `bin/e2e/smoke-real-server.sh` の sparse の probe は終了コード 1 を「対応していない」として通すので、sparse の途中の素の接続断はこれまで 1 で通り、今後は 5 で smoke を落とす (docs/compatibility-matrix.md の「接続の失敗 (5) は smoke を落とす」に揃う)

### テスト

- `SMBFailureKindTests`: `SMBError` の全 case (列挙の写しの型が default の無い switch を持つので、case を足すと compile が止まる)・`SMBTransportError` の全 case・`CancellationError`・ほかの error を、分類と 4 つの方針と (code, category) に通して期待の表と照合する。公開の `code(for: SMBError)` も照合する
- `SMBCLIConnectionLossExitCodeTests`: 同じ注入した接続断 (closed: `InMemoryTransport` の EOF、timedOut: 受信で `timedOut` を投げる fake) を get・stat・ls・shares・mget・mput・lock・watch・watch --reconnect のコマンドそのもの (`X.parse([...]).run()`) に通し、`cliErrorOutcome` と JSON が 5 / smb に揃うこと。smbcli のプロセスを、接続を受けてすぐ閉じる loopback のサーバ (`POSIXLoopbackServer` の `.acceptAndCloseEach`) に向けて get と mget で起こし、終了の status と JSON が 5 / smb であること
- 赤の確認 (修正の前): shares・mget・mput・lock・watch --reconnect が closed と timedOut の両方で 1 / other。get・stat・ls・watch (再接続なし) は既に 5。プロセスのテストは mget が status 1 / other
- 実装をわざと壊してテストが落ちるかを確かめた (mutate-verify-list、4 本とも予想した assert で赤): ①分類の行 (`timedOut` → transportClosed) → `testEveryTransportErrorCase` ②`cliErrorOutcome` を修正の前に戻す → closed / timedOut の両方のコマンドのテスト ③`exit(with:)` の配線を修正の前 (`SMBError` だけを写す) に戻す → プロセスのテスト ④`isReconnectable` から transportTimedOut を外す → `testEveryTransportErrorCase`

### 残り (139 の範囲外)

- `--continue-on-error` の recursive 転送は、ファイルごとの接続断も失敗として集め (`SMBClientAPI` の recursive の `catch` が error の種類を問わず `failures.record`)、`recursiveOperationIncomplete` で終わるので終了コード 1。断だけ 5 にするかは未決 (docs に注記した)
- `SMBError.transport` を作るコードが無いこと (公開 API の判断。未着手)
- 同じ STATUS_CANCELLED が経路で割れる: `SMBErrorMapper.map` は `SMBError.cancelled` (5 / smb)、`throwIfFailure` (33 か所) は `CancellationError` (Ctrl-C が無ければ 1 / other)。139 の前からの割れ。どちらに揃えるかは公開 API (`CancellationError` を投げる約束) と組で決める
- `watch --reconnect` の再接続を使い切った後の終了コードはテストで試していない (189 で再接続の loop を直すときに足す)
- コマンドの表のテストは stdin が端末だと skip する (下のレビューの 7)

## ユーザー決定 (2026-12-06): 案 A

分類を `SMBee` に 1 つ置き、再試行・再接続・終了コードの方針は別々に書く。smbcli は `SMBTransportError` も終了コード 5 に分類する (session の経路の mget の時間切れも 5 になる)。191 と合わせて決めた。

案 B を採らない理由 (opus の反証レビュー、2026-12-06):
- `docs/api-stability.md` は「operationTimeout は `SMBTransportError.timedOut` を報告する」と約束している。`SMBOperationDeadline.run` は public で session の操作も包み、session の中の request の時間切れ (`requestDidTimeOut`) と型が同じ。境界で写すと約束を破るか、`timedOut` を写さずに残して mget の時間切れが終了コード 1 のまま残る
- 写し先は `connectionLost(operation:)` か `.transport(String)` しかなく、`timedOut` / `connectionClosed` / `socketFailure` の区別が消える
- 境界は公開の 41 メソッド (`SMBClientSession` 34 + `SMBClientTreeSession` 7) に張ることになり、包み忘れをコンパイラが止めない

実装の条件 (同じレビュー): 191 の「断られたは再試行しない」と 189 の「サーバの再起動中に断られても backoff して再接続する」は方針が違うので、分類の関数は共有し、方針の関数は分ける。`cancelled` は終了コード 5 で、再接続はしない。

### 実装の敵対的レビュー (2026-12-06、opus の read-only サブエージェント 1 体)

崩せなかったもの: 4 つの方針の真理値表 (旧実装と case ごとに突き合わせて同じ)、ほかの呼び出し元 (`SMBProbe`・stream の 2 か所・`SMBClient` の後片付け) の挙動、`exit(with:)` / `errorJSONString` の SMBee 外の error (`ExitCode(n)`・`CleanExit`・`ValidationError`・parse の失敗・`SMBCLIInterrupted`) の扱い、`package` の overload で既存の呼び出しが曖昧にならないこと、プロセスのテストが修正の前と後を見分けること、差し替え口の後始末。

指摘 8 件の扱い (直した 5 / 記録した 3):

1. 直した: `--continue-on-error` の注記が `cp -r` / `rm -r` に当てはまらない。`cp -r` は 1 つの session (`SMBClient.copyDirectory` の `withSession(retry: .never)`) で回り、ファイルの失敗を集めた後の QUERY_DIRECTORY が素の断を投げて 5 で終わる。注記を「`get -r` / `put -r` は 1、`cp -r` / `rm -r` は 5」に直した (`cp -r` の経路はコードで確かめた。実行はしていない)
2. 直した (文書) / 記録した (挙動): 「other は SMBee の外の error」は誤り。`SMBCodecError` (SMBee 自身の型) と、`SMBErrorMapper.throwIfFailure` が STATUS_CANCELLED から作る `CancellationError` (Ctrl-C なし) も 1 / other になる。文書と `SMBFailureKind.unclassified` / `.cancellation` のコメントを直した。同じ STATUS_CANCELLED が経路によって `SMBError.cancelled` (5 / smb) と `CancellationError` (1 / other) に割れるのは 139 の前からある割れで、139 では変えない (下の「残り」)
3. 直した: コマンドの表のテストは host `server` に繋ぐので、差し替え口を素通りしたコマンドは `invalidAddress` (今は 5 / smb) で緑になりうる。コマンドごとに差し替えた factory が呼ばれた回数を数え、増えたことを assert した。factory を読まない形 (`resolvedTransportFactory` から `SMBTransportTestOverride.factory` を外す) を当てて赤を確かめた
4. 記録した: `watch --reconnect` の行は connect の失敗しか通っていない (両方の fake が NEGOTIATE で落ちる)。watch の途中の断の後に再接続を使い切って最後の error を投げる経路 (`SMBClientSession` の再接続の loop) の終了コードは試していない。テストの説明に書いた。189 で再接続の loop を直すときに足す
5. 直した: `.acceptAndCloseEach` の「`close()` で accept が失敗して loop が終わる」は Linux では成り立たない (close(2) は accept で止まった thread を起こさない)。`close()` で先に `shutdown(SHUT_RDWR)` を打つ形にした (Linux で accept が戻ることは close(2) / shutdown(2) の仕様からの判断で、実行で観測はしていない)
6. 直した: 文書の「session を持つコマンド (mget・mput・lock・watch・shares)」は誤り。`shares` は one-shot (`SMBee.listShares`) で素の error を通し、素の `watch` は `withSession(retry: .never)` の one-shot、`sparse` は session を持つのに漏れていた。「`connectionLost` で報告しても素の `SMBTransportError` を通しても 5」の書き方にし、通すコマンドに `shares`・`mget`・`mput`・`lock`・`sparse`・`watch --reconnect` を並べた
7. 記録した: コマンドの表のテストは stdin が端末だと skip する (URL の password が抜けた退行で prompt を待って止まらないため)。手元の端末から `make test` を打つと skip され、CI と stdin が端末でない agent だけが走らせる。prompt を待つ退行を hang guard (watchdog) で落とす形に替えれば skip を外せるが、139 では変えない
8. 記録した: 素の `watch --operation-timeout N` は時間切れで 1 → 5 になる (`SMBOperationDeadline` が `SMBTransportError.timedOut` を投げる)。「N 秒だけ watch する」に使う script は 5 を接続の失敗と読む。ユーザー決定 (時間切れも 5) の範囲なので、exit-codes の 5 の行に `--operation-timeout` を書いた
