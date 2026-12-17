# 231 (chore): Swift の依存に更新・通知の経路が無い

起票日: 2026-12-05

## 概要

`.github/dependabot.yml` が見るのは `github-actions` だけで、Swift の package (swift-crypto・swift-argument-parser・SwiftLintPlugins) は対象外。repo の Dependabot alerts も無効 (2026-12-05。`gh api repos/jiikko/swift-smbee/dependabot/alerts` が 403「Dependabot alerts are disabled for this repository」)。
`Package.resolved` の更新は、人が `swift package update` を打つときだけ起きる。[230](done/230-security-swift-crypto-pin-in-advisory-range-and-upper-bound-blocks-fixes.md) の swift-crypto 4.5.0 は 2026-07-12 に固定したもので、その 4 日後の 4.5.1 (2026-07-16。critical の修正) に 4 か月以上気づいていなかった。

dependency 監査 (2026-12-05。forge Minimum+) の発見。3 体が一致した。

## 詳細

- `.github/dependabot.yml`: `package-ecosystem: github-actions` の 1 つだけ (monthly。1 つの PR にまとめる)
- `.github/workflows/auto-merge-dependabot.yml`: 週 1 回、`jiikko/shared-workflows` の reusable workflow を呼んで、dependabot の PR を merge する。dependabot.yml のコメントは「CI green を待って」と書くが、reusable workflow の実際の判定はそれより緩い (2026-12-05 に `gh api` で読んだ): 失敗・error・timeout・cancel などの check が 1 つも無く、走っている check も無ければ merge する。check が 0 件の PR も「all green (0 check(s))」として merge する。走っている check があれば「Retry next week」で次の週へ回す
- CI の resolve: `bin/ci/prewarm-swiftpm-artifacts`・`bin/ci/swiftpm-resolve-then` と `.github/workflows/test.yml` に `--force-resolved-versions` は無い (`grep -rn 'force-resolved' bin .github Makefile` が 0 件)。`Package.swift` と `Package.resolved` が食い違ったとき、CI が `Package.resolved` を知らせずに解決し直すかは未実測 (SwiftPM 6.2 の挙動を確かめていない)

### 発火条件

依存に修正の release が出ても、この repo では何も起きない。気づくのは、誰かが release を見たときか、監査を回したときだけ。
230 の表のとおり、swift-crypto の advisory 5 件のうち 4 件は GitHub の全体の一覧に載っていないので、Dependabot alerts を有効にしても、その 4 件は知らされない見込み (未確認)。バージョンの更新の PR (dependabot の `swift`) の方が、気づく経路としては確実。

## 対応方針

1. `dependabot.yml` に `package-ecosystem: swift` を足す。同時に決めること (ユーザー判断):

| 決めること | 選択肢 | 失うもの・懸念 |
|---|---|---|
| swift-crypto の更新を自動で merge するか | する / 自動の merge から外して人が smoke を回す | する: bot の PR は手元の `make smoke` と pre-push の gate を通らない。CI の E2E が走って緑になったことも、上の判定では保証されない (失敗した check が無いことしか見ない。E2E が起動しなかった・skip された PR も merge される)。外す: PR が人を待って溜まる |
| SwiftLintPlugins の更新 | 同じ group / 別の group | lint の規則が増えると、更新の PR で lint が赤になり、自動では入らない (それ自体は安全な止まり方) |
| Dependabot alerts | 有効にする / しない | repo の設定なので、ユーザーが操作する |

2. CI の resolve に `--force-resolved-versions` を付ける (手元の経路は今のまま)。先に、食い違ったときの今の挙動を 1 回実測する (`Package.resolved` を古い値に書き換えた branch で CI の resolve の出力を見る、または手元の一時の checkout で試す)
3. dependabot の `swift` が `Package.resolved` だけを更新するか、`Package.swift` の範囲も触るかを、最初の PR で確かめる

CI の yaml だけの変更で、smoke は不要。push の後に `bin/ci/verify-agent-push` を回す。

