# 180 bug: DFS を辿る公開 API の host 引数が読まれない

起票日: 2026-12-05
関連: [134](134-refactor-dfs-resolution-embedded-in-one-shot-client.md), [131](../131-chore-design-audit-low-findings-and-rejections.md), [169](../169-chore-security-audit-low-findings-and-rejections.md), [181](../181-chore-broken-code-audit-low-findings-and-rejections.md)

## 概要

broken-code 監査 (2026-12-05。forge Minimum+) の発見 (swiftui-test-expert が挙げ、architecture-reviewer が確かめた。重要度は medium)。
`SMBClient.resolveDFSPath(host:port:credential:path:…)` (`Sources/SMBee/SMBClientAPI.swift`) は引数 `host` を本体で 1 度も読まない
(main が本体の `host` の出現を確かめた: 使われるのは `endpoint.host` だけ)。最初の hop から、`path` の UNC (`\\server\share\…`) を `dfsTarget(from:)` で割った
server 名へ接続する。これを通る公開の入口 (`connectFollowingDFS`・`resolveDFS`・`listFollowingDFS`・`readFollowingDFS` と `SMBee` の同名の facade) は
どれも `host:` を受け取るが、渡した値は接続先に使われない。

一方、単発の `SMBClient.dfsReferral(host:…)` は `host` へ接続する。同じ引数の意味が入口で違う。

## 発火条件

- `host` に IP アドレスや別名、`path` に `\\fileserver.example\dfs\dir` を渡す (名前が引けない環境で IP を渡す・接続先を明示したい利用者)。
  期待: `host` へ接続する。実際: `fileserver.example` を名前解決して接続する。引けなければ接続の失敗、引けて別のホストなら**渡していない相手へ資格情報を送る**
- `host` と UNC の server 名が同じ呼び出し (E2E の書き方) では差が出ない。unit は `connectFollowingDFS` / `resolveDFS` を通していない:
  `grep -rn 'connectFollowingDFS\|resolveDFS(' Tests` の 4 件は全部 `SMBDfsReferralE2ETests` (E2E。`SMBEE_E2E_PROFILE=msdfs` が無ければ skip) で、4 件とも `host` と UNC の server 名に
  同じ `SMBEE_E2E_HOST` を使う。`XCTAssertEqual(resolved.host, host)` が 1 つあるが、両者が同じ値なので `host` を読んでいないことを見分けられない
- referral が無い path (hop 0 の fallback) でも、`resolveDFSPath` は `host: endpoint.host` (UNC の server 名) を返し、`connectFollowingDFS` / `listFollowingDFS` / `readFollowingDFS` はそこへ接続する。
  DFS でない path でも同じ食い違いが起きる
- 実行では再現していない (コードを読んで導いた)

## 対応方針 (公開の API の約束なので、実装の前に決める)

1. **最初の hop は `host` へ接続し、2 hop 目からは referral の向き先へ接続する** (`dfsReferral(host:)` と揃える) [推奨]。
   失うもの: `host` に何を渡しても UNC の server 名へ繋がっていた呼び出し (`host` を適当に渡していた利用者) の接続先が変わる
2. `host` を使わないと決め、引数を外すか DocC に「接続先は `path` の UNC から決める」と書く。失うもの: 引数を外すなら公開の API の source が壊れる

1 を採るなら、referral が無いときの fallback の戻り値 (`host: endpoint.host`) も対象に含める (1 hop 目の問い合わせ先だけを変えても、DFS でない path の最後の接続は UNC の server 名へ行く)。
「`host` は使わない・接続先は UNC から決める」と決めた記述は docs・DocC・README・issues/done に無い (2026-12-05 に探した。`SMBee.dfsReferral` の DocC の
「`path`: DFS path in `\\host\dfsroot\link` form」は、両者が同じ前提を示すだけ)。

1 を採るなら、同一性の鍵 (loop の検出の `visitKey` と `SMBDfsReferralCache.Key`) を接続先とどう対応させるかを同時に決める。接続先と namespace の名前を
1 つの起点の型にまとめ、両方をそこから引く形にする (「1 hop 目だけ `host`」の if を足す形にすると、IP で引いたときと名前で引いたときで cache が分かれる)。
[134](134-refactor-dfs-resolution-embedded-in-one-shot-client.md) (DFS の解決の切り出し) と同じ作業にする。169 の記録 1 (referral 先へ資格情報を送る) とも同じ場所。

## テスト

- unit: fake transport の `connect(host:port:)` に渡った host を記録し、1 hop 目と、referral が無いときの最後の接続が `host` の引数であること。`endpoint.host` に戻す変異で赤。
  `makeTransport` は引数を取らない (`() -> SMBTransport`) ので、記録する場所は factory ではなく transport の `connect`。`listFollowingDFS` / `readFollowingDFS` と facade の
  `resolveDFS` / `listFollowingDFS` / `readFollowingDFS` は `makeTransport` を受け取らないので、unit からは `SMBTransportTestOverride.factory` で差し替える
