# 233 (chore): dependency 監査の low の発見・外した候補の記録

起票日: 2026-12-05

## 概要

dependency 監査 (2026-12-05。forge Minimum+。swift-language-expert・architecture-reviewer・swiftui-test-expert の 3 体 + クロスレビュー。読んだ木は 5f70324) のうち、単独の issue にしなかったものの記録。対象は `Package.swift`・`Package.resolved`・`.github/workflows/`・`.github/dependabot.yml`・`bin/`・`test/e2e` の image。監査は build・test を回していない。

全数: 統合の出力は high 0・medium 4・low 7・外した候補 3・意見が割れた点 3。**未使用・重複の依存は 0 件** (3 体とも manifest と import を突き合わせた。自分でも `Sources` の import を数えた: ArgumentParser・CommonCrypto・Crypto・CryptoExtras・Foundation・Dispatch・Network・Darwin・Glibc。宣言した 3 つの package のうち、import されないものは無い。SwiftLintPlugins は plugin として使う)。

| 統合の出力 | 行き先 |
|---|---|
| medium-1 (固定が 4.5.0)・medium-3 (上限)・low-7 (Linux での検証)・割れた点 3 | [230](230-security-swift-crypto-pin-in-advisory-range-and-upper-bound-blocks-fixes.md) |
| medium-2 (更新の経路)・low-4 (`--force-resolved-versions`) | [231](../231-chore-swift-dependencies-have-no-update-path.md) |
| medium-4 (toolchain の出どころ)・low-1 (tag だけの image)・割れた点 1 | [232](232-ci-swift-toolchain-version-declared-in-three-places.md)。232 で解消 (2026-12-11。直書きは残し、`.swift-version` とのずれを検査で止める) |
| low-2・3・5・6・割れた点 2 | この issue の記録 1〜4 |
| 外した候補 3 | この issue の「外した候補」 |

## 記録

### 1. SwiftLintBuildToolPlugin が 3 つの target (SMBee・smbcli・SMBeeTests) に付いている

- [169](169-chore-security-audit-low-findings-and-rejections.md) の記録 5 が「条件: dependency の監査」として持っていた項目 (169 は 2026-12-10 に done。この項目はここが持つ。`Package.swift` の plugin の行に 064 とこの issue を指すコメントを書いた)
- **依存する側の build で plugin が走ることは、既に観測されている**: [done/064](064-ci-swiftlint-strict-no-warnings.md) の背景が、obaket が SMBee をソースの依存として build すると swift-smbee の plugin も走り、warning が obaket の build のログに大量に流れ込んでいた (2026-07-23 に obaket の CI のログで見つかり、obaket の issue 429 で対処した) と記録している。064 はその対処として、この repo の lint を warning 0 に保つことを選んだ (plugin を外す、ではない)。169 の記録 5 と、今回の監査の「未確認」は、この記録を見落としていた
- まだ分かっていないのは、依存する側で SwiftLintBinary を取りに行くか・Xcode の「Trust & Enable」の確認が出るか
- 外すかどうかはユーザー判断。064 の関連が、親の repo (my-products) の `.claude/rules/swiftlint-plugin.md` の方針 (plugin が正本・brew は使わない・shared-workflows は補完) を挙げている。外す案は、064 の選択とこの方針を改めることになる
- SwiftLintPlugins は command plugin としても使っている (`test.yml` の strict の lint と `bin/ci/lint-analyze`)。build tool plugin を target から外しても、この 2 つはそのまま動く
- 外すなら、3 つの target をまとめて扱い、CLAUDE.md の「`swift build` の lint plugin では走らない analyzer rules」の記述と、lint の入口 (`make lint-analyze`・CI の SwiftLint の job) を同じ変更で直す。plugin を外した後も SwiftLintPlugins への依存の宣言は残る (command plugin に使う)。そのとき利用する側の解決に SwiftLintPlugins が残るかは未確認 (SwiftPM が、使う product に要らない package を解決から外す可能性がある)

### 2. 依存の下限 (swift-argument-parser 1.3.0・swift-crypto 4.0.0・SwiftLintPlugins 0.63.0) で build できるかを検査していない