## 関連

- [230-security-swift-crypto-pin-in-advisory-range-and-upper-bound-blocks-fixes.md](done/230-security-swift-crypto-pin-in-advisory-range-and-upper-bound-blocks-fixes.md)
- [233-chore-dependency-audit-low-findings-and-rejections.md](done/233-chore-dependency-audit-low-findings-and-rejections.md): reusable workflow を `@main` で参照している件

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 は無し。P2 1 件を反映した: 自動の merge は「CI の緑を待つ」のではなく、失敗した check が無ければ merge する (check が 0 件でも merge する)。P3: Dependabot alerts が無効であることを別の API で確かめた (403 の文)、固定した日。
崩せなかった主張: dependabot.yml が github-actions だけであること、resolve を固定する flag が bin・.github・Makefile・test のどこにも無いこと。

## 進捗

- [ ] dependabot の swift と、自動の merge の範囲の決定 (ユーザー判断)
- [x] `--force-resolved-versions` (ユーザー決定 2026-12-17: 「付ける」)
- 247 から継続 (2026-12-07): 依存を上げる手順を書くとき (230 を含む) に、CLAUDE.md の「smoke が要る変更」に依存の更新を足す。macOS の側の暗号の経路は、手元の smoke でしか実サーバと照合されない。pre-push の smoke の印は `Sources/SMBee` の subtree の hash に結び付くので、`Package.resolved` だけを変えても古い印が有効なまま。印の鍵に `Package.resolved` を入れる案は、247 の監査で意見が割れて採っていない。

- 2026-12-09: [230](done/230-security-swift-crypto-pin-in-advisory-range-and-upper-bound-blocks-fixes.md) は done (swift-crypto を 5.2.0 に固定し、宣言を "4.0.0"..<"6.0.0" に広げた)。この issue は継続

## 推奨案の反証 (2026-12-16、opus の read-only サブエージェント 1 体)

先回りで選ぼうとした案 (dependabot に `swift` を 2 つの group で足し、今の週 1 の自動の merge のまま、CLAUDE.md の「smoke が要る」に依存の更新を足す) は崩れたので、選ばずにユーザーに聞く。

