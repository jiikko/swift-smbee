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

- [198-test-local-smoke-marker-written-without-proof-tests-ran.md](198-test-local-smoke-marker-written-without-proof-tests-ran.md): ローカルで「走った証拠」を見る論点
- [199-test-sparse-e2e-assertion-holds-without-a-hole.md](done/199-test-sparse-e2e-assertion-holds-without-a-hole.md): E2E の skip の別の例

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 1 件を反映した: launcher と CI の経路では、port の誤りは skip の緑にならない (launcher の検査と `require-xctest-passed`)。直した記述: 自分で読むファイルは 11 (13 と書いていた)、手書きの読み取りは全部失敗にする (445 に置き換えるものは無い)、smoke-all が回す profile。重さを low にした。崩せなかった主張: 共有を使うのは 2 ファイル、共有は port が読めないと skip。

## 進捗

- [ ] `requireE2E()` を足して置き換える
- [ ] port の誤りを失敗にする
- [ ] smoke-all と CI の E2E で確かめる
- 2026-12-06: 199 は done (sparse の E2E が穴の位置まで確かめる)。この issue の残りは継続
