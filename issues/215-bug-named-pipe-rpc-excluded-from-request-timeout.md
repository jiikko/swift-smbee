# 215 bug: named pipe の RPC の応答待ちが requestTimeout の対象から外れていて、listShares / lookupSIDs が戻らないことがある

起票日: 2026-12-05
関連: [124-bug-one-shot-api-has-no-request-timeout.md](done/124-bug-one-shot-api-has-no-request-timeout.md)

## 概要

`SMBSession.pipeTransceive` (FSCTL_PIPE_TRANSCEIVE) と `SMBSession.readNamedPipeChunk` (pipe の READ) は `requestTimeoutPolicy: .excluded(.namedPipeReadOrTransceive)` を指定していて、`requestTimeout` の timer を張らない (`Sources/SMBee/SMBClient.swift`)。
サーバが RST を送らずに RPC の途中で応答を止めると、`listShares` と `lookupSIDs` は戻らない。
戻らないのは transport の受信に上限が無いとき (`timeout:` を渡さない・`NWConnectionTransport`・上限の無い transport を作る `makeTransport`) で、`timeout:` を渡すと既定の `POSIXSocketTransport` の `SO_RCVTIMEO` で `timedOut` になる。
`listShares` は `SMBClient.connect` の session (`SMBClientSession.listShares` / `SMBClientTreeSession.listShares`) でも、124 で上限を入れた one-shot でも同じ。`lookupSIDs` の公開の入口は one-shot (`SMBClient.lookupSIDs` / `SMBee.lookupSIDs`) だけ。

issue 124 の 3b から切り出した。

## 詳細

- 2 つの関数を呼ぶのは DCE/RPC だけ (2026-12-05 に `grep -rn 'pipeTransceive(\|readNamedPipeChunk(' Sources` で数えた):
  - `SMBSession+Operations.swift` の srvsvc (共有の一覧) と lsarpc (SID の名前の解決) の bind_ack の READ と、要求の TRANSCEIVE
  - `SMBClient.swift` の `pipeTransceive` の中で、応答が 1 つの IOCTL に収まらないときに続きの fragment を読む READ
- どれも要求を送るとサーバがすぐ応答を返す形で、相手の書き込みを待ち続ける pipe の読み (long-poll と同じ形) は SMBee に無い
- 除外を入れた commit (`feat: opt-in の release request timeout を追加 (issue 010 §修正方針 3, codex 実装 + main agent 検証)`) の message は「除外: longPoll (CHANGE_NOTIFY) / blocking LOCK / named-pipe READ・TRANSCEIVE (named-pipe CREATE/WRITE は通常対象)」と書く。
  `SMBRequestTimeoutPolicy` の doc comment は「無期限に待つと見込む操作だけが外れる」という一般則を書くが、pipe の READ と TRANSCEIVE がなぜそれに当たるかは、コードにも issues/ (done/010 を含む) にも docs/ にも無い
  (2026-12-05 に `git log -S'namedPipeReadOrTransceive'` と issues/・docs/ の grep で確かめた)

## 決定 (2026-12-05 ユーザー)

RPC の応答待ちも上限に入れる。124 を push した後に実装する。

### 挙動の変更 (ユーザーに伝える)

1 つの RPC の応答に 60 秒 (`defaultRequestTimeout`、または connect に渡した `requestTimeout`) より長くかかるサーバでは、今は待てば成功する呼び出しが `timedOut` で失敗し、session も閉じる (共有が非常に多い・DC の応答が遅い)。
`SMBClient.connect` の session で `listShares` を呼んだときは、同じ session で並行している他の操作も一緒に失敗する。

## 対応方針

1. `pipeTransceive` と `readNamedPipeChunk` を `.eligible` にし、使われなくなった `SMBRequestTimeoutPolicy.Exclusion.namedPipeReadOrTransceive` を消す
2. 除外を守っている既存のテストを、上限が当たることを確かめる形に書き換える: `SMBRequestTimeoutTests` の `testNamedPipeFragmentFollowUpReadDoesNotStartRequestTimeout` と `testBlockingLockAndNamedPipeTransactionsDoNotStartRequestTimeout`。
   後者は 1 つの session で blocking LOCK と pipe の I/O を並べているので、pipe の timer が session を閉じると LOCK も落ちる。LOCK の除外を見る部分は別の session のテストに分ける
3. one-shot の `listShares` / `lookupSIDs` で、RPC の段 (最初に除外されている bind_ack の READ と、要求の TRANSCEIVE) の応答を止めた transport に対して呼び出しが error で戻るテストを足す。
   124 の `SMBOneShotRequestTimeoutTests` は TREE_CONNECT の直後に止めるので、pipe の CREATE で上限が当たり、RPC の段は通らない
3b. 握り潰す経路に warn ログを足すかを決める: `lookupSIDs` の LsarClose (`_ = try? await pipeTransceive(...)`) は、上限が当たると session を閉じて error を捨てる。
   `smbcli` の名前の解決 (`SMBCLI.swift` の `try? await SMBee.lookupSIDs`) は、上限で失敗すると名前なしに戻る
4. DocC (SessionsAndTrees) の「RPC の応答の読みは timer の対象外」(124 で足した段落) を直す
5. `Sources/SMBee` を変えるので、unit → commit → smoke E2E → push → `bin/ci/verify-agent-push`

## 関連ファイル

- `Sources/SMBee/SMBClient.swift`: `SMBRequestTimeoutPolicy`、`SMBSession.pipeTransceive`、`SMBSession.readNamedPipeChunk`
- `Sources/SMBee/SMBSession+Operations.swift`: srvsvc / lsarpc の RPC
- `Tests/SMBeeTests/SMBRequestTimeoutTests.swift`

## 進捗

- 2026-12-05 opus の read-only の反証レビュー 1 本: 7 件 (P2 2・P3 5) を全部採った (lookupSIDs は session から呼べない / 戻らないのは受信の上限が無いときだけ / `SMBRequestTimeoutPolicy` の一般則の doc comment / LOCK のテストは session を分ける / テストは bind_ack の READ で止める / 握り潰す 2 か所 / 並行する操作も落ちる)。
  崩れなかった主張: 除外の指定は 2 か所だけ / 呼び出し元は srvsvc・lsarpc・fragment の READ だけで、相手の書き込みを待つ pipe の読みは無い / 理由は docs/・README・DocC に無い / 2 本のテストは除外を assert している
- [ ] 実装
- [ ] テスト
- [ ] DocC
- [ ] smoke E2E / verify-agent-push
- 2026-12-05 124 は done (この issue はその 3b の続き)
