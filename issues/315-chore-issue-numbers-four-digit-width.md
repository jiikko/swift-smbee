# 315 (chore): 新しい issue の番号を 4 桁で採れるようにする (検査と README の 3 桁の前提を外す)

起票日: 2026-12-22

## 概要

dotfiles の `scripts/issue_next_number.sh` と共通の issue 規約は新しい番号を最低 4 桁で出すが、この repo の `bin/ci/test-issue-conventions` と
`issues/README.md` は 3 桁ちょうどを前提にしていて、4 桁の番号を命名違反として落とす。本文は後で書く。
