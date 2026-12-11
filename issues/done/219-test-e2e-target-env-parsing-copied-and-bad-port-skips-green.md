# 219 (test): E2E の接続先の環境変数の読み取りが 11 ファイルに手書きされ、共有の関数だけが port の誤りを skip にする

起票日: 2026-12-05

## 概要

E2E のテストは、接続先 (`SMBEE_E2E_HOST`・`SMBEE_E2E_PORT`・`SMBEE_E2E_SHARE`・`SMBEE_E2E_USERNAME`・`SMBEE_E2E_PASSWORD`) を環境変数から読む。共有の `requireE2EProfile` (`Tests/SMBeeTests/SMBE2ETarget.swift`) を使うのは 2 ファイルだけで、11 ファイルは各テストの中に同じ読み取りを手で書いている。
port が数値として読めないとき、手書きの読み取りは全部失敗にするが (手段は 4 通り)、共有の `requireE2EProfile` だけが `XCTSkip` を投げる。

test-helpers 監査 (2026-12-05。forge Minimum+) の発見。重さは low: skip が緑になる経路は、手で `SMBEE_E2E=1 swift test` を打つときだけ (launcher と CI は別の検査で止まる。下の「発火条件」)。主題は、読み取りの写しを 1 つに寄せること。

## 詳細

### 該当箇所

- 共有: `SMBE2ETarget.swift` の `requireE2EProfile(_:)`。`SMBEE_E2E` が 1 でなければ skip、profile が合わなければ skip、port が `UInt16` に読めなければ skip
- `requireE2EProfile` を呼ぶファイル: `SMB311NegotiatedAlgorithmsE2ETests.swift`・`SMBSessionProtectionE2ETests.swift` の 2 つ
- `SMBEE_E2E_PORT` を自分で読むファイル: 11 (`SMBeeE2ETests`・`SMB311EncryptedLargeIOE2ETests`・`SMBDfsReferralE2ETests`・`SMBeeNetworkPerformanceE2ETests`・`SMBeeOperationDeadlineE2ETests`・`SMBeeSharedSessionRangedReadE2ETests`・`SMBPathSeparatorE2ETests`・`SMBeeWireStressE2ETests`・`SMBReparsePointE2ETests`・`SMBOperationalCoverageE2ETests`・`SMBUnicodePathE2ETests`)。`SMBeeE2ETests.swift` だけで 24 行
- 手書きの読み取りで port が読めないとき: `XCTFail` して return・`XCTFail` して throw・自前の error を throw・`XCTUnwrap` の 4 通りで、どれも失敗になる。値が無いときだけ 445 を使う (`?? "445"`)

### 発火条件

- 手で `SMBEE_E2E=1 SMBEE_E2E_PORT=<数値でない値> swift test` を打つと、`requireE2EProfile` を使う 2 ファイルのテストは skip になり、ほかの 11 ファイルのテストは失敗する。同じ設定の誤りで結果が割れる
- launcher の経路では起きない: `bin/e2e/container-samba.sh` は port が数字で 1〜65535 であることを先に検査して止まる。CI の `e2e.yml` は port を固定で渡し、`requireE2EProfile` を使う 2 クラスは matrix の `required_test` に入っていて、`bin/ci/require-xctest-passed` が「passed が 1 回・skipped が 0 回」を要求する (skip は CI で赤になる)

読み取りが 11 ファイルに写されていることの費用は、接続先の欄を 1 つ足す・省略時の値を変えるときに、11 ファイルを揃えて直す必要があること。

## 対応方針

