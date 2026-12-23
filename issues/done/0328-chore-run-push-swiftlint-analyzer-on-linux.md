# 0328 (chore): push ごとの SwiftLint analyzer を Linux の runner へ移す

起票日: 2026-12-23

## 概要

macOS の runner が割り当てられず Test の再実行が続くので、push と pull request の analyzer の job を Linux へ移す（ユーザー指示 2026-12-23）。
毎日 1 回の全ファイルの検査は macOS に残し、Linux で見えない `#if canImport(Network)` などの中を見る。

## 決めたこと (2026-12-23)

移すのは規則ごとに分けた。

| 規則 | push / pull request | 理由 |
|---|---|---|
| unused_declaration | Linux の job `swiftlint-analyze` | 197 ファイルで 0 件と macOS と一致。わざと足した未使用の関数 3 つ（本体・CLI・テスト）を全部検出 |
| unused_import | macOS の `build-test` の最後の step（変わったファイルだけ） | Linux では回せない。Swift 6.2.4 の sourcekitd が `POSIXSocketTransportReceiveTests.swift` など 4 本で毎回 Segmentation fault。macOS で出ない違反も 8 本以上に出る |

- macOS の job は 1 push につき 4 本から 3 本に減る。`build-test` は Build の compiler log を使い回すので、build は増えない
- 毎日の `swiftlint-analyze.yml`（macOS、両方の規則を全部のファイル）は残した。この file を変えた push でも走る

## 失うもの

- macOS 専用のブランチ（`NWConnectionTransport.swift`・CommonCrypto の経路）の中の未使用の宣言は、毎日の run まで見つからない。
  `#if os(Linux)` の中からしか使わない宣言も同じ
- 共有の宣言を macOS 専用のコードだけが使う形は、Linux の job が未使用と誤って報告する（今は 0 件）
- 検査の道具や設定を変えた push は unused_import を全部のファイルに当てるので、`build-test` が長くなる（所要は CI で見る）

## 反証レビュー (opus)

P1 は 0 件。採ったもの: 規則名を直に書くと後から足した規則が push で走らない → `--cross-file-only` と自己テスト。schedule だけの workflow は変えても走らない → `push.paths`。
消した step への参照・古いコメント・scratch の中の log を渡すと消える・Build の失敗の表示が少ない。
採らなかったもの: 時間切れのときに組ごとの出力を upload する step（起きたら足す。切れた組は log の `finished` の行で分かる）。

## 残り

- [x] CI で 2 つの job と毎日の workflow が緑になることと、所要を確かめる（下）

## CI での結果 (2026-12-23、`94ebcb0`)

commit: 「ci: push ごとの SwiftLint analyzer のために macOS の runner を待つ job をなくす (issue 328)」。`bin/ci/verify-agent-push` は rc=0。

| run | 結果 | 所要 |
|---|---|---|
| Test 51215452147 の `swiftlint-analyze`（Linux、unused_declaration、197 ファイル） | 0 件 | job 7 分 45 秒 |
| 同じ run の `build-test`（unused_import、5 組・全ファイル） | 0 件 | step 18 分 51 秒、job 25 分 49 秒 |
| SwiftLint analyzer rules 51215452183（macOS、両方の規則・全ファイル） | 0 件 | job 20 分 |

- この push は検査の道具と設定を変えたので、unused_import が全部のファイルに当たった。変わったファイルだけの push での `build-test` の所要は未実測。
- runner の未割り当ては無くなっていない。この run の 1 回目は `build-test`・`macos-15`・`macos-tsan` が step 0 本で取り消され、
  `gh run rerun --failed` の 1 回目で通った。減ったのは、待つ macOS の job の数（4 本から 3 本）だけ。