- P1 (main が確かめた): 自動の merge は reusable workflow が `GITHUB_TOKEN` で `gh pr merge --squash` するので、merge の commit の push では Test・E2E・Performance が起動しない。dependabot の merge の唯一の例 `500d7bc` (PR #6) は workflow の run も check も 0 件 (`gh api repos/jiikko/swift-smbee/actions/runs?head_sha=<sha>` と `commits/<sha>/check-runs` が 0)。PR の Performance は 20 ペアの比較をしない (reference を用意する step は push と `workflow_dispatch` だけ)。swift-crypto の更新が遅くしても、次の人の push の `verify-agent-push` がその分を背負う。**github-actions の更新にも今この穴がある**
- P1: 依存の更新を「smoke が要る」に足すことと、smoke を通らない自動の merge は両立しない
- P2: group にしても major は入りうる (`"4.0.0"..<"6.0.0"`・`from: "1.3.0"`)。`update-types: [minor, patch]` で major を分ける
- P2 (未確認): dependabot の Swift の toolchain が `swift-tools-version: 6.2` より古いと、更新の job が manifest を読めずに PR を出さないまま失敗する。足したら最初の job を見る
- 崩せなかった主張: PR では 3 つの workflow が起動する・secret は要らない・swiftlint を別の group にすれば lint の赤が暗号の更新を止めない

## 決定 (ユーザー決定 2026-12-17: 「Swift は足し、手で merge」)

- `.github/dependabot.yml` に `package-ecosystem: swift` を足した (monthly・group は `swift-runtime` (swift-crypto・swift-argument-parser) と `swiftlint`、どちらも minor と patch だけで、major は単独の PR)。名前が URL の形で来うるので pattern は前に `*` を付けた。最初の PR で group に入ったかと、dependabot の job が manifest (`swift-tools-version: 6.2`) を読めたか (Insights → Dependency graph → Dependabot) を見る
- `.github/workflows/dependabot-swift-hold.yml`: branch が `dependabot/swift/` で始まる PR にだけ失敗する check を立てる。reusable の自動の merge は失敗した check のある PR を残すので、Swift の更新は人が `bin/e2e/smoke-all` の後に merge して push する (その push で Test・E2E・Performance が master で走る)。ほかの PR では job が skip され、自動の merge はそれを失敗に数えない
- CLAUDE.md の「smoke が要る」に依存の更新を足した (247 から継続の項目)
- 残り: Dependabot alerts を有効にするか (repo の設定。ユーザーが操作する)、CI の resolve に `--force-resolved-versions` を付けるか (先に食い違ったときの挙動を測る)。github-actions の自動の merge でも master の push の workflow が走らない件は、この issue の外 (reusable の側か、merge の後に `workflow_dispatch` を起こす step) で、今は記録だけ
- 2026-12-17 実測 (`--force-resolved-versions` の前に測る項): HEAD を `git archive` で一時の dir に出し、`Package.resolved` の swift-argument-parser だけを 1.8.0 (`Package.swift` の `from: "1.8.1"` を満たさない) に書き換えて、手元 (Swift 6.4、CommandLineTools) で `swift package resolve` を 2 通り打った。
  - 付けない: rc=0。`Package.resolved` を知らせずに 1.8.2 に書き直して進む (stderr に警告も無い)。CI の resolve も同じ形なら、食い違いは緑のまま通る
  - `--force-resolved-versions`: rc=1。`error: an out-of-date resolved file was detected at …/Package.resolved, which is not allowed when automatic dependency resolution is disabled` で止まり、`Package.resolved` は 1.8.0 のまま
  - CI の Linux のイメージ (`bin/ci/swift-image`) では測っていない。付けるかは「食い違いを CI で止めたいか」の判断で、止める側の失敗は Dependabot の PR が `Package.resolved` を一緒に直す限り起きない見込み (未確認)。ユーザーに聞く

## 決定と対応 (ユーザー決定 2026-12-17: 「付ける・alerts は自分で有効化」)

- CI の resolve (`bin/ci/prewarm-swiftpm-artifacts`。`bin/ci/swiftpm-resolve-then` と `bin/linux-test` が通る) に `--force-resolved-versions` を付けた。
  `Package.swift` を満たさない `Package.resolved` は、書き直されて緑で通るのではなく resolve で落ちる
  - 付ける前の実測 (2026-12-17。`git archive HEAD` の写しで): 今の HEAD は手元 (Swift 6.4、CommandLineTools) でも CI の Linux のイメージ (Swift 6.2.4、`bin/linux-test run`) でも、
    付けても付けなくても rc=0 で `Package.resolved` を変えない (形式の書き直しによる偽の赤は無い)。swift-argument-parser を 1.8.0 に書き換えた写しは、Linux でも rc=1・
    `error: an out-of-date resolved file was detected …` で止まり、ファイルを変えない (手元の結果は上の 2026-12-17 実測)
  - 食い違いは一時的な失敗ではないが、再試行の輪 (キャッシュを消して 15 秒おきに 3 回) を同じく回る。まれな場面なので、SwiftPM の error の文で分ける形 (出力の字面に頼る) にはせず、
    最後の失敗の文に直し方 (`swift package resolve` を打って commit する) を足した
  - テスト: `bin/ci/test-performance-scripts` の `test_prewarm_retry_then_success` が、各試行の argv にフラグがあることを見る。フラグを外す変異で赤、戻して緑 (29 scenarios)
  - docs/testing.md の resolve の項に書いた
- [ ] Dependabot alerts を有効にする (repo の設定。ユーザーが GitHub の Settings → Code security で操作する)。有効にしたら `gh api repos/jiikko/swift-smbee/dependabot/alerts` が 403 でなくなることを見て、この issue を閉じる