1. profile を問わない `requireE2E()` (と、除く profile を指定する形) を `SMBE2ETarget.swift` に足し、各ファイルの手書きの読み取りを置き換える (挙動を変えない commit)
2. `SMBEE_E2E` が 1 なのに port が読めないときは、共有の関数でも skip ではなく失敗にする (挙動が変わるので 1 と別の commit)。`SMBEE_E2E` が未設定のときの skip は残す (ここを失敗にすると、ふつうの `make test` が全部赤になる)
3. `SMBeeNetworkPerformanceE2ETests` は、古い commit へ写して使う harness なので置き換えない。理由を `SMBE2ETarget.swift` に 1 行残す
4. 確かめ方: `bin/e2e/smoke-all` で 3 つの profile (smb302-encrypted-required・smb311-signing-required・smb422-reparse) を回し、置き換えた 10 ファイルのテストが走ることを見る。`requireE2EProfile` を使う 2 クラスが要求する profile は smoke-all に無いので、そちらは CI の E2E の matrix で見る。2 の確認は、launcher を通さずに `swift test --filter` へ不正な port を直接渡す (launcher は先に止まる)

## 関連

- [198-test-local-smoke-marker-written-without-proof-tests-ran.md](../waiting/198-test-local-smoke-marker-written-without-proof-tests-ran.md): ローカルで「走った証拠」を見る論点
- [199-test-sparse-e2e-assertion-holds-without-a-hole.md](199-test-sparse-e2e-assertion-holds-without-a-hole.md): E2E の skip の別の例

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 1 件を反映した: launcher と CI の経路では、port の誤りは skip の緑にならない (launcher の検査と `require-xctest-passed`)。直した記述: 自分で読むファイルは 11 (13 と書いていた)、手書きの読み取りは全部失敗にする (445 に置き換えるものは無い)、smoke-all が回す profile。重さを low にした。崩せなかった主張: 共有を使うのは 2 ファイル、共有は port が読めないと skip。

## 進捗

- [x] `requireE2E()` を足して置き換える (commit「test(e2e): E2E のテストが接続先を読む処理を requireE2E 1 つに寄せる (issue 219)」)
  - `SMBE2ETarget` に `username`・`password`・`profile` を足し、`credential` は 2 つから作る。手書きの読み取り 10 ファイル (`SMBeeE2ETests` は 14 のテストと helper 1 つ) と、
    ファイルごとの写しの型と error (`ConnectionDetails` 3 つ・`E2EConnectionDetails`・`SharedSessionConnectionDetails`・`E2EConfigurationError` 2 つ・`ReparseE2EConfigurationError`) を消した
  - port が読めないときは `SMBE2EConfigurationError` を投げて失敗にする (手書きの読み取りと同じく失敗。`requireE2EProfile` は 2 の commit まで skip のまま)
  - `SMBReparsePointE2ETests` の helper は profile の guard (`smb422-reparse`) を持っていたので、`requireE2EProfile("smb422-reparse")` にした。この 2 本だけ、
    port の誤りが前の失敗から skip に変わる (2 の commit で失敗に戻る)
  - 対応方針の「除く profile を指定する形」は足さなかった。profile で除く guard はテストごとに文言が違い (guest を除く・readonly の share がある profile だけ等)、
    テストの中に残した方が読める
  - 確かめ方: Linux の container の Swift 6.2 から Apple container の Samba へ。smb302-encrypted-required で 8 クラスを回し、置き換えたクラスはどれも passed
    (skip は profile・`SMBEE_E2E_LARGE`・`SMBEE_E2E_STRESS` の guard だけ)。smb311-signing-required で `SMBPathSeparatorE2ETests`、smb422-reparse (debian:13-slim) で
    `SMBReparsePointE2ETests` の 2 本が passed。この Mac の CommandLineTools には XCTest が無いので、macOS でのテストの build はしていない (Linux の build と CI に任せる)
