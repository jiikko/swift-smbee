# 130 design: CLI 専用の型がライブラリの public API に入っている

起票日: 2026-12-04

## 概要

SMBCLIOutput / SMBCLIExitCode などを smbcli target へ移すかを決める。

(本文は反証レビューの後に入れる。2026-12-04 の design 監査の発見)
