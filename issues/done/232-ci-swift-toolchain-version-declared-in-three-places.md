# 232 (ci): Linux の CI の Swift toolchain のバージョンが 3 通りの出どころで決まる

起票日: 2026-12-05

## 概要

Linux の CI が使う Swift の container image は、job によって 3 通りの決め方をしている。

| 決め方 | 使う場所 |
|---|---|
| `.swift-version` を読んで `swift:<バージョン>` (tag だけ) | `.github/workflows/test.yml` の Linux の unit・ASan・coverage (4 か所) |
| workflow に `"6.2"` を直に書く | `e2e.yml` (12 行)・`samba-compat.yml` (7 行)・`wire-stress-e2e.yml`・`performance.yml`・`network-performance-study.yml` (各 1 行) の `swift_version`・`SWIFT_VERSION`。計 22 行。`test/e2e/run-swift-in-container.sh` が `swift:${SWIFT_VERSION}` を引く |
| `.swift-version` と `.swift-image-digest` から `swift:<バージョン>@sha256:…` | `bin/ci/swift-image` (resource の性能の計測だけ。`bin/ci/run-resource-performance`・`bin/ci/run-performance-regression` が使う) |

今はどれも 6.2 で揃っている。`.swift-version` を上げたとき、直書きの 22 行は追従せず、unit は新しい toolchain・E2E は古い toolchain で走る。どちらも緑になりうるので、食い違いに気づけない。

dependency 監査 (2026-12-05。forge Minimum+) の発見。3 体が一致した。

## 詳細

- 直書きの行は `grep -nE 'swift_version|SWIFT_VERSION|swift:6' .github/workflows/*.yml | grep '6\.2'` で数えた (22 行)
- tag だけの image (1・2 行目) は、同じ tag の中身が入れ替わる (6.2.x の patch の更新)。digest で固定しているのは resource の性能の計測だけで、[done/057](057-ci-perf-environment-metadata-and-image-pinning.md) が計測の再現のために入れた。同じ `performance.yml` の network の性能の job (`SWIFT_VERSION: "6.2"`) と `network-performance-study.yml` は tag で計測する (study は実行時の digest を記録するだけ)
- 057 は unit・E2E を固定しない理由を書いていない (題と受け入れ条件が resource の性能だけを対象にしていて、unit・E2E には触れていない。意図した線引きの記録ではない。反証レビューが読んだ)。関係する記述は、`e2e.yml` の matrix のコメント (`test.yml` と同じく 6.2 だけ) と、`bin/ci/update-swift-image-digest`・`docs/performance-resource-baseline.md` の「`.swift-version` を変えたら digest を取り直す」
- 監査の 2 体の観測が割れた点: 「`swift:6.2` の tag が今指す digest は `.swift-image-digest` と別物」(1 体。Docker Hub の API) と、「2026-12-05 の run では tag の側も 6.2.4 で、固定した側と同じ」(1 体。run のログ)。digest が違ってもバージョンが同じことはありうる (再 build)。どちらも自分では確かめていない

### 発火条件

`.swift-version` を 6.3 に上げる commit。`test.yml` の unit は 6.3 で、E2E・samba-compat・wire-stress は 6.2 のまま走る。6.3 でだけ出る不具合 (か 6.2 でだけ出る不具合) が、片方の job でしか検査されない。

## 対応方針

1. 直書きの `"6.2"` を無くし、`.swift-version` を 1 か所で読んで image を決める。`test/e2e/run-swift-in-container.sh` は、バージョンではなく image の名前を受け取る形にする (`bin/ci/swift-image` の出力をそのまま渡せる)
2. 1 をすぐに入れないなら、つなぎとして「workflow の `swift_version` が `.swift-version` と一致する」検査を `bin/ci/` に足し、CI で回す
3. unit・E2E の image も digest で固定するかを決める (ユーザー判断):

| 案 | 何が起きるか | 失うもの |
|---|---|---|
| 固定する (`bin/ci/swift-image` に揃える) | 同じ commit の全 job が同じ toolchain で走る | toolchain の patch の更新 (security fix を含む) を、人が digest を書き換えて取り込む運用になる |
| 固定しない | patch の更新は自動で入る | job によって patch のバージョンが違いうる。`swift --version` の全文を job の summary に出して、違いを見えるようにする |

4. 今すぐ直すか、次に toolchain を上げるときに合わせるかも選べる (今は揃っていて、壊れるのは `.swift-version` を変えたときだけ)

CI の yaml と script だけの変更で、smoke は不要。push の後に `bin/ci/verify-agent-push` を回す。E2E の launcher を変えるので、`bin/ci/test-e2e-launchers` が通ることを見る。

## 関連

