# 183 test: E2E の SMBeeOperationDeadlineE2ETests がどの runner の filter にも当たらず、一度も実行されていない

起票日: 2026-12-05

## 概要

CI と `bin/e2e/container-samba.sh` の `--filter` のどれもこのクラス名に一致しない。

(本文は反証レビューの後に入れる。2026-12-05 の dead-code 監査の発見)
