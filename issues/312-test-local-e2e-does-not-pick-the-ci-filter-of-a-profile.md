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
- `bin/e2e/smoke-all` は profile ごとの値を自分で渡すので変わらない (push 前ゲートの marker の中身も変わらない)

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
- [x] 反証レビューの指摘の対応 (fix(e2e): ci-profile-value が e2e.yml を CI と同じに読むように直す。反証レビューの指摘)
- 検証: `bash bin/ci/test-e2e-launchers` 64 シナリオ通過。`make lint` (TOOLCHAIN_DIR=CommandLineTools) rc=0。`shellcheck -x` 0 件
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
