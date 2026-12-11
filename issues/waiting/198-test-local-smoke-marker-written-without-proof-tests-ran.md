# 198 (test): ローカルの smoke の marker が、テストが実行された証拠なしに書かれる

起票日: 2026-12-05

> **待っているもの** (2026-12-12 に waiting へ移した): container の E2E を macOS で回せる機械 (Xcode のある Mac) での `bin/e2e/smoke-all` の 1 回。
> この Mac は XCTest が無く、`container-samba.sh` の macOS の `swift test` を回せない。
> **それが来たとき分かること**: smoke-all の 3 つの profile で `test/e2e/required-tests/<profile>.txt` の名前が全部 passed になるか
> (ローカルは `SMBeeE2ETests` の全体を回すので、CI の scope に合わせた一覧が通る前提が成り立つか)。通れば done。
> 落ちたら、落ちた名前が macOS で skip するのか (一覧から外すか、profile の一覧を分けるか) を決める。

## 概要

`bin/e2e/smoke-all` は、3 つの profile で `bin/e2e/container-samba.sh` が終了コード 0 で終わると、push の前の関門 (`bin/hooks/pre-push`) が読む marker を書く。
`container-samba.sh` は `swift test --filter ...` の終了コードだけを見る。filter に当たるテストが 0 件でも、当たったテストが全部 XCTSkip でも、`swift test` は 0 で終わるので marker が書かれる。
CI の側は同じ穴を `bin/ci/require-xctest-passed` で塞いでいるが、ローカルの側には無い。

false-green 監査 (forge Minimum+。2026-12-05) の発見。分類は F2 (対象 0 件が合格)・F4 (走っていないのに緑)。
**発見に数えるかは調査の 3 体で割れた** (下の「既存の決定との関係」)。直すかはユーザーの判断が要る。

## 詳細

該当: `bin/e2e/container-samba.sh` (`swift test --filter "${SMBEE_E2E_TEST_FILTER}"` と、その後の追加の filter。4 本あり、profile ごとに走るのは最大 3 本)、`bin/e2e/smoke-all` (marker を書く所)、`bin/hooks/pre-push` (marker の有無だけを見る)

- `container-samba.sh` は `SMBEE_E2E_TEST_FILTER` を環境から受け取り、無ければ `SMBeeE2ETests` を使う
- `smoke-all` は 3 つ目の profile (`smb422-reparse`) にだけ `SMBEE_E2E_TEST_FILTER=SMBReparsePointE2ETests` を渡す。1 つ目と 2 つ目には渡さないので、呼んだシェルの環境の値がそのまま届く
- `SMBEE_E2E_SKIP_EXTRA_API_TESTS`・`SMBEE_E2E_SKIP_CLI_SMOKE` も同じ受け取り方 (`${VAR:-0}`) で、`smoke-all` が渡すのは 3 つ目の profile だけ
- marker には profile の名前が書かれるが、実行されたテストの数や名前は書かれない

### この検査が名指ししている退行

`Sources/SMBee` の wire の挙動の変更が、本物の Samba に対して壊れていること (CLAUDE.md「実装を変更したら smoke E2E を回す」)。pre-push は、その smoke が push する tree に対して通ったことを marker で確かめる。

### 発火条件

どれも、smoke は成功を表示し marker が書かれる。

1. シェルに `SMBEE_E2E_TEST_FILTER` が残っている (失敗の調査で 1 本に絞った後など)。1 つ目と 2 つ目の profile がその filter で走り、絞った分だけしか確かめない。書き損じた値なら 0 件。`SMBEE_E2E_SKIP_EXTRA_API_TESTS=1`・`SMBEE_E2E_SKIP_CLI_SMOKE=1` が残っていれば、追加の filter と CLI の smoke が 1 つ目と 2 つ目の profile でも飛ぶ
2. `SMBReparsePointE2ETests` を改名する・消す。3 つ目の profile は filter に当たるテストが 0 件になる (この profile は追加の filter と CLI の smoke も飛ばすので、確かめるものが probe だけになる)
3. 追加の filter のクラス (`SMBOperationalCoverageE2ETests` など) を改名する。その段が 0 件になる
4. テストの側の前提 (profile の名前・環境変数) がずれて、当たったテストが全部 XCTSkip になる。
   この形は今も意図して起きている: `SMBUnicodePathE2ETests` は profile が `smb302-encrypted-required` でなければ XCTSkip するので、2 つ目の profile では毎回全部 skip になる