- `Package.resolved` は 1.8.2・4.5.0・0.65.0 で、CI はこの組だけを見る。宣言の下限で解決した利用者の build が通るかは分からない
- `CommandConfiguration` が `Sendable` になったバージョンは、監査の 1 体が 1.4.0、反証レビューが 1.3.1 (1.3.0 は `public struct CommandConfiguration {`、1.3.1 は `: Sendable` 付き) と報告して割れた。どちらにしても、Swift 6 の言語モードで 1.3.0 は通らない見込み (未実測)。下限は実測で決める
- swift-crypto の下限の手がかり: [done/075](075-perf-linux-aes-ccm-pure-swift-throughput.md) が「`AES.CMAC` は 3.14.0 から、`AES.permute` は 2.2.4 から」と記録している (反証レビューが見つけた)
- 進めるなら: Linux の container で下限に固定して `smbcli` を build し、通る最小のバージョンに下限を上げる。230 の 2 と同じ作業にする

### 3. テストの target が、Crypto・ArgumentParser を依存に宣言せずに import している

- `Package.swift` の `SMBeeTests` の依存は `SMBee`・`smbcli` だけ。`Tests/SMBeeTests` の 6 ファイルが `import Crypto` (4 ファイル) か `import ArgumentParser` (2 ファイル) を書いている (`grep -rln '^import Crypto\|^import ArgumentParser' Tests`)。今は、依存先の target を通して見えているので build は通る
- 最初の本文は「`SMBee` の `import Crypto` を `internal import` に変えると、テストから見えなくなる」と書いたが、根拠が弱い (反証レビュー): テストのファイルは自分で `import Crypto` を書いていて、module は SwiftPM の検索の経路で見つかる。`SMBee` の側の import の公開の度合いは、その経路を変えない (未実測)
- 壊れうるのは、SwiftPM が宣言の無い import を検査するとき (`--explicit-target-dependency-import-check` など)。この flag は、宣言の漏れを見つける手段にもなる
- 進めるなら: テストの target に `.product(name: "Crypto", …)`・`.product(name: "ArgumentParser", …)` を足す

### 4. auto-merge-dependabot が、reusable workflow を @main で参照している

- `.github/workflows/auto-merge-dependabot.yml` の `uses: jiikko/shared-workflows/.github/workflows/auto-merge-dependabot.yml@main`。`contents: write`・`pull-requests: write` と、`checks`・`statuses`・`actions` の read を渡す
- 同じ持ち主の repo なので、優先度は低い。`jiikko/shared-workflows` に tag は 0 個 (2026-12-05) なので、tag で固定するには先に tag を作る必要がある。SHA で固定したとき、tag の無い repo の更新を dependabot が運ぶかは未確認。branch の参照を意図しているなら、理由をコメントに残す
- この reusable workflow は、check が 0 件の PR も merge する (231 の詳細)。直す場所は shared-workflows の側で、この repo の外
- `actions/checkout@v7` などの公式の action を major の tag で参照している件は、発見から外した (下)

## 外した候補

1. **公式の `actions/*` を SHA で固定していないことを、独立の発見にすること**: dependabot (monthly) と自動の merge が更新を運んでいる。再提起に要るのは、公式でない action を tag で参照している箇所
2. **Samba のバージョンを固定・assert する**: `docs/testing.md` が、distro の Samba を使う方針を書いている。`smbd --version` はログと計測の metadata に出ている。固定すると security update を人が追うことになる。232 の 3 で、job の summary に出す程度に留める
3. **既に決めた設計**: macOS の runner の Swift を最低バージョンの検査だけで受けること (`test.yml` のコメント)、性能の container の準備の時間 ([done/057](057-ci-perf-environment-metadata-and-image-pinning.md))、CommonCrypto と swift-crypto を両方使うこと (`Package.swift` のコメント: macOS で BoringSSL を二重に link しないため)、CI の strict の lint のバージョンを plugin と揃えること ([done/064](064-ci-swiftlint-strict-no-warnings.md)。064 は analyze には触れていない)

## 攻めたが見つからなかった範囲

- 未使用・重複の依存: 0 件
- branch を参照する Swift の依存: 0 件 (3 つとも `from:` のバージョンの範囲)
- `bin/`・`scripts/` が前提にする外部の道具のバージョンの食い違い: 報告なし

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

