# E2E の「実行された」を確かめるテストの一覧

`swift test` は filter に当たるテストが 0 件でも、全部 XCTSkip でも 0 で終わる (issue 087)。ここに書いたテストは、
`bin/ci/require-xctest-passed` で「1 回 passed・skip 0 回」を確かめる。読むのは CI (`.github/workflows/e2e.yml`) と
ローカルの `bin/e2e/container-samba.sh` (`bin/e2e/smoke-all` の marker の前提。issue 198) の 2 つで、一覧はここだけに置く。

- `<profile>.txt`: その profile の run が必ず通すテスト。1 行に 1 つ (`Class.testMethod`)。`#` で始まる行と空行は読まない
- `supplemental.txt`: 追加の filter (`SMBOperationalCoverageE2ETests` など) を回す run が、profile によらず必ず通すテスト

profile やサーバの対応で skip しうる E2E を足したら、それが通る profile の一覧に入れる (入れないと、その profile でも skip のまま緑になる)。
