# 134 refactor: DFS の解決の配線 (loop・maxHops・fallback・cache を使うか) が SMBClient の private static に埋まり、unit で試せない

起票日: 2026-12-04
関連: [131-chore-design-audit-low-findings-and-rejections.md](../131-chore-design-audit-low-findings-and-rejections.md) (L8)

## 概要

DFS の referral を辿る規則 (loop の検出・`maxHops`・未対応のサーバでの fallback・PathConsumed の補正・TTL つきの cache) が、`SMBClient` の private static (`resolveDFSPath`・`dfsReferralCache`) にある。
referral の取得は実際の接続を作るので、`resolveDFSPath` の配線 (loop の検出・`maxHops` の超過・未対応のサーバでの fallback・cache を使うか) を fake で試す口が無い。
loop を検査するのは E2E (`SMBDfsReferralE2ETests` の `loop-a`) だけで、`maxHops` の超過を検査するテストは E2E を含めてどこにも無い (`exceeded maxHops` は `Tests/` に 0 件)。
部品は unit で試されている: cache の TTL・鍵・件数の上限 (`SMBIoctlCodecTests` の `testDfsReferralCache*` 3 本。`SMBDfsReferralCache` を直接作る) と、PathConsumed の補正 (`SMBPathSeparatorTests`・`SMBIoctlCodecTests` の `dfsPathSuffix`)。

2026-12-04 の responsibility 監査 (forge Minimum+) の発見。2 体が指摘し (medium 1・low 1)、反証の担当が所在を確かめた。
main が確かめたのは、`SMBClientAPI.swift` に `private static let dfsReferralCache`・`private static func resolveDFSPath`・`maxHops` の検査があることと、`resolveDFS` / `dfsTarget` を参照するテストが 3 ファイル (`SMBDfsReferralE2ETests`・`SMBIoctlCodecTests`・`SMBPathSeparatorTests`) であること。
同日の反証レビュー (opus) が 3 ファイルを読み、最初の本文の「規則だけを試す口が無い」「loop と maxHops を検査するのは E2E だけ」を上のとおり直した (main がテスト名と `maxHops` の 0 件を grep で確かめた)。

## 詳細

- cache は process 全体で 1 つの `actor SMBDfsReferralCache`。リセットと注入の口が無い (131 の L8)
- cache の鍵は host・port・path・credential (password を除く)・securityPolicy から作る (`cachedDFSReferral` の中の `SMBDfsReferralCache.Key`。131 の L8 の「同じ user 名で誤った password の呼び出しにも cache が当たる」はここ)
- cache の `get` と `put` の間で、同じ鍵の取得が 2 本走りうる (single-flight ではない)。結果は同じ referral なので、正しさの問題ではない

### 発火条件

DFS の配線を変える (hop の数え方・loop の検出・fallback の条件) と、unit では退行が見えず、DFS を構成した Samba の E2E でしか分からない。`maxHops` の超過は E2E でも見えない。
cache が使われなくなる退行 (毎回 referral を取り直す) は、E2E でも結果が同じなので見えない。

## 対応方針 (着手する条件が来たとき)

1. internal の `SMBDfsResolver` を置き、referral の取得を `@Sendable` の closure、cache と clock を注入にする。`SMBClient` の公開 API の signature は変えない
2. 本番は process で共有する cache を 1 つ渡す。呼び出しごとに cache を作らない (作ると毎回 referral を取り直すことになり、テストは緑のまま通る)
3. 移す前に、fake の取得でテストを置く: loop・`maxHops` の超過・未対応の fallback・「2 回目の解決で取得が呼ばれない」。cache の TTL と PathConsumed の補正は既にある unit を残す
4. cache の鍵に何を含めるか (131 の L8) を、`SMBDfsResolver` の init を決めるときに一緒に決める

## 着手する条件

DFS の規則を変えるとき、または 131 の L8 を直すとき。それまでは構造を動かさない (得るものがテストのしやすさで、今は規則を変える予定が無い)。

## 関連ファイル

- `Sources/SMBee/SMBClientAPI.swift`: `resolveDFSPath` / `dfsReferralCache` / `dfsShare`・`dfsTarget`・`dfsRelativePath`・`dfsPathSuffix` / `actor SMBDfsReferralCache`
- `Tests/SMBeeTests/SMBDfsReferralE2ETests.swift`

## 進捗

- [x] 180・150 で DFS の規則を変えるので着手した (2026-12-10)。`SMBDfsResolver` (`Sources/SMBee/SMBDfsResolver.swift`) に loop・maxHops・
  非 DFS の fallback・cache を移し、referral の取得・cache の鍵・警告の handler を注入にした。本番は `SMBClient.dfsReferralCache` (process で 1 つ) を渡す。
  clock は注入していない (TTL は既にある `SMBDfsReferralCache` の unit が見る)。公開の API の signature は変えていない
- [x] テスト: `SMBDfsResolverTests` (loop・maxHops の超過・fallback・2 回目の解決で取得が呼ばれない・status の扱い・配線)。変異 6 本がすべて red
- [x] cache の鍵 (131 の L8): 問い合わせ先の server と path の組 (`SMBDfsHop`) に port・credential・securityPolicy を足したもの。詳細と反証レビューは
  [180](180-bug-dfs-following-api-ignores-host-argument.md) の「結果」