230〜233 をまとめて 1 体に反証させた。P1 は 1 件で、この issue の記録 1 (依存する側で plugin が走ることは done/064 が既に観測していた)。P2 は 7 件 (231 に 1・232 に 2・この issue に 4) で、各 issue に反映した。この issue の 4 件: `Sendable` になったバージョン、`internal import` の説明、064 が analyze に触れていないこと、shared-workflows に tag が無いこと。
崩せなかった主張: 行き先の表 (漏れ・重複なし)、`Package.resolved` の値、未使用の依存が 0 件、169 の記録 5 の引用、外した候補 1・2 の出典。
確かめていない: obaket と my-products の中身 (この機械に checkout が無い)、SwiftPM の挙動 (読み合わせだけ)。

## 進捗

- [x] 記録 (2026-12-05)
- [x] 記録 3 (2026-12-09): `Package.swift` の `SMBeeTests` に `.product(name: "Crypto", …)`・`.product(name: "ArgumentParser", …)` を足した。数え直すと import しているのは 8 ファイル (Crypto 4・ArgumentParser 4。起票時の 6 から増えていた)。Linux container (`bin/ci/swift-image`) で `swift build --build-tests` が通った。
  - 宣言の漏れを機械で止める手段は無いまま: `--explicit-target-dependency-import-check error` は、宣言を足す前の `Package.swift` (HEAD の `git archive`) でも何も報告せず rc=0 だった (Linux・Swift 6.2 の image、2026-12-09)。この flag は今の toolchain ではこの形の漏れを見ない。
- 記録 1・2・4 は手つかず (記録 1 はユーザー判断、2 は 230 の 2 と同じ作業、4 は shared-workflows の側)。記録の issue として残すものが無くなるまで done にしない

- 2026-12-09: [230](230-security-swift-crypto-pin-in-advisory-range-and-upper-bound-blocks-fixes.md) は done (swift-crypto を 5.2.0 に固定し、宣言を "4.0.0"..<"6.0.0" に広げた)。この issue は継続

- 2026-12-16: 記録 2 を測った (macOS、CommandLineTools の Swift、使い捨ての worktree で `exact:` に固定して `swift build`): swift-crypto 4.0.0 と swift-argument-parser 1.3.0 では smbcli が `CommandConfiguration` の Sendable (static の `configuration`) で落ちる。1.3.1 では `asyncParseAsRoot` が無くて落ちる (cache の repo を tag ごとに `git grep` すると、`asyncParseAsRoot` は 1.8.1 から)。1.8.1 と swift-crypto 4.0.0 では build が通る。`Package.swift` の下限を `from: "1.8.1"` に上げ、理由をその行に書いた。swift-crypto の下限 4.0.0 は macOS で build が通った。Linux (CryptoExtras の経路) の下限は測っていない。SwiftLintPlugins は plugin なので測っていない
- 2026-12-16: 記録 4: `@main` の参照は残し、理由 (同じ持ち主の repo・tag が 0 個 (`gh api repos/jiikko/shared-workflows/tags` で確かめた)・直しが全部の repo に届く) と、SHA で固定に変える条件を `auto-merge-dependabot.yml` のその行に書いた。合わせて、merge が GITHUB_TOKEN の push なので merge の commit で push の workflow が起動しないこと (231 の反証で分かった) を書いた
- 残り: 記録 1 (build tool plugin を製品の target から外すか。done/064 の選択と親の repo の方針を改めることになるので、ユーザー判断)
- 2026-12-17: 記録 1 はユーザー決定 (2026-12-17) で「今のまま」: build tool plugin を製品の target から外さない (done/064 の選択と親の repo の方針を保つ)。依存する側の build で lint が走り続け、error の rule を足すとそちらの build も止まりうることは、241 の記録 2 のとおり rule を足すときに今の当たりが 0 件かを確かめて入れる。記録 1〜4 が全部決着したので done にする

## 検証 (2026-12-17)

- 手元: Linux の container の unit 全体 (1335 本・0 failures) と、Apple container の Samba 4.19 (smb311-signing-required) に当てた `SMBeeE2ETests` (29 本・0 failures)。新しいテストは、直す前の形に戻す変異で赤になることを Linux で確かめた (256 のテストは macOS だけなので CI で通ったことだけを確かめた)
- CI: f97bb5a の Test の run (49839263237) は macos-15 で 1359 本・0 failures (所要の上限の検査だけが赤で、beaa9db で直した)、E2E・Performance・Issues は success。beaa9db の run は (49848684769 ほか) で Test・E2E・Performance・Issues が success (Test は runner が割り当てられず 15 分で cancelled になった job を 2 回再実行した)。Performance の regression gate は PASS で、read_stream・write_stream の throughput と CPU はどれも within noise
