# 312 (test): 手元の `bin/linux-test e2e <profile>`・`container-samba.sh` が、CI の matrix にあるその profile の filter を使わない

起票日: 2026-12-19

## 概要

手元で 1 つの profile を回す `bin/e2e/container-samba.sh` (`bin/linux-test e2e <profile>` もこれを通る) は、`SMBEE_E2E_TEST_FILTER` を
渡さないと `SMBeeE2ETests` を回していた。CI の job `e2e-api` (`.github/workflows/e2e.yml`) は matrix の行の `test_filter` を
`bin/e2e/client-steps.sh` に渡すので、手元と CI で回すテストが profile ごとに食い違っていた。

## 詳細

- 2026-12-18 (issue 311 の作業) に `bin/linux-test e2e smb311-encrypted-required` を filter なしで回すと rc=1 になった。
  必須テストの一覧 `test/e2e/required-tests/smb311-encrypted-required.txt` は `SMB311EncryptedLargeIOE2ETests.testSMB311EncryptedLargeReadWrite`
  を名指しするが、`SMBeeE2ETests` の filter はそのクラスを選ばない。CI の filter (`SMB311EncryptedLargeIOE2ETests.testSMB311EncryptedLargeReadWrite`)
  を手で渡すと rc=0 だった
- docs/testing.md は「matrix のその profile の `test_filter` を `SMBEE_E2E_TEST_FILTER` に手で渡す」と案内していた。
  同じ値が e2e.yml と人の手の 2 か所に要る形で、渡し忘れると上の rc=1 になる
- `smb422-reparse` は Samba のイメージも違う (`samba_base_image: debian:13-slim`)。`bin/linux-test --help` は「smoke-all が渡す値が要る」と書いていた

## 対応方針 (実装済み)

matrix を唯一の正本にし、手元の起動がそこから読む。

- `bin/e2e/ci-profile-value <profile> <key>`: e2e.yml の job `e2e-api` の matrix (`include:` の block 形式の行) から、profile の行の値を出す。
  1 行で読めない値 (空・行末の `# comment`・`>-` / `|` のブロック) と、同じ profile の行が 2 つあるときは rc=1。行が無い rc=3、key が無い rc=4
- `container-samba.sh`: `SMBEE_E2E_TEST_FILTER`・`SAMBA_BASE_IMAGE` が未設定なら、その行の `test_filter`・`samba_base_image` を使う。
  行の無い profile (`smb302-signing-required` など) と、行に `samba_base_image` の無い profile は、今までどおり `SMBeeE2ETests`・`ubuntu:24.04`
  (CI の `${{ matrix.samba_base_image || 'ubuntu:24.04' }}` と同じ)。読めない行では Samba を起こす前に止まる
- `bin/e2e/smoke-all` も matrix から読む (ユーザー決定 2026-12-19「smoke-all も matrix から読む形に寄せて」)。シェルに残った値が marker に届かないよう、
  読んだ値を明示的に渡す。`smb311-signing-required` の filter だけは、行の fast smoke より広い `SMBeeE2ETests` の全体を意図して回すので smoke-all に残す。
  行の無い profile があれば、どの profile も回す前に止まる。今の e2e.yml では、3 つの profile の filter とイメージは前と同じ値になる
- Samba のイメージの「行に無いときは `ubuntu:24.04`」は e2e.yml の `${{ matrix.samba_base_image || 'ubuntu:24.04' }}` が持つ。`ci-profile-value` はこの式も読み、
  行に key が無いときはその値を出す (呼び出し側に `ubuntu:24.04` を写さない)

### 挙動が変わる profile

渡さないときの filter が `SMBeeE2ETests` から CI の値に変わる。`smb302-encrypted-required` は CI も `SMBeeE2ETests` なので変わらない。
`smb311-signing-required` は `SMBeeE2ETests` の全体から CI の `SMBeeE2ETests.testAuthenticatedFastSmoke` に狭まる
(3.1.1 署名での `SMBeeE2ETests` の全体は、今までどおり `smoke-all` と CI の `samba-compat.yml` が回す。広く回したいときは filter を渡す)。

## 関連ファイル

- `bin/e2e/ci-profile-value`・`bin/e2e/container-samba.sh`・`bin/linux-test`・`docs/testing.md`
- `bin/ci/test-e2e-launchers` (シナリオ `test_local_launcher_takes_the_filter_and_image_of_the_e2e_api_row` ほか 4 本)

## 進捗

