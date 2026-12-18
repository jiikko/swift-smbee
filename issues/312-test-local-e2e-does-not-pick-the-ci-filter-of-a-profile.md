# 312 (test): 手元の `bin/linux-test e2e <profile>`・`container-samba.sh` が、CI の matrix にあるその profile の filter を使わない

起票日: 2026-12-19

## 概要

手元で profile を指定して E2E を回すと、`SMBEE_E2E_TEST_FILTER` を渡さない限り `SMBeeE2ETests` が走り、CI の job `e2e-api` がその profile で回すテストと食い違う。本文は後で書く。