### その退行を当てたら red になるか

未確認。スクリプトを読んだ結果で、filter を外した状態で smoke を回してはいない (この Mac では container の smoke を回せない)。`swift test` が 0 件・全部 skip で 0 を返すことは、
[done/087](../done/087-refactor-e2e-launcher-runtime-difference.md) と `bin/ci/require-xctest-passed` の冒頭のコメントに記録がある。

## 既存の決定との関係

- [done/076](../done/076-refactor-e2e-sentinel-constants-single-source.md) は「filter / skip の指定で fixture の検証なしに launcher が成功する」を、E2E のハーネスの既にある性質として記録し、その変更では扱わなかった
- [done/087](../done/087-refactor-e2e-launcher-runtime-difference.md) は、Apple container の側 (`container-samba.sh`) の成功を「CI の関門ではなく別の証跡」と決め、`require-xctest-passed` を CI にだけ入れた。
  `require-xctest-passed` は Linux の XCTest の行の形だけを読む (macOS は `-[Module.Class method]` の形)
- [183](../done/183-test-operation-deadline-e2e-class-never-runs.md) の対応方針 2 も「`container-samba.sh` には付けられない」と書いている

入った順 (`git log --diff-filter=A`): `bin/hooks/pre-push` と `smoke-all` の marker の関門は 2026-07-11 (issue 048)、[done/079](../done/079-chore-smoke-marker-audit-trail.md) は 2026-08-01、087 の完了と `require-xctest-passed` は 2026-09-25。
marker の関門は 087 より前からあった。087 の本文は marker にも pre-push にも触れていない。

調査の 1 体は、076・087 の決定に当たるとして発見から外した。2 体は、087 が決めたのは「CI に載せない」ことまでで、marker が push の関門として読まれる点は扱っていない、として発見に数えた。
087 は関門がある状態で「別の証跡」と書いたので、関門のことを承知の上で決めた、とも読める。どちらの読みかは本文からは決まらない。起票は後者の読みに立ち、決定を変える提案として扱う。

## 対応方針 (ユーザー判断)

1. 直す: profile ごとに、名指しのテスト 1 件が「通った 1 回・skip 0 回」でなければ `container-samba.sh` を落とす
   - 判定の実装を 2 つにしない。`require-xctest-passed` に macOS の行の形も読ませ、`bin/ci/test-e2e-launchers` に macOS の形の fixture を足す
   - 名指しするテストの名前は、CI の matrix (`required_test`) と別々に持たない。183 の作業と合わせて、出典を 1 か所にする
   - `smoke-all` は 1 つ目と 2 つ目の profile でも、filter と 2 つの SKIP の変数を自分で渡す (呼んだシェルの値を受け取らない)
   - 追加の filter ごとに「通った」を要求するなら、profile で意図して skip するもの (`SMBUnicodePathE2ETests` は smb302 だけ) は、その profile の要求から外す
   - 失うもの: `SMBEE_E2E_TEST_FILTER` で絞った `container-samba.sh` の単独の実行が、名指しのテストを含まない filter では落ちるようになる (単独の実行では確認を飛ばす口が要る)
2. 直さない: 076・087 の決定のまま。marker が言うのは「smoke のスクリプトが 0 で終わった」までだと、`bin/hooks/pre-push` か CLAUDE.md に書く

## テスト