- [done/057-ci-perf-environment-metadata-and-image-pinning.md](057-ci-perf-environment-metadata-and-image-pinning.md): 計測の image の固定
- [233-chore-dependency-audit-low-findings-and-rejections.md](../233-chore-dependency-audit-low-findings-and-rejections.md)

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 は無し。P2 2 件を反映した: digest で固定しているのは resource の性能だけ (network の性能は tag)。057 は unit・E2E を固定しない理由を書いていない (未確認と書いた点を埋めた)。
崩せなかった主張: `test.yml` の 4 か所、直書き 22 行の内訳 (どれも image の tag に使われ、表示だけの行は無い)、E2E が `.swift-version` を読む経路が無いこと、バージョンの一致を検査する script が `bin/ci` に無いこと。
確かめていない: `swift:6.2` の tag が今指す digest と `.swift-image-digest` の関係 (監査の 2 体の観測が割れたまま)。

## 進捗

- [x] 一致の検査を足した (2026-12-11、対応方針 2): `bin/ci/check-swift-version-pins` が `.github/workflows/*.yml` の `swift_version` / `SWIFT_VERSION` の直書き
  (flow の list の各要素も) と `swift:<数字>` の image を `.swift-version` と比べ、違えば file:line を出して rc 1。直書きが 1 つも見つからなければ rc 2 (形が変わって照合が外れたとき)。
  `make lint` と `test.yml` の job `workflow-swift-version` で回す。自己テストは `bin/ci/test-check-swift-version-pins` (8 場面。CI の同じ job だけで回す)
  - 今の数: 9 ファイル・23 個 (本文の 22 行に、`e2e.yml` の smbcli の `swift_version: ["6.2"]` の 1 個が加わる)
  - 変異で赤: list の分割を外す / image の照合を外す / コメントを外さない / 0 件を通す → どれも自己テストが落ちる。`samba-compat.yml` の 1 行を 6.3 にする → 実物の検査が rc 1
  - 入口: CLAUDE.md の `make lint` の段落・docs/testing.md・docs/performance-resource-baseline.md
- [x] 反証レビュー (opus、2026-12-11): P1 なし
  - P2 (直した): 3 つ目の出どころ `.swift-image-digest` が `.swift-version` と結び付いていない。`.swift-version` を上げて digest を取り直し忘れると、
    `swift:6.3@sha256:<6.2 の digest>` を digest で引き、6.2 で計測する。`.swift-image-digest` を `<バージョン> sha256:…` の形にし、`bin/ci/swift-image` が
    書いたバージョンと `.swift-version` が違えば落ちる (`bin/ci/update-swift-image-digest` がバージョンも書く)。`test-performance-scripts` の `test_swift_image` に、
    違うバージョン・バージョン無しの 2 場面を足した。比較を外す変異で `test_swift_image` が赤
  - P3 (記録・直していない。今の repo には無い形): YAML の anchor (`&v "6.3"`)・`!!str`・`${{ inputs.v || '6.3' }}` の既定値・`swift-version:` (ハイフン)・
    flow の mapping (`[{swift_version: "6.3"}]`)・引用符つきのキー・`workflow_dispatch` の input の `default:`・`swiftlang/swift:nightly-6.3` の image は照合しない。
    どれかを書く変更が来たら、検査の照合を足す。自己テストに、引用符の中の `#` の場面が無い (コメントの外し方の引用符の扱いを消しても緑)。偽の赤になるだけで偽の緑にはならない
- [x] 直書きを無くす案 (対応方針 1) は採らない: ユーザー決定 (2026-12-11)「6.2 をハードコードでいい」。直書きは残し、ずれを検査で止める
- [x] digest の固定の範囲: unit・E2E は固定しない (tag の `swift:6.2` のまま。patch の更新は自動で入る)。ユーザー決定 (2026-12-11) のハードコードの指示に従い、digest は resource の性能の計測 (`bin/ci/swift-image`) だけのまま
- 245 で継続 (2026-12-07): macOS の job (`build-test`・`macos15-build-test`・`macos-tsan`・`macos15-probe.yml`) は `bin/ci/select-xcode-for-swift-version` で `.swift-version` を読み、満たす Xcode を選ぶようになった。macOS の側は `.swift-version` が 1 か所の出どころになった。Linux の直書きの 22 行はこの issue のまま
- [x] CI で確かめた (2026-12-11): 756aa4c の push の run で Test・E2E・Performance・Issues が通った (`bin/ci/verify-agent-push` rc=0。Performance の run は
  https://github.com/jiikko/swift-smbee/actions/runs/48766052633)。job `workflow-swift-version` を含む Test が緑で、`bin/ci/swift-image` が新しい形の `.swift-image-digest` を読んで計測した
