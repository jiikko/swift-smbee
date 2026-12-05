# 171 bug: SMBClient.dfsReferral が失敗時に session を close しない

起票日: 2026-12-05
関連: [150](../150-bug-dfs-fallback-treats-any-unmapped-status-as-non-dfs.md), [134](../134-refactor-dfs-resolution-embedded-in-one-shot-client.md), [174](../174-chore-resource-leaks-audit-low-findings-and-rejections.md)

## 概要

resource-leaks 監査 (2026-12-05。forge Minimum+) が、150 に記録してあった未裏取りの項を実コードで確かめた (3 体が一致。重要度は medium 2 / low 1)。
`SMBClient.dfsReferral(host:port:credential:path:…)` (`Sources/SMBee/SMBClientAPI.swift`) は

```swift
let session = try await connect(…)
let result = try await session.dfsReferral(share: share, path: path)
await session.close()
return result
```

の形で、IOCTL が throw すると `close()` を呼ばない。`SMBClientSession.dfsReferral(share:path:)` は `withTree(share:)` の中で IOCTL を呼ぶので、
`withTree` が開いた tree の TREE_DISCONNECT は失敗の経路でも送られる (反証レビューの指摘。main が `withTree` の呼び出しを確かめた)。
**送られないのは、`connect` が開いた主の tree の TREE_DISCONNECT と LOGOFF** で、transport を閉じるのは `SMBSession` の `deinit` (`transport.close()`) になる。
なお `connect` と `withTree` が同じ share に TREE_CONNECT を 1 回ずつ送っている (今は 2 回)。

## 発火条件

- `resolveDFSPath` / `cachedDFSReferral` は `.unsupported` を「DFS ではない」と読んで続ける (150) ので、**DFS でない hop を辿るたびに**この経路を通る
- 呼び出し側の取り消しと、サーバのエラーの status でも同じ。request の timeout と接続の断は、session の障害の経路が先に transport を閉じるので、client の socket は残らない
- 残るもの: サーバ側の session と tree (サーバが接続の断で片付けるまで)。client 側の socket は `deinit` が走るまで。
  `deinit` がいつ走るか (参照がすぐ無くなるか) は実測していない。low とした体の理由は「transport は `deinit` で閉じるので、欠けるのは LOGOFF と TREE_DISCONNECT だけ」

## 対応方針

1. その場で直す: `do { let r = try await …; await session.close(); return r } catch { await session.close(); throw error }` (`defer` は async を待てない)。
   150 の修正 (fallback の条件) と独立に入れられる
2. 他のワンショットと同じ `withSession` に寄せる (architecture-reviewer と swift-language-expert が推す)。失敗の経路が他と揃い、TREE_CONNECT は 2 回から 1 回になる。
   share は `connect` の前に `dfsShare(from:)` で決まるので形は合う。妨げは別にある (反証レビューの指摘): `withSession` は `SMBSession` に `securityPolicy` と
   `requestTimeout` を渡さない ([124](124-bug-one-shot-api-has-no-request-timeout.md))。今の `dfsReferral` は `connect` 経由で両方を渡しており、寄せるとそれを失う。124 の後にする。
   [134](../134-refactor-dfs-resolution-embedded-in-one-shot-client.md) (DFS の解決の切り出し) と同じ作業にするなら 2、先に漏れだけ塞ぐなら 1

取り消された Task の中で `close()` を呼んだとき (反証レビューがコードで読んだ範囲): `close` は後始末を unstructured な `Task` で、`SMBSession.disconnect` は
`Task.detached` で走らせるので、呼び出し側の取り消しは届かない。ただし `performClose` は `guard cancelledRequestsDrained else { return }` を持ち、取り消した IOCTL の
最終応答の回収が済まないと TREE_DISCONNECT と LOGOFF を飛ばす。取り消しの場合に残る穴はこの枝。

## テスト

- unit: IOCTL に `STATUS_NOT_SUPPORTED` を返す台本で、**主の tree の TreeId を持つ TREE_DISCONNECT** (今の形なら TREE_DISCONNECT が 2 回) と LOGOFF が送られ、transport が閉じること。
  「TREE_DISCONNECT が送られる」だけを見ると、`withTree` の分で修正の前から通る。呼び出し側の取り消しの場合も 1 本
- close を外す変異で赤くなること
- wire の後始末が変わるので `make test` → `bin/e2e/container-samba.sh` (msdfs の profile を含む) → `make smoke`

## 進捗

- 2026-12-05 124 は done (`fix: one-shot API の session にも defaultRequestTimeout を当てる (issue 124)`)。one-shot の session は `SMBSessionFactory.makeOneShotSession` で作るようになった。この issue の「124 の後にする」の前提は満たされた (未着手)
- [x] 修正とテスト (対応方針 1)
- [x] push と verify-agent-push (4233d83 で rc=0。2026-12-05)

## 結果 (2026-12-05)

commit `fix: one-shot の dfsReferral は IOCTL が失敗しても接続した session を閉じる (issue 171)`:
- `SMBClient.dfsReferral` (one-shot) は、`session.dfsReferral` が失敗しても `session.close()` してから rethrow する (対応方針 1)。
  `withSession` に寄せる 2 は採らなかった: `withSession` は呼び出し元の `requestTimeout` と `securityPolicy` を `SMBSession` に渡さない。124 の後も one-shot の session は
  `SMBSessionFactory.makeOneShotSession` で作るが、`withSession` の引数にこの 2 つは無い (2026-12-05 に `SMBClientAPI.swift` の `withSession` で確かめた)

テスト: `SMBeeResourceLifecycleTests.testOneShotDFSReferralFailureClosesTheConnectedSession` (IOCTL に STATUS_NOT_SUPPORTED。`SMBError.unsupported` になり、最後の 4 つの要求が
IOCTL・参照用の tree の TREE_DISCONNECT・主の tree の TREE_DISCONNECT・LOGOFF で、transport が閉じる)。
変異 (mutate-verify): catch の中の close を外すと red。取り消しの場合のテストは書いていない (下)。

反証レビュー (opus): 壊せなかった。記録だけ:
- P3: 他の one-shot は失敗の経路で `closeTransportAndWait` (TCP を閉じるだけ) を呼ぶのに、ここは graceful な `close()` (TREE_DISCONNECT → LOGOFF) を送る。
  採らなかった理由: 失敗の大半は DFS でない hop の STATUS_NOT_SUPPORTED で、session は健全。`close()` は persistent session の利用者が失敗の後に呼ぶのと同じ経路で、
  取り消した IOCTL の回収 (`drainCancelledRequestsBeforeDisconnect`) は session の cleanup の上限で区切られる
- P3: 取り消しの場合のテストが無い。対応方針の「呼び出し側の取り消しの場合も 1 本」は書いていない。取り消しで `performClose` が TREE_DISCONNECT と LOGOFF を飛ばす枝
  (`guard cancelledRequestsDrained`) は修正の前から同じで、この修正は通る経路を増やしていない
