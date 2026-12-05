# 215 bug: named pipe の RPC の応答待ちが requestTimeout の対象から外れていて、listShares / lookupSIDs が戻らないことがある

起票日: 2026-12-05
関連: [124-bug-one-shot-api-has-no-request-timeout.md](124-bug-one-shot-api-has-no-request-timeout.md)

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
STATUS_PENDING の interim の応答を受けても上限は延びない (期限は送信の完了で 1 回だけ決まる。`SMBSession` の `responseDeadline` を書くのは送信の完了の経路だけ)。他の要求と同じ扱いで、DocC に書いた。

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
- 2026-12-05 124 は done (この issue はその 3b の続き)
- [x] 実装: `pipeTransceive` と `readNamedPipeChunk` を `.eligible` にし、`SMBRequestTimeoutPolicy.Exclusion.namedPipeReadOrTransceive` と、policy を取る private の `readChunkReportingRequestedLength` を消した (`readChunk` は何も渡さないと `.eligible`)
- [x] 3b の決定: ライブラリには warn の口が無い (出せるのは `SMBEE_DEBUG=1` のときの debug ログだけ。`grep -i warn Sources/SMBee` は 0 件) ので、`lookupSIDs` の LsarClose の失敗は do/catch で `debugLine` に出して名前を返す (名前は Close の前に decode 済みで、policy handle は pipe を閉じるとサーバが片付ける)。`debugLine` を internal にした。
  smbcli の `lookupUnknownSIDs` は失敗を `Warning: could not resolve SID names, showing SIDs: …` として stderr に出し、SID のまま表示する (stdout・`--json`・終了コードは変わらない)
- [x] テスト: `SMBRequestTimeoutTests` の除外を assert していた 2 本を書き換えた (`testNamedPipeFragmentFollowUpReadStartsAndFiresRequestTimeout`: TRANSCEIVE が BUFFER_OVERFLOW を返した後の続きの READ に timer が張られて発火する / `testBlockingLockDoesNotStartRequestTimeout`: LOCK だけの session)。
  `SMBOneShotRequestTimeoutTests` に、listShares と lookupSIDs を bind_ack の READ の前・RPC の応答の前で止める 4 本と、LsarClose の応答の前で止めると名前が返り、debug ログに LsarClose の失敗が出る 1 本 (`testOneShotLookupSIDsReturnsNamesWhenServerGoesSilentBeforeLsarCloseResponse`)。
  ログを読むために `SMBOneShotSessionTestOverride.debugLogger` を足し、`SMBClient.makeSession` に `debugLogger` を通した (省略できない引数。connect の 2 か所は `.environment`)
- [x] DocC (SessionsAndTrees) と `defaultRequestTimeout` の doc comment
- 変異 (2026-12-05、`bin/mutate-verify`、Linux の container): TRANSCEIVE の除外だけを戻す → BeforeRPCResponse の 2 本と fragment のテストが赤 / `SMBClient.swift` を 215 の前に戻す → BeforeBindAck の 2 本も赤 / LsarClose の do/catch を `try` に戻す → LsarClose のテストだけが赤 (assert 3 つ) / catch の `debugLine` を消す → LsarClose のテストの「ログに出る」assert だけが赤
- 敵対的レビュー (2026-12-05、opus の read-only 1 本。観点は外した除外が隠していた失敗・false green・回帰)。P1 なし。採ったもの:
  - P2: LsarClose の失敗を捨てて名前を返す経路にテストが無かった (lookupSIDs の unit テストはどれも OpenPolicy2 より前で止まる) → 上の LsarClose のテストを足した
  - P3: DocC の「the same exclusion as on a session」が単数で、session の除外が CHANGE_NOTIFY だけと読めた → one-shot に当てはまる除外は CHANGE_NOTIFY だけ、と直した
  - P3: interim の応答で上限が延びない → 確かめて DocC と上の「挙動の変更」に書いた
  記録だけにしたもの:
  - P3: debug ログは本番 (`SMBEE_DEBUG` なし) で出ないので、LsarClose の失敗は見えない。ライブラリに warn の口を作るのはこの issue の範囲外
  - P3: smbcli の Warning は `CancellationError` でも出る。`lookupUnknownSIDs` は throw しない関数で、Ctrl-C では process ごと終わる。また lookup は `transport.withOperationDeadline` に包まれていない (securityInfo だけが包まれている。既存の挙動)
  崩れなかった主張: pipe の READ / TRANSCEIVE の呼び出し元は srvsvc・lsarpc の bind_ack と要求、fragment の続きの READ だけ / 消した overload で他の呼び出し元の policy は変わらない / re-arm と `cleanupTimeout` で、上限に当たった後に戻らなくなる経路は無い / テストの黙る要求は送信の回数で決まり、別の要求の timer では緑にならない / LOCK の timer の退行は `timersAfterSend == 0` で落ちる / `namedPipeReadOrTransceive` の参照は Sources・Tests・docs に残っていない
- [x] smoke E2E (2026-12-05): この Mac は XCTest が無く `bin/e2e/smoke-all` が走らないので、Linux の container から Samba の container へ `SMBeeE2ETests` を回した: SMB 3.0.2 encrypted-required で 15 本 (skip 2 本は guest と 4GiB でこの変更と無関係)、SMB 3.1.1 signing で 4 本、全部緑。
  SMB 3.1.1 のログに FSCTL_PIPE_TRANSCEIVE の要求が 4 つ (srvsvc の NetShareEnumAll 1・lsarpc の OpenPolicy2 / LookupSids / Close 3) 出て、`LsarClose failed` の行は無い (実サーバに対して RPC の全段が timer を張ったまま通った)。
  lint-analyze はこの Mac で XCTest を解決できずテスト target を build できない (`unable to resolve module dependency: 'XCTest'`) ので、CI の swiftlint-analyze に任せた
- [x] verify-agent-push: `bin/ci/verify-agent-push 08a09715ad972c5c037a32b9414eb4d956123f74` が rc=0 (2026-12-05。Test / E2E / Performance / Issues がすべて success。Performance の run 47505375827)
