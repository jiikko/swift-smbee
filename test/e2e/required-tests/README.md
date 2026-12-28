# E2E の「実行された」を確かめるテストの一覧

`swift test` は filter に当たるテストが 0 件でも、全部 XCTSkip でも 0 で終わる (issue 087)。ここに書いたテストは、
`bin/ci/require-xctest-passed` で「1 回 passed・skip 0 回」を確かめる。読むのは `bin/e2e/client-steps.sh` で、CI の job `e2e-api`
(`.github/workflows/e2e.yml`)・`samba-compat` (`.github/workflows/samba-compat.yml`) とローカルの `bin/e2e/container-samba.sh`
(`bin/e2e/smoke-all` の marker の前提。issue 198) がそれを回す。一覧はここだけに置く。`e2e.yml` の matrix の profile は全部ここに一覧を持つ
(無いと job が落ちる。`bin/ci/test-e2e-launchers` も確かめる)。

- `<profile>.txt`: その profile の run が必ず通すテスト。1 行に 1 つ (`Class.testMethod`)。`#` で始まる行と空行は読まない
- `compat/*.txt`: `samba-compat.yml` の matrix が `required_list` で選ぶ一覧。samba-compat はどの profile でも `SMBeeE2ETests` の全体を回すので、
  e2e-api の filter に合わせた `<profile>.txt` (別の class のテストを名指しする) は使えない。`SMBEE_E2E_REQUIRED_TESTS_LIST` で渡す
- `supplemental.txt`: 追加の filter (`SMBOperationalCoverageE2ETests` など) を回す run が、profile によらず必ず通すテスト

profile やサーバの対応で skip しうる E2E を足したら、それが通る profile の一覧に入れる (入れないと、その profile でも skip のまま緑になる)。
一覧を変えたら、push の前に `bin/ci/test-e2e-launchers` を回す (container は要らない。`make test`・`make lint` には入っていない)。