- E2E: msdfs の profile で、`host` と UNC の server 名を変えて引く case を足せるかを見る (container の名前解決しだい)
- 接続先が変わるので `make test` → `bin/e2e/container-samba.sh` (msdfs) → `make smoke`

## ユーザー決定 (2026-12-06)

- 案 1 を採る: 1 hop 目と referral が無いときの接続は `host` 引数へ、2 hop 目からは referral の向き先へ接続する (`dfsReferral(host:)` と同じ意味)。
  134 (DFS の解決の切り出し) と同じ作業にし、接続先と namespace の名前を 1 つの起点の型から引く

## 結果 (2026-12-10)

134・150 と同じ作業で直した (commit「refactor: DFS の解決を SMBDfsResolver に切り出し、最初の referral を host 引数へ送る (issue 134, 180, 150)」と
「fix: DFS の fallback の警告に問い合わせ先を入れ、Samba が自分と見なさない UNC の名前の制約を文書に書く (issue 180, 150 の反証レビュー)」)。

- `SMBDfsResolver.resolve(host:path:maxHops:)` (`Sources/SMBee/SMBDfsResolver.swift`): 1 hop 目は `host` に問い合わせ、referral が無いときは問い合わせた
  server (`hop.server`) を返す。2 hop 目からは referral の向き先 (`target.host`) へ
- 同一性の鍵: 問い合わせ先と path の組 `SMBDfsHop` を 1 つの起点にし、loop の `visitKey` と `SMBDfsReferralCache.Key` (本番は `SMBClient.resolveDFSPath` の
  `cacheKey`) の両方をそこから引く
- unit: `SMBDfsResolverTests` 9 本。`SMBValidateNegotiateScriptTransport.connectedHosts` で `connect(host:)` を記録し、`connectFollowingDFS` の配線を 1 本で確かめる
- 変異 (Linux): resolver の 1 hop 目を UNC の server に戻す → 3 本 red / `SMBClient` 側で UNC の server を渡す → 配線のテストが red
- 公開の挙動の変化は `docs/api-stability.md` の 2026-12-10 / 180 の行に書いた

### 実測 (2026-12-10。msdfs profile の Samba 4.22、Linux の container。テストは別の container から)

- `\\<IP>\dfsroot\public-link` は referral が返る (consumed=70、向き先 `\\127.0.0.1\public`)
- UNC の server 名が Samba の知らない名前 (`\\other.invalid\dfsroot\public-link`) だと、DFS の link でも `STATUS_NOT_FOUND` (0xC0000225) が返る
- このため、`host` に address を渡し UNC に Samba の知らない名前を書くと、DFS の path が DFS でないと読まれ、DFS の root の share で操作する
  (警告も出ない。NOT_FOUND は非 DFS の既知の status)。前は UNC の名前を引いて接続したので、名前が引ける環境では解決できていた。
  ユーザー決定の案 1 のとおりに `host` を使い、制約を `connectFollowingDFS` の DocC と api-stability の行に書いた

### 反証レビュー (opus 1 体、5 観点。2026-12-10)

- P1 なし。上の NOT_FOUND の件が P2 (文書に書いて受容)。採った P3: 警告に問い合わせ先と path を入れる / 既知の status のテストが集合を読んでいた /
  api-stability の行の不正確さ (`resolveDFS` は接続しない・handler の無い入口) / ErrorsAndCancellation に理由の説明が無い
- 記録だけ (直していない) の P3:
  - 本番の `cacheKey` の closure (`SMBClient.resolveDFSPath`) を通るテストが無い。鍵を UNC の server に戻しても緑
  - `connectFollowingDFS` が `warningHandler` を resolver に渡すことを確かめるテストが無い
  - `visitKey` から server を外しても緑 (loop のテストが 1 つの server だけを使う)
  - 1 hop 目は `host` (address) で、後の hop は referral の名前で鍵を作るので、namespace に戻る loop の検出が 1 回分遅れる (maxHops で止まる)
  - `listFollowingDFS` / `readFollowingDFS` と `SMBee` の facade を `SMBTransportTestOverride` で通すテストは置いていない (上の「テスト」の案)
  - `dfsReferral` の中の接続の段 (SESSION_SETUP の account の status・TREE_CONNECT の BAD_NETWORK_NAME) の `.unsupported` も fallback に入り、警告が出る (前から fallback に入っていた。警告は新しい)
- E2E: msdfs の向き先が 127.0.0.1 なので、手元で DFS の E2E を通しで回せない。CI の `e2e.yml` の msdfs が回す