- [x] 実装と launcher のテスト (test(e2e): 手元で 1 つの profile を回すとき、CI の e2e-api の行の test_filter と Samba のイメージを使う)
- [x] 届かない枝を外す (refactor(e2e): ci-profile-value の届かない枝 … と使われない E2E_WORKFLOW を外す)
- [x] 行末のコメントを断るケース (test(e2e): ci-profile-value が行末のコメントの付いた test_filter を断ることを確かめる)
- [x] smoke-all も matrix から読む (refactor(e2e): smoke-all も e2e-api の行から filter と Samba のイメージを読む)
- [x] smoke-all の反証レビューの対応 (fix(e2e): smoke-all は未コミットの e2e.yml を断り、marker に filter とイメージを書く。fallback の読み方を狭める)
- [x] 反証レビューの指摘の対応 (fix(e2e): ci-profile-value が e2e.yml を CI と同じに読むように直す。反証レビューの指摘)
- 検証: `bash bin/ci/test-e2e-launchers` 67 シナリオ通過 (awk・mawk)。`make lint` (TOOLCHAIN_DIR=CommandLineTools) rc=0。`shellcheck -x` 0 件
- 実装をわざと壊して、足したテストが落ちることを `mutate-verify` で確かめた (どれも想定のシナリオで落ちた):
  1. filter の解決を `SMBeeE2ETests` の定数に戻す → `test_local_launcher_takes_the_filter_and_image_of_the_e2e_api_row`
  2. イメージの解決を `ubuntu:24.04` の定数に戻す → 同上
  3. 読めない行の `bad = 1` を外す → `test_local_launcher_stops_on_a_row_it_cannot_read`
  4. launcher が読み取りの失敗を握り、行の無い profile と同じ値で続ける → 同上
  5. 行末のコメントの判定を外す → 同上 (「a test_filter with a trailing comment was read as a filter」)
  - `>-`・`|` の判定を外しても、テストは落ちなかった。ブロックの値の続きの行は key を持たず、3 の検査が先に止めるので、その判定は届かない枝として消した

## 反証レビュー (opus、2026-12-19) と対応

P1 なし。P2 が 1 件、P3 が 11 件 (値の読み違い 6・気づかない fallback 1・厳しすぎる判定 1・空の変数 1・範囲と docs 2)。

- P2 (対応): 前の行の key が次の行に漏れても、どのテストも落ちなかった (`delete row` を外しても緑。今の e2e.yml は `samba_base_image` を持つ行が最後なので見えない)。
  シナリオ `test_local_launcher_does_not_take_a_value_of_the_row_before` を足し、`delete row` を外すと落ちることを確かめた
- P3 (対応): 単引用符の値を引用符ごと出す / `exclude:` と `include:` の後の matrix の軸を行として読む / `null` を値として出す
  (CI は `|| 'ubuntu:24.04'` で ubuntu になる) / steps の中の 2 つ目の `include:` で読み取りが再開する / job の行のコメントで全 profile が rc=3
  (全行のテストが「read 0」で落ちるので気づける) / 読めない値の印が行をまたいで残り、1 行の行末コメントで全 profile が失敗する /
  空の `SAMBA_BASE_IMAGE=` が `container run ""` になる。どれも直し、シナリオ `test_ci_profile_value_reads_the_row_as_ci_does` で固めた
  (`include:` より浅い行で終える判定・2 つ目の `include:` を読まない判定・`null` の判定を外すと、それぞれ落ちる。浅い行の判定を外したときは、
  本物の e2e.yml の `env:` 以降を行として読むので、先に launcher のシナリオ (`test_local_launcher_absolute_config`) が落ちた)
- P3 (対応の形を変えた): 二重引用符の YAML のエスケープ (`"A\\|B"`) は解かない。解く代わりに、バックスラッシュを含む値は読まずに rc=1 にした
- P3 (docs で対応): `bin/linux-test e2e smb311-signing-required` が回すテストが `SMBeeE2ETests` の全体から fast smoke に狭まる。
  docs/testing.md の例の行に書いた。全体は `make smoke` と CI の `samba-compat.yml` が回す
- P3 (対応しない。前からある): `SAMBA_CONFIG=test/e2e/smb/smb311-encrypted-required.conf bin/e2e/container-samba.sh` (CLAUDE.md・docs の例) は
  `SMBEE_E2E_PROFILE` を渡さないので profile が smb302-encrypted-required のままで、smb302 の行と必須テストの一覧で 3.1.1 のサーバを回す。
  この変更の前から同じ食い違いがあり (filter が `SMBeeE2ETests`・一覧が smb302 のもの)、今回は filter も smb302 の行から取るようになっただけ。
  profile を config の名前から取るかは別に決める
- 反証できなかった観点: CRLF・key の順・行の最初の key が `profile`・e2e-cli の env の `test_filter`・flow 形式の行 (rc=1 で止まる)・
  `set -e` の下の失敗の伝わり方・`check-e2e-class-runners` (workflow の filter は変えていない)・偽の緑 (必須テストの一覧は profile で決まり、
  CI と同じ filter と `SKIP_EXTRA=0` で回る)

