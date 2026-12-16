# 256 (test): macos-tsan で testNWConnectionTransportConnectCancellationDoesNotCrash が 5 秒の待ちを超えて落ちた

起票日: 2026-12-09

## 概要

3a89d23 の Test の run (https://github.com/jiikko/swift-smbee/actions/runs/48246502575) の job `macos-tsan` で、`NWConnectionTransportLoopbackTests.testNWConnectionTransportConnectCancellationDoesNotCrash` が `expected CancellationError, got test await 'cancel NWConnectionTransport connect' timed out after 5.0s` で落ちた (8.9 秒)。この run の差分は docs と CI の設定だけで、`NWConnectionTransport` とこのテストは触っていない。本文は反証レビューの後に書く。

## 詳細

- 失敗の行: `NWConnectionTransportTests.swift` の `testNWConnectionTransportConnectCancellationDoesNotCrash` (`192.0.2.1:445` への connect を `Task` で始め、すぐ `task.cancel()`、`awaitWithTimeout` で 5 秒待つ)。`.timeLimit` の見張りではなく、テストの中の 5 秒の待ちが切れた
- 直近 30 本の Test の run (`gh run list --workflow Test --limit 30`、2026-12-09) の失敗は 4 本。どの test で落ちたかは 3a89d23 の 1 本しか読んでいない
- 同じ run の他の job (macOS の build-test・Linux) では、このテストは通った

- このテストはすぐ `task.cancel()` を呼ぶので、たいていは task が始まる前に取り消され、`connect` の先頭の `Task.checkCancellation()` で投げて接続を作らない。下の窓に入るのは task が先頭の検査を越えた後に取り消しが届いたときだけで、緑の run は取り消しの経路をほとんど通っていない
- テストは 8.9 秒かかった (待ちは 5 秒)。差の約 3.9 秒は説明できていない

## 仮説 (未確認)

`NWConnectionTransport.connect` (`Sources/SMBee/NWConnectionTransport.swift`) の先頭の `Task.checkCancellation()` から `withTaskCancellationHandler` に入るまでに取り消しが届くと、`onCancel` が本体より先に同期で走り、`connection.cancel()` が `stateUpdateHandler` を付けて `connection.start(queue:)` を呼ぶより前になる (本体の途中に届けば、`onCancel` は別の thread で本体と並んで走る)。start の前に cancel された接続が `.cancelled` を知らせなければ、continuation が resume されず待ちが残る。

[013](../013-linux-ci-intermittent-hang.md) が同じ競合を調べ、production の候補を `NWConnectionTransport.connect` だけと書いている。013 は macOS 27.0.1 で cancel → handler を付ける → start の順を 1 回測り、`.cancelled` が届いた。job `macos-tsan` の runner は `macos-26` (`.github/workflows/test.yml`) で、そこでは測っていない。残る問いは 2 つで、どちらかは分かっていない: macOS 26 で `.cancelled` が届かない (待ちが残る) か、TSan の下で `.cancelled` が遅れて届いた (5 秒を超えた後に届いた) か。

## 対応方針

1. 先に観測する: 失敗した 4 本の run の log を読み、同じテストかを数える (`gh run view <id> --log-failed`)
2. 窓を作るテストを書いて確かめる: `connectionFactory` を差し替え、factory の中で task を取り消す (factory は `connectionSlot.install` の前に呼ばれる。そこで取り消すと、上の窓に入る)。macOS 26 で待ちが残るかを見る (Network.framework なので macOS だけ)
3. 残るなら、取り消しの印を `withTaskCancellationHandler` より前に作り (`NWContinuationResumer` は continuation の本体の中で作るので、今の位置では `onCancel` から届かない)、handler を付けた後・start の前に印を見て、取り消し済みなら start を呼ばずに resume する。取り消しを OS が無視した接続に start を呼ぶと、サーバへの接続の試みが残る
4. wire は変わらないが transport の変更なので、直したら `make test` と container の E2E を回す

## 反証レビュー (2026-12-09、opus の read-only サブエージェント 1 体)

反映した: 013 の実測を引いていなかった (P1)、窓の始まりと方針 2・3 の書き方 (P2)、テストが取り消しの経路をほとんど通らないこと・8.9 秒の説明 (P3)。崩せなかった主張: このテストを扱う issue は他に無い (148 は `stateUpdateHandler` の `.waiting` の扱いで別の問題)。

- 148 (2026-12-10) が `NWConnectionTransport.connect` を変えた: `.cancelled` は continuation へ失敗として渡し、`await` の後で `Task.checkCancellation()` してから変換する。先頭の `checkCancellation` から `withTaskCancellationHandler` までの窓と、start の前の cancel の扱いは変えていない (この issue の仮説はそのまま)

## 進捗

- [x] 方針 1 (2026-12-16): 直近 60 本の Test の run のうち失敗した 15 本 (12-09〜12-14) の `--log-failed` を全部取り、このテストの失敗と `timed out after 5.0s` を探した。0 件 (起票の 3a89d23 の 1 本だけ)。15 本の失敗は analyzer の unused_import / unused_declaration・Linux の build・ほかのテストの flaky だった
- [x] 方針 2・3 をまとめた (再現を待たず、OS が start の前の cancel に `.cancelled` を知らせるかに依らない直し方にした): `NWConnectStartGate` (`NWConnectionTransport.swift`) が start と `onCancel` の cancel を 1 つの lock で順序付ける。cancel が先なら start を呼ばずに `NWConnectionCancelled` で resume し、`CancellationError` になる。後なら今までどおり start 済みの接続の cancel
- [x] テスト `NWConnectionTransportErrorContractTests.testAConnectCancelledBeforeItStartsTheConnectionThrowsWithoutStartingIt`: factory の中で task を取り消して `onCancel` を本体より先に走らせる。fake は start の前の cancel に何も知らせない (仮説の macOS 26 の振る舞い) ので、直す前の形では start が呼ばれ、待ちが 3 秒の上限で切れる見込み
- 未確認: このテストは Network.framework なので macOS でしか走らず、この Mac には XCTest が無い。直す前の形で赤になるかの変異は CI で見ていない。macOS 26 の runner で `.cancelled` が届くかも測っていない
- 敵対的レビュー (opus 1 体、2026-12-16): 新しいテストは直す前の形で 3 秒の上限で赤になる (読み合わせ)、gate の lock で deadlock しない、resume は 1 回、と崩せなかった。記録: `close()` は gate を通らずに cancel するので、`install` と start の間の close は今も cancel の後に start する (前から同じ窓。gate の注記に書いた)。この修正は 8.9 秒の失敗のもう 1 つの仮説 (start の後の cancel で `.cancelled` が TSan の下で遅れる) には効かない。どちらが原因だったかは分かっていない

## 検証 (2026-12-17)

- 手元: Linux の container の unit 全体 (1335 本・0 failures) と、Apple container の Samba 4.19 (smb311-signing-required) に当てた `SMBeeE2ETests` (29 本・0 failures)。新しいテストは、直す前の形に戻す変異で赤になることを Linux で確かめた (256 のテストは macOS だけなので CI で通ったことだけを確かめた)
- CI: f97bb5a の Test の run (49839263237) は macos-15 で 1359 本・0 failures (所要の上限の検査だけが赤で、beaa9db で直した)、E2E・Performance・Issues は success。beaa9db の run は (49848684769 ほか) で Test・E2E・Performance・Issues が success (Test は runner が割り当てられず 15 分で cancelled になった job を 2 回再実行した)。Performance の regression gate は PASS で、read_stream・write_stream の throughput と CPU はどれも within noise
