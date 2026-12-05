# 139 bug: 接続断の分類が 3 通りあり、smbcli の終了コードが入口ごとに 5 と 1 に割れる

起票日: 2026-12-05
関連: [130](130-design-cli-only-types-in-library-public-api.md), [146](146-chore-duplication-audit-low-findings-and-rejections.md), [done/123](done/123-bug-one-shot-list-retry-duplicates-entries.md)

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

`SMBClientSession.isReconnectable` は `SMBError.networkNameDeleted` も再接続の理由に数える。これは share が消えたという status で、接続そのものは生きていることがある。そのとき `performReconnect` は生きている共有の session を `reconnect_old_session` で閉じるので、同じ session のほかの操作と、`withTree` の子の tree (別の share) も一緒に切れる (監査の 1 体の指摘。未再現)。share が本当に消えていると、新しい session の TREE_CONNECT も失敗し、`session` は閉じた古いもののまま残るので、監視のほかの操作も失敗し続ける。[189](189-bug-watch-auto-reconnect-has-no-backoff-and-retries-non-connection-errors.md) の再試行の件と組み合わさる (反証レビューの指摘)。`isReconnectable` の case を並べ直すときに、`networkNameDeleted` を接続断に数えるかも決める。

## 進捗

- [ ] 案 A / B を決める (130 と一緒に)
- [ ] 表のテストで赤を確認
- [ ] 修正と docs

## ユーザー決定 (2026-12-06): 案 A

分類を `SMBee` に 1 つ置き、再試行・再接続・終了コードの方針は別々に書く。smbcli は `SMBTransportError` も終了コード 5 に分類する (session の経路の mget の時間切れも 5 になる)。191 と合わせて決めた。

案 B を採らない理由 (opus の反証レビュー、2026-12-06):
- `docs/api-stability.md` は「operationTimeout は `SMBTransportError.timedOut` を報告する」と約束している。`SMBOperationDeadline.run` は public で session の操作も包み、session の中の request の時間切れ (`requestDidTimeOut`) と型が同じ。境界で写すと約束を破るか、`timedOut` を写さずに残して mget の時間切れが終了コード 1 のまま残る
- 写し先は `connectionLost(operation:)` か `.transport(String)` しかなく、`timedOut` / `connectionClosed` / `socketFailure` の区別が消える
- 境界は公開の 41 メソッド (`SMBClientSession` 34 + `SMBClientTreeSession` 7) に張ることになり、包み忘れをコンパイラが止めない

実装の条件 (同じレビュー): 191 の「断られたは再試行しない」と 189 の「サーバの再起動中に断られても backoff して再接続する」は方針が違うので、分類の関数は共有し、方針の関数は分ける。`cancelled` は終了コード 5 で、再接続はしない。