- [x] port の誤りを失敗にする (commit「test(e2e): SMBEE_E2E があるのに port が読めないときは、どの E2E のクラスも失敗にする (issue 219)」)
  - `requireE2EProfile` の skip を外し、`requireE2E` と同じ `SMBE2EConfigurationError` にした。2 つの関数は環境変数の辞書を引数で受け取れる (渡さなければ process の環境)
  - テスト: `SMBE2ETargetTests` (4 本。launcher が無いときの skip・port の誤りの失敗・別の profile の skip・設定の値と省略時の値)。`requireE2EProfile` に port の skip を戻す変異で
    `testAPortThatIsNotANumberFailsInsteadOfSkipping` が赤
  - 対応方針 4 の確かめ方: `SMBEE_E2E=1 SMBEE_E2E_PORT=4a5 SMBEE_E2E_PROFILE=smb311-cmac-signing` で `swift test --filter` を直接打ち、`SMB311NegotiatedAlgorithmsE2ETests` の
    CMAC のテスト (共有の helper の経路)・`SMBUnicodePathE2ETests`・`SMBeeE2ETests.testAuthenticatedFastSmoke` が失敗、別の profile のテストだけが skip
  - 挙動の差: `requireE2E` は profile の guard より先に呼ぶので、別の profile 向けのテストも port の誤りで失敗する (前は profile の guard で skip になるものがあった)。同じ設定の誤りは
    どのクラスでも失敗になる、がこの issue の求める形
  - 183 の検査 `bin/ci/check-e2e-class-runners` は、helper の unit test (`environment:` を渡す呼び出し) を E2E のクラスに数えないようにした (引数なしか profile の文字列で呼ぶものだけを数える。fixture 18 シナリオ)
### 反証レビュー (2026-12-11、opus の read-only サブエージェント 1 体。183 の修正の差分と合わせて)

P1・P2 は無し。P3 3 件:

- 1 の commit を「挙動を変えない」と書いたのは、port が正しいときに限る。手書きの guard は profile・`SMBEE_E2E_STRESS` を見てから port を読んでいたが、今は `requireE2E()` を先に呼ぶので、
  port の誤りのとき別の profile 向けのテスト (`SMB311EncryptedLargeIOE2ETests`・`SMBDfsReferralE2ETests`・`SMBUnicodePathE2ETests`・guest の smoke・`SMBeeWireStressE2ETests`) も失敗する。
  緑に倒れる向きではないので受け入れた
- `requireE2EProfile` は profile を先に見るので、port の誤りのとき別の profile 向けのテストは skip、手書きの profile の guard を持つクラスは失敗する。結果がクラスで割れる。
  受け入れ、`SMBE2ETargetTests` の冒頭の文を「走る profile のテストはどのクラスでも失敗する」に直した (「どのクラスも失敗」は言い過ぎだった)
- 2 の commit で検査が E2E のファイルを選ぶ呼び出しの形を「引数なしか文字列」に狭め、`requireE2E(environment: ProcessInfo…)`・行をまたぐ呼び出し・識別子を渡す呼び出しが選ばれなくなっていた
  (今それに当たるファイルは無い)。「その行に `environment:` が無い `requireE2E…(` を呼ぶファイル」を選ぶ形に直し、分からない形は E2E として数える向きにした。fixture `split-call` を足し 19 シナリオ。
  狭い形に戻す変異で `split-call`、除外を外す変異で `helper-unit-test` が赤

崩せなかったもの: 10 ファイルの省略時の値と環境変数の名前・runner が名指すクラス名・`SMBE2ETargetTests` が unit の lane で走ること (`--skip SMBeeE2ETests` に当たらない)・今ある E2E のファイルが検査から漏れること・183 の修正 (`--skip` の引数・行末のコメント・`description:` の行)

- [x] smoke-all と CI の E2E で確かめる: この Mac では make smoke が動かないので、手元は Linux の container から 3 profile で確かめた (上)。CI の E2E は f0bb53f の push の run (https://github.com/jiikko/swift-smbee/actions/runs/48594683200) が success (2026-12-11)。同じ run で 183 の `SMBeeOperationDeadlineE2ETests.testRecursiveFacadeOperationsWithOperationTimeout` も passed
- 2026-12-06: 199 は done (sparse の E2E が穴の位置まで確かめる)。この issue の残りは継続
