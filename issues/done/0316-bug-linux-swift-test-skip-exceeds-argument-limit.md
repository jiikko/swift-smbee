# 0316 (bug): Linux の swift test --skip が渡すテスト名の 1 引数が 128 KiB を超え、テストが走らない

起票日: 2026-12-22

## 概要

Linux で `swift test --skip SMBeeE2ETests` を打つと、SwiftPM が残りの全テストの名前を 1 つの引数にまとめて xctest に渡し、その長さが Linux の 1 引数の上限 (MAX_ARG_STRLEN = 131072) を超えると `posix_spawn error: Argument list too long` で 1 本も走らずに落ちる。

## 詳細

- 2026-12-22、issue 310 のテストを 3 本足した木で `bin/linux-test unit` (引数なし = `--skip SMBeeE2ETests`) が、build の後に
  `error: posix_spawn error: Argument list too long (7)` で落ちた。xctest に渡した 2 つ目の引数 (`SMBeeTests.<Class>/<test>,…`) は 131,348 バイトで、
  Linux の 1 引数の上限 131,072 を超えていた。テストを足す前の木 (1418 本) は通っていたので、上限の直前に居た。
- CI の Linux の 3 job (`test.yml` の `linux-asan`・`linux-build-test`・`code-coverage` (`scripts/check-code-coverage.sh`)) も同じ `swift test --skip SMBeeE2ETests` を打つので、テストを足した push で同じように落ちる。
  macOS には 1 引数の上限が無い (全体の上限 1 MiB) ので、`make test`・`bin/ci/macos-unit-tests`・`macos-tsan` は対象外。

## 対応方針

Linux では `--skip` を付けずに全部を回す。E2E のテストはどれも冒頭で `requireE2E` 系 (`Tests/SMBeeTests/SMBE2ETarget.swift` の `requireE2E`) を呼び、
`SMBEE_E2E=1` が無ければサーバに触れずに `XCTSkip` する。`SMBeeE2ETests` の 31 本も全部そうなっていることを数えた (2026-12-22)。
他の E2E のクラス (`SMB311EncryptedLargeIOE2ETests` など) は、もともと `--skip` の対象外でこの skip に頼っていた。CI の `docker run` と `bin/linux-test unit` の
コンテナは、`SMBEE_E2E` を渡さない (環境は明示した変数だけ)。

`--skip` を外すと、E2E のテストがサーバの無い所で走るのを防いでいたものが無くなる。その役は `requireE2E` が担う。`requireE2E` を呼ばない E2E のテストが入ると、
サーバへの接続を試みて落ちる (緑のまま見逃すことはない)。

却下した案:
- テストの名前を短くする: 上限の手前に戻るだけで、テストを足すたびに同じ所へ戻る。
- `--filter` で E2E 以外を選ぶ: SwiftPM は `--filter` でも選んだテストを 1 つの引数に並べて渡すと見て採らなかった (未実測。全部を選ぶ filter で試していない)。

## 進捗

- [x] Linux の 3 job と `bin/linux-test unit` (引数なし) から `--skip SMBeeE2ETests` を外し、理由を各所に書いた。docs/testing.md の `bin/linux-test unit` の行と、`bin/linux-test` の usage (`--skip` を渡すと同じ上限に当たる) も直した。
  commit「ci: Linux の swift test から --skip を外す (issue 316)」
- [x] `bin/linux-test unit`: 1452 本、skip 65 本 (外す前の 34 本 + `SMBeeE2ETests` の 31 本)、failure 0 (2026-12-22)。外す前の形は同じ木で `posix_spawn` により 1 本も走らなかった。
- [x] 反証レビュー (opus、2026-12-22): P1 1 件 = 最初の直しが `code-coverage` の `scripts/check-code-coverage.sh` を外し漏らしていた (`.github` と `bin` だけを grep していた)。
  直した後に repo 全体を `git grep -e '--skip SMBeeE2ETests'` で数え直し、残りはどれも macOS の job (`macos15-probe.yml`・`test.yml` の build-test の keepalive の段と tsan・`Makefile`・`bin/ci/macos-unit-tests`)。
  `bin/e2e`・`e2e.yml` などは `--filter` で数十本を選ぶだけ。件数で判定する検査 (`bin/linux-test` の集計・`test-registration-coverage`・`check-e2e-class-runners`) は誤らないことも見てもらった。
- 残る制約: macOS (`make test`・`bin/ci/macos-unit-tests`) も一覧を 1 つの引数で渡す。macOS には 1 引数の上限が無く、上限は引数と環境を合わせた 1 MiB なので、テストが今の約 8 倍に増えるまでは当たらない (概算。未実測)。
- [x] push の後、CI の `linux-asan`・`linux-build-test`・`code-coverage` が全部を回して緑になることを確かめる (2026-12-22)。
  b3e8363 (aa3e006 を含む) の Test の run 50985695833 で、3 job とも success。どの job も `--skip` を渡さずに `Executed 1452 tests, with 65 tests skipped and 0 failures`、
  `SMBeeE2ETests` の 31 本は全部 skipped、`posix_spawn` / `Argument list too long` は 0 件 (job の log で数えた)。
  run 全体の conclusion は cancelled (build-test は runner を取れず・後の push で取り消し、analyzer-rules は issue 278 の自己テストの赤で、どちらもこの変更とは別)。