- `bin/ci/test-e2e-launchers` に、0 件の出力・全部 skip の出力で `container-samba.sh` の判定が落ちる scenario を足す (fake の `swift` で macOS の形の行を出す)

production は変えない。

## 関連ファイル

- `bin/e2e/container-samba.sh`・`bin/e2e/smoke-all`・`bin/hooks/pre-push`
- `bin/ci/require-xctest-passed`・`bin/ci/test-e2e-launchers`

## 進捗

- 2026-12-05 (177 の rule-harvest から): 177 は、他の profile では skip する E2E (`testAllocatedRangesWorksOnAReadOnlyShare`) を e2e.yml の smb302 の `required_test` に足して、
  skip のまま緑になる穴を閉じた。「profile やサーバの対応で skip する E2E を足したら必須の一覧に入れる」を docs/testing.md の規範にする案は、この issue で名前の出典が動くので保留した。
  反証レビューの 1 体は、文で書くより機械で止める形を推した: 各 job のログの `Test Case '...' skipped` を全部拾い、profile ごとの「skip してよい一覧」に無いものがあれば落とす。
  2026-12-05 時点で E2E のテストは 42 本、e2e.yml と samba-compat.yml の `required_test` の和集合は 14 本 (レビュワーの数え。main は数え直していない)。
  CI で走るのに必須でなく、サーバの対応で skip しうるものに `testSparseFileZeroRangeAndAllocatedRanges` などがある。出典を 1 か所にするときに、この形も選択肢に入れる

- [x] 直すかを決める (ユーザー判断。下の「ユーザー決定」: 1)
- [x] profile ごとの「実行された」の判定 (2026-12-11)
  - 名指しのテストの一覧を `test/e2e/required-tests/<profile>.txt` (smoke-all の 3 つの profile) と `supplemental.txt` (追加の filter を回す run が通すもの。issue 183) に移し、
    e2e.yml の step と `container-samba.sh` の両方がそこを読む (出典を 1 か所にした)。e2e.yml の他の profile は今までどおり matrix の `required_test`。両方を書いた profile は step が落とす
  - `require-xctest-passed` は macOS の行 (`-[Module.Class method]`) も読み、複数の名前と `--from <list>` を受ける。名前の無い list は失敗
  - `container-samba.sh` は各 `swift test` の出力を run ごとのログ (`mktemp -d`。EXIT で消す) に `tee -a` で取り込み、CLI の smoke の前に一覧を確かめる。
    一覧の無い profile を単独で回したときは WARNING を出して profile の一覧を確かめない (smoke-all は一覧の無い profile では始めない)。単独の実行で飛ばす口は `SMBEE_E2E_SKIP_REQUIRED_TESTS=1`
- [x] smoke-all が filter と SKIP の変数を自分で渡す (2026-12-11): 3 つの profile とも `SMBEE_E2E_TEST_FILTER`・2 つの SKIP・`SMBEE_E2E_SKIP_REQUIRED_TESTS=0`・`SAMBA_BASE_IMAGE` を渡す。
  marker の `profiles=` は同じ配列から書く
- テスト: `bin/ci/test-e2e-launchers` に 12 本 (24 → 36)。偽の `swift` が最初の `swift test` で決めた行を出す。smoke-all は scratch の git repo と、渡された値を記録する偽の `container-samba.sh` で見る。
  変異 5 本で赤: 一覧の確認を外す / macOS の形を読まない / supplemental を足さない / smoke-all の 2 つ目の profile の filter を渡さない / 一覧の無い profile で始める
- 未確認: この Mac では container の smoke を回せないので、実際の `container-samba.sh` の run で一覧が全部 passed になるかは見ていない (memory の make-smoke-unavailable)。
  CI の e2e.yml の 3 つの profile は、一覧の中身を前の matrix と同じにしたので、push の後の E2E の run で確かめる
  - 一覧は CI の scope (smb311-signing-required は `testAuthenticatedFastSmoke` だけの filter) に合わせてある。ローカルは `SMBeeE2ETests` の全体を回すので、同じ一覧が通る前提
