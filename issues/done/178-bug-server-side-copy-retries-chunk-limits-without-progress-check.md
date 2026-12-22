# 178 bug: server-side copy が上限つきの INVALID_PARAMETER に進捗の確認なしで再試行を続ける

起票日: 2026-12-05
関連: [124](124-bug-one-shot-api-has-no-request-timeout.md), [128](128-api-operation-timeout-missing-on-smbclient-upload-copy-delete.md), [181](181-chore-broken-code-audit-low-findings-and-rejections.md)

## 概要

broken-code 監査 (2026-12-05。forge Minimum+) の発見 (architecture-reviewer が挙げ、swift-language-expert がコードで確かめた。重要度は medium)。
`SMBSession.copyFileServerSide` (`Sources/SMBee/SMBSession+Operations.swift`) の loop は

```swift
while offset < size {
    let chunks = try makeCopyChunks(offset: offset, remaining: size - offset, limits: limits)
    do {
        let written = try await writeCopyChunks(…)
        guard written > 0 else { throw … "SMB copychunk made no progress" }
        offset = …
    } catch let limitError as SMBCopyChunkLimitError {
        limits = limitError.limits
    }
}
```

の形で、`writeCopyChunks` は応答が `STATUS_INVALID_PARAMETER` のとき、応答の中の上限 (`SMB2CopyChunkLimits.decode`) を載せた
`SMBCopyChunkLimitError` を投げる。catch は上限を差し替えて loop を続けるだけで、**新しい上限が前と同じか・chunk が縮んだか・何回目か** を見ない。
成功の経路には `written > 0` の守りがあり、上限の経路だけ進捗の確認が無い。

## 発火条件

- サーバが、上限に収まる要求に対しても上限つきの `INVALID_PARAMETER` を返し続ける (上限以外の理由の `INVALID_PARAMETER` に同じ形の出力を付ける実装・
  壊れたサーバ・悪意のあるサーバ)。そういう実サーバがあるかは未確認
- `offset` が進まないまま IOCTL を送り続ける。期限の無い入口 (`SMBClient.copy`・`SMBee.copy`・`SMBClientSession.copy`。128) では、止めるのは Task の取り消しだけになる。
  `smbcli cp` は `transport.withOperationDeadline` を通るので `--operation-timeout` を付ければ止まり、`copyDirectory` の中の 1 ファイルは `perFileTimeout` で止まる。
  request ごとの timeout は応答が返る限り当たらない
- 実行では再現していない (コードを読んで導いた)

## 対応方針

- 上限の経路にも進捗の確認を置く: 新しい上限で作った chunks が前と同じ (合計の長さも個数も縮まない) なら error で止める。上限の再試行の回数にも上限を置く (1〜2 回)
- client-side の copy へ落とす案は、既に `offset` まで書いた宛先からの再開の意味 (0 から書き直すか) を確かめてからにする。最小の修正は error で止める方
- 推測で防御を足す前に、Samba で上限を超える chunk を送ったときの応答を wire trace で 1 回採り、上限の出力の形を確かめる

## テスト

- unit: 同じ上限を返し続ける台本 (上限の経路を 1 回だけ通す既存の `SMBSessionCopyTests.testSessionCopyFileRetriesCopyChunkWithServerLimits` を元に足す)。修正の前は終わらないので、待ちに上限を置き、取り消しではなく意図した error で終わること・IOCTL の送信回数が上限以下であることを assert する
  (`CancellationError` で緑にならないようにする)
- 進捗の確認を外す変異で赤 (時間切れは赤ではなく判定不能として扱う)
- wire の呼び方に触るので `make test` → `bin/e2e/container-samba.sh` (`cp` の smoke)

## 進捗

- [x] 修正とテスト
- [x] push と verify-agent-push (a420120 で rc=0。Test・E2E・Performance)

## 結果 (2026-12-05)

commit `fix: server-side copy は上限の応答で進めなくなったら止める (issue 178)`:
- `copyFileServerSide` は、最後の進捗からの上限の応答の回数 (`limitResponsesWithoutProgress`) を数える。COPYCHUNK が 1 バイト以上進んだら 0 に戻す
- 上限の応答を受けたら、新しい上限で作り直した chunks が直前の要求と同じとき、または回数が `SMB2CopyChunk.limitRetriesWithoutProgress` (2) を超えたときに
  `invalidValue("SMB copychunk server limits did not let the copy make progress")` で止める。進捗の無い上限の応答は最大 3 回 (3 回目で止まる)。
  1 回目は初期値の上限より小さいサーバに初めて当たったとき、2 回目は上限をもう 1 度下げるサーバの分
