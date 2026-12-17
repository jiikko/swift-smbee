# 288 (design): Sources/SMBee 全タイプ監査と対応の記録（2026-12-17）

起票日: 2026-12-17

## 概要

all-audit-on-diy で `Sources/SMBee` に audit skill の全タイプをかけ、見つけたものをこのセッションで直す・起票する・却下する記録。

- 起点: c68a19e
- 母集合: `git ls-files Sources/SMBee` の 63 ファイル (Swift 57 本・34,324 行、DocC 6 本)。関連として `Tests/` (126 ファイル)・`docs/` (13 ファイル)・root の CLAUDE.md を読む
- 前回の監査: 260 (2026-12-14、repo 全体)。各タイプの却下理由は done の 131〜247 の chore issue

## タイプごとの結果

(タイプを終えるごとに追記する)

### 進め方

- 検出: タイプのまとまりごとに opus の read-only サブエージェントへ母集合を読ませ、file:line と発火条件つきの候補を出させる (1 体ずつ直列)。読み残した範囲は別の体で読み直す
- 採否: main が実コードで確かめて決める。直すのも main。反証レビューは opus (このマシンでは codex を使わない)
- dependency・ci・lint-from-done は main が直接回した

### dependency (2026-12-17、main が直接)

- 見た範囲: `Package.swift`・`Package.resolved` と `Sources/SMBee` の import (rg で数えた: Foundation 32・Crypto 4・Dispatch 3・CommonCrypto 2・CryptoExtras 2・Darwin 2・Glibc 2・Network 1。DocC の `import SMBee` 1)。未使用・重複の依存は 0 件
- 発見 0 件
- 233 の記録 2 (下限で build できるかは未実測) の swift-crypto の分を実測した: `exact: "4.0.0"` に書き換えたコピーで `swift build --target SMBee` が macOS (CommandLineTools) と Linux の container の両方で rc=0 (2026-12-17)。swift-argument-parser (`from: "1.8.1"`) は smbcli だけの依存なので対象外。SwiftLintPlugins の下限は見ていない
- 却下: 下限 4.0.0 が advisory の範囲のバージョン (GHSA-8q93・c24m・rch3・jwv7・9m44) を許す点。どれも SMBee が使わない API (RSA の公開鍵の parse・Scrypt・X25519・VOPRF・X-Wing) の不具合で、固定している 5.2.0 はどれの範囲にも入らない (2026-12-17 に `gh api repos/apple/swift-crypto/security-advisories` で確かめた)。SMBee がこれらの API を使い始めたら下限を上げる
- 更新の経路が無いことは open の 231 のまま

### ci (2026-12-17、main が直接)

- 見た範囲: `.github/workflows/` の 10 本の起動条件と、Sources/SMBee の変更で起動する Test・E2E・Performance。C1 (b) として直近の成功した Test の run (50062419903) と E2E の run (50069613970) のログから skip されたテスト 39 本を集め、どの run でも passed にならなかった 12 本を 1 本ずつ他の経路と突き合わせた
- 発見 1 件 (直した):
  - `SMBPathSeparatorE2ETests` (issue 103 の、結合文字で隠した `..` の実サーバでの扱い) が CI のどこでも走らない → commit `ci: 結合文字の前の区切りを実サーバで測る E2E を CI の smb311-signing-required で回す (issue 288)`。done/200 の記録 3 が「183 の範囲」と回し、183 が OperationDeadline だけで閉じたので落ちていた
- 却下 (他の経路で走る・手で回すと決めてある): `SMBeeResourcePerformanceTests` 4 本 (`bin/ci/resource-performance-container`)、`SMBeeNetworkPerformanceE2ETests` (performance.yml)、`SMBeeSmallReadPerformanceE2ETests` (network-performance-study.yml)、`SMBeeWireStressE2ETests` 2 本 (wire-stress-e2e.yml)、`testReadStreamCountsFileLargerThan4GiB` (`SMBEE_E2E_LARGE`。docs/coverage.md の READ の行に手動と書いてある)、`testSharedSessionRangedReadsHaveMultipleWireResponsesInFlight` (`SMBEE_E2E_WIRE_MULTIFLIGHT`。080 で手元だけと決めた)、`AESCCMBenchmarkTests` (手で回すベンチ。183 が数えないと決めた)
- C2〜C4 は 237・260 の後に構成の変更が 278・287 (並行して作業中) にあるので見ていない

### lint-from-done (2026-12-17、main が直接)

- 見た範囲: 241 (2026-12-05) の後に done になった不具合のうち Sources/SMBee を直したもの 10 本 (242・243・249・250・253・261・262・263・265・267) の原因の節と、`.swiftlint.yml` の custom rule 18 本
- 発見 0 件
- 却下: 262・265・267 (利用側の callback の error を型だけで接続断と分類する) は 3 回続いたが、271 で `SMBDelivery` に寄せて呼び出し側が持ち主を名指しする型になった。lint より強い型で止まっている。ほかの 7 本は 1 か所の判定の誤り (242・249・250・261)・プラットフォームの差 (243)・長さの上限 (263)・後始末の warn (253。`empty_catch_all` が既にある) で、字句で拾える形を持たない