- 反証レビュー (opus。2026-12-11): 名指しのテストが通らずに marker・CI の緑を得る手順と、正しい run を赤にする手順は見つからなかった
  (main の filter と追加の filter は重ならず、同じテストが 2 回 passed になる経路は無い・pipefail と tee・trap の順・一覧が空のときの rc を確かめた)。採った指摘:
  - `require-xctest-passed` が名前を ERE に埋めるのに `*.*` しか見ていなかった (`A.x|B.y` が macOS で B.y の行に当たる)。識別子の文字だけを受けるようにし、テストを足した
  - smoke-all の「container-samba.sh が読む変数を全部渡す」の注記が強すぎた (host・port・認証・テストが読む変数は渡していない。どれも run を落とす向きにしか働かない)。注記を直した
  - fake の `swift` が常に 0 で、`swift test` の失敗で止まることを見るテストが無かった。`FAKE_SWIFT_TEST_STATUS` を足し、pipefail を外す変異で赤を確かめた
  - `SMBEE_E2E_KEEP_CONTAINER=1` でも XCTest のログを消していた。残すようにした
  - 記録のみ: macOS の `swift test` が実際にこの形 (`-[SMBeeTests.X y]' passed (`) で出すかは未実測 (この Mac で E2E を回せない)。Swift Testing の `@Test` は一覧に書けない (今の一覧は全部 XCTest)

## ユーザー決定 (2026-12-06): 1 (直す)

対応方針 1 のとおりに直す。opus の反証レビュー (2026-12-06) が挙げた実装の条件:
- 単独の実行で確認を飛ばす口を環境変数にするなら、呼んだシェルから `smoke-all` に漏れる。`smoke-all` はその変数も明示的に切る
- `container-samba.sh` は `SMBEE_DEBUG=1 swift test` の出力を run ごとのファイルに残していないので、行を数える前に取り込みを足す
- 名指しの 1 件が通っても、filter の他のテストが全部 skip したことは検出しない (この方針の射程の外。必要なら別に書く)
- `require-xctest-passed` は Linux の行の形だけを読む (冒頭のコメント)。macOS の形を読ませるときは `bin/ci/test-e2e-launchers` に fixture を足す

- 2026-12-11: 183 は done (Deadline の E2E を CI の runner に足し、`bin/ci/check-e2e-class-runners` を置いた)。`container-samba.sh` については 183 の記述のまま
- 2026-12-12 (issue-sync): 行 96 の「push の後の E2E の run で確かめる」は済んだ。198 の変更 (a873125) を含む 588e753 の E2E の run (actions/runs/48806758636) で、e2e.yml の全 profile の job が success。
  残りは、この Mac で確かめられない 2 点 (ローカルの `container-samba.sh` の run で一覧が全部 passed になるか・macOS の `swift test` の出力の形) だけ。どちらも container の E2E を回せる機械で 1 回回せば確かめられる
- 2026-12-12: 残りの 2 点のうち「macOS の `swift test` の出力の形」は確かめた。CI の Test の run (actions/runs/48834350766、job `macos-15 / .swift-version`、Apple Swift 6.4) の log は
  `Test Case '-[SMBeeTests.AESCCMBackendTests testCMACLastBlockCorrectionProducesCBCMAC]' passed (0.001 seconds).` の形で、skip は `' skipped (`。
  その log から GitHub の前置き (job・step・時刻) を外したものに `bin/ci/require-xctest-passed` を当て、passed の名前は rc 0、skip の名前は rc 1 (`passed=0 skipped=1`)、
  無い名前は rc 1 (`passed=0 skipped=0`) を確かめた。`bin/ci/test-e2e-launchers` の macOS の fixture と同じ形
  - 残り 1 点 (ローカルの `container-samba.sh` の run で一覧が全部 passed になるか) は、この Mac では回せないので waiting へ移した (冒頭の「待っているもの」)
