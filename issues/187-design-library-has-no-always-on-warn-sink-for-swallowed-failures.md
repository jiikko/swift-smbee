# 187 design: ライブラリに常に出る warn の出口が無く、握り潰した失敗が SMBEE_PERF / SMBEE_DEBUG のときしか見えない

起票日: 2026-12-05

## 概要

`bestEffortClose` などの best-effort の失敗は、診断の環境変数を立てたときだけ出る。

(本文は反証レビューの後に入れる。2026-12-05 の error-handling 監査の発見)
