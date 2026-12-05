# 178 bug: server-side copy が上限つきの INVALID_PARAMETER に進捗の確認なしで再試行を続ける

起票日: 2026-12-05
関連: [124](done/124-bug-one-shot-api-has-no-request-timeout.md), [128](128-api-operation-timeout-missing-on-smbclient-upload-copy-delete.md), [181](181-chore-broken-code-audit-low-findings-and-rejections.md)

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