- 止まった後は、`copyFile` の catch が元と宛先を `bestEffortClose` で閉じる (client-side の copy へは落ちない。宛先に途中まで書いたものが残るのは、既存の「made no progress」と同じ扱い)
- client-side の copy へ落とす案は採らなかった (対応方針どおり。宛先の途中からの再開の意味を決めていない)

テスト (`SMBSessionCopyTests`):
- `testSessionCopyFileStopsWhenCopyChunkLimitsDoNotLetItProgress`: 「同じ上限を返す」(1 回で止まる) と「上限を毎回下げる」(3 回で止まる) の 2 つの台本。意図した error で終わること・COPYCHUNK の送信が上限の応答の数と同じこと・閉じた FileId が元と宛先の 1 回ずつであることを見る。
  台本は `InMemoryTransport(mode: .eofWhenDrained)` で、使い切ったら待たずに失敗するので、退行しても hang しない (止まらない copy は次の IOCTL で CLOSE の応答を読み、別の error になる)
- `testSessionCopyFileCountsCopyChunkLimitResponsesOnlySinceTheLastProgress`: 上限の応答 → 成功を 3 回くり返す台本で copy が完走する (進捗の後に数え直すこと)。上限の応答は、断った要求より下の上限を返す形 (4 → 3 → 2) だけにした
- 変異 (mutate-verify): `retried != chunks` の比較を外すと red、回数の上限を外すと red、進捗の後に 0 に戻す行を消すと red、失敗の経路の内側の catch が宛先の代わりに元を閉じると red

wire trace は採っていない。Samba の上限 (256 chunk / 1MiB / 16MiB) は SMBee が送る要求の初期値と同じかそれより大きいので、要求を変えずには上限の応答を起こせない。
仕様どおりのサーバの上限の応答は、MS-SMB2 3.3.5.15.6 の範囲では必ず要求を縮める (上限を超えた要求にしか返らない)。新しい守りが止めるのは、それを外れるサーバだけ。

反証レビュー (opus 1 周 + 直した差分の 2 周目):
- 壊せなかった: 仕様どおりのサーバでの誤った停止 (上限が固定なら上限の応答は 1 回で、作り直した要求は上限に収まる。部分的な進捗も offset を進めてから 0 に戻す)・止まらない形 (進捗の無い上限の応答は最大 3 回。2 つの上限を交互に返すサーバも 3 回目で止まる)・資源の後始末
- 採った (1 周目。commit `test: copychunk の上限の応答の回数は進捗が出たら数え直すことを固定する (issue 178)`):
  - P3: 進捗の後に回数を 0 に戻す行を消しても、どのテストも落ちなかった → 完走の台本を足した
  - P3: 失敗の経路で CLOSE が 2 回送られることを assert していなかった → 足した
- 採った (2 周目。commit `test: copychunk の失敗の経路は元と宛先の FileId を閉じ、上限は単調に下げる台本にする (issue 178)`):
  - P3: CLOSE を数でしか見ておらず、宛先を 2 回閉じて元を閉じない退行が緑のまま通る → FileId で照合した
  - P3: 完走の台本の 5 番目の応答が、新しい上限に収まる要求を断る仕様の外の形で、今の実装の寛容さを仕様として固めていた → 単調に下げる台本にした
  - 2 周目は正しさの面で壊せなかった (台本の経路・読む位置 152 / 168・ほかの退行 (0 に戻す位置の誤り・比べる相手の誤り・上限の 1 ずれ) は 2 本のテストの組で捕まる)
- 記録だけ:
  - P3: サーバが上限を (maxChunks=UInt32.max, maxChunkSize=1, maxTotal=UInt32.max) と答えると、`makeCopyChunks` が約 43 億件の配列を作る。前からある問題で、
    今回の catch は比べるために 1 回作るので CPU は約 2 倍になるが、メモリの最大量はほぼ変わらない。上限の値の妥当性の検査は別の話として扱う
  - P3 (未確認): Samba は COPYCHUNK の VFS が返す INVALID_PARAMETER 全般に上限を付けて返す、という記憶をレビュワーが挙げた (ソースは見ていない)。
    そうでも、作り直した要求が前と同じなら 1 往復で止まる (前は無限に繰り返していた) ので、変わるのは commit message の「上限の応答は必ず要求を縮める」の範囲 (仕様の範囲に限る) だけ
  - 進捗と上限の応答を交互に返すサーバでは、往復は最大で「サイズ (バイト) × 3」になる。前より悪くはない (前は進まなくても無限)。期限の無い入口で止める手段は 128 の範囲
- → 320 (2026-12-22): 上限の値の妥当性の検査を足した。進めない上限は、error で止めるのをやめて READ / WRITE で 0 からコピーし直す