## 実機での確認

- `bin/linux-test e2e smb311-encrypted-required` を `SMBEE_E2E_TEST_FILTER`・`SAMBA_BASE_IMAGE` なしで回した (2026-12-19、ログは `tmp/linux-test/20261219-002916-e2e-smb311-encrypted-required.log`):
  filter に `SMB311EncryptedLargeIOE2ETests.testSMB311EncryptedLargeReadWrite` が選ばれ、必須テストの確認で `passed once`、rc=0。変更の前は同じコマンドが rc=1
- launcher のテストは awk を mawk 1.3.4 に差し替えても 64 シナリオ通過 (CI の Linux の awk に近い条件)

## smoke-all を matrix から読む変更の反証レビュー (opus、2026-12-19) と対応

P1 なし (smoke-all の外から、marker が保証する範囲を新しく狭められる経路は見つからなかった)。P2 が 1 件、P3 が 4 件。

- P2 (対応): smoke-all が作業ツリーの e2e.yml を読むので、コミットしていない編集で smb302 の filter を必須テストの名前だけに狭めても
  marker が書かれた (marker の本文に filter もイメージも無い)。変更の前も smoke-all 自身を編集すれば同じことができたが、CI の調整の作業中の
  編集が気づかれずにゲートへ漏れる経路が増えていた。Sources/SMBee と同じく、e2e.yml に未コミットの変更があれば回す前と marker を書く前に断る。
  marker の本文に `filters=`・`images=` を足した (pre-push は marker の有無だけを見るので、本文は記録)。シナリオ `test_smoke_all_refuses_an_uncommitted_e2e_yml`
- P3 (対応): job の fallback を、コメントの行 (`# was: ${{ matrix.samba_base_image || 'ubuntu:22.04' }}`)・空の値 (`|| ''`) からも取り、最後に当たったものを使っていた。
  コメントの行を外し、空の値は数えず、`${{ matrix.<key> || '<value>' }}` の形だけを読み、違う値が 2 つあれば rc=1 にした
- P3 (対応): `<key>` を正規表現としてそのまま awk に渡していた (`'samba_base_image|x'` が rc=0)。英字と `_` だけの名前に限る (それ以外は rc=2)
- P3 (対応): 別の job・コメントにある fallback を読まないことのテストが無かった。`test_ci_profile_value_reads_the_row_as_ci_does` の fixture に足した
  (コメントの判定を外すと落ちることは確かめた。別の job の fallback を読む形に壊す確認は回していない)
- P3 (対応しない): ゲートの profile に Swift のバージョン違いの行を足すと「行が 2 つ」で smoke-all が rc=1 で止まる。止まる側に倒れ、
  container-samba.sh も同じなので、行を足すときに読み方を決める
- 反証できなかった観点: 呼び出し元の環境変数と cwd (smoke-all は REPO_ROOT に cd し、値を行の中で渡す)・実行中の e2e.yml の編集 (値は最初に 1 回読む)・
  `set -e` の下の失敗 (bash 3.2 でも、読めなければどの container も起こさずに ERROR を出して止まる)・テストの空振り (どのシナリオも値を見分けている)

## CI と smoke の確認

- `bin/linux-test smoke` (smoke-all を Linux の client で、2026-12-19): rc=0。smb302 は matrix から読んだ `SMBeeE2ETests` で 31 本・必須 21 本 passed once、
  smb311-signing-required は smoke-all に残した `SMBeeE2ETests` で 31 本・必須 4 本、smb422-reparse は matrix の `SMBReparsePointE2ETests` と debian:13-slim で 2 本・必須 1 本。どれも前と同じテスト
- `bin/ci/verify-agent-push 92a9a3d` rc=0: Test https://github.com/jiikko/swift-smbee/actions/runs/50332340534 (3 回目で success)・
  E2E https://github.com/jiikko/swift-smbee/actions/runs/50332340494 ・Performance https://github.com/jiikko/swift-smbee/actions/runs/50332340452 ・
  Issues https://github.com/jiikko/swift-smbee/actions/runs/50332340545 。Test の job `build-test` は 1 回目と 2 回目が、GitHub の macOS arm64 の runner が
  割り当てられず 15 分で取り消された (注記「The job was not acquired by Runner of type hosted even after multiple attempts」)。コードとは関係が無い

## 残したもの

- `SAMBA_CONFIG` だけを渡す `container-samba.sh` の例 (CLAUDE.md・docs) は profile が smb302-encrypted-required のままになる (前からある食い違い。上の反証レビューの節)。
  profile を config の名前から取るかは、この issue の範囲の外として残す
