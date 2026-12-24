# 0339 (refactor): SMB コマンドの関数を `SMBSession+Commands.swift` へ移す (0326 の候補 10)

起票日: 2026-12-23

## 概要

READ と WRITE のほかの SMB コマンドを送る関数を、`SMBClient.swift` から別のファイルへ移した (2026-12-23)。
親は [0326](0326-refactor-extract-domains-from-large-types.md)。型の大きさの計測・候補を選んだ理由・共通の進め方と受け入れ条件は、親に書いてある。

## 案

「いまの形」は、変える前のコードを指す。

いまの形: QUERY_INFO・SET_INFO・CREATE などを encode し、送り、decode する 43 メソッド 743 行が `SMBClient.swift` にある。このうち 21 個が `sessionId` と `nextMessageId()` を直接使う。
119 はこの 2 つに触るメソッドを `SMBSession+Operations.swift` へ移さずに残した。

messageId と sessionId を渡して encode させ、送受信までする internal の関数を 1 つ足せば、39 メソッド 562 行を別のファイルへ移せる (実際に移したのは 33 個。「実装の記録」)。
残りの 4 つ (181 行) は、この関数 1 つでは移せないので残す。READ と WRITE の 1 chunk (`readChunkReportingRequestedLength`・`writeChunk`) は credit の予約と reader の状態に触る。`changeNotifyOnce` は送受信の入口が違い、`runDetachedCleanup` は後片付けの期限を読む。

得るものは 2 つある。コマンドのコードが wire の private な状態に触れないことをコンパイラが守る。コマンドを探す範囲も狭くなる。

- 条件: stored property を internal へ広げない。広げる形は 102・119・121 が採らないと決めている
- 型は薄くならない。extension なので、`SMBSession` のメソッドの数と行数は変わらない
- 別の型にする形は採らない。コマンドは actor の中の操作から呼ばれるので、外の型にすると呼ぶたびに actor をまたぐ
- 288 が却下したのは「encode → 送受信 → decode の繰り返しを 1 つに寄せる」案で、層を分ける案は扱っていない
- 危険: 低。READ / WRITE の経路は動かさない

## 行うかの判断

別のファイルへ移すかをユーザーに聞いた。返事は 0329 を指した「これもやっといて」だった。聞いた候補 7 と 10 も進めてよいという返事と読み、そう伝えて始めた (2026-12-23)。

- 行う (推奨): READ / WRITE と CHANGE_NOTIFY のほかは、コマンドを足す・直す変更が `SMBClient.swift` を開かずに済む。`SMBSession` の行数は変わらない。送受信までする internal の関数が 1 つ増える
- 行わない: コマンドの変更は今までどおり `SMBClient.swift` で行う

## 同じ commit で直す検査

関数を移すと、落ちるか、何も見ないまま通るようになる検査がある。扱い方は [0326](0326-refactor-extract-domains-from-large-types.md) の「進め方」に書いた。

| 検査 | 読んでいるもの |
|---|---|
| SwiftLint の `no_unscoped_smb_create`・`no_cancellable_cleanup_close`、`SMBClient.swift` の字面を数えるテスト | CREATE と CLOSE を送る関数の名前。数えるのは `SMBClient.swift` と、一部のテストでは `SMBTransferSessionState.swift` だけなので、移した関数は対象から外れる |

## 受け入れ条件

[0326](0326-refactor-extract-domains-from-large-types.md) の「受け入れ条件」にある共通の 3 つと、次の条件を当てる。

- [x] stored property を internal へ広げていない

## 実装の記録 (2026-12-23)

2 つの commit に分けた。stored property の access level は、どちらでも変えていない。

1. 採番・debug log・送受信の手順を `SMBSession.commandTransaction` に移した。20 個のコマンドの関数は、要求の bytes を組み立てる closure を渡す。応答の decode と status の確認は、前と同じく各関数に残る
2. それだけで要求を送る関数と、その組み合わせだけの関数を、`SMBSession+Commands.swift` の `extension SMBSession` へ移した。33 個で、本文とコメントは変えていない
   (計画の 39 個のうち 32 個と、計画の数に入っていなかった `treeDisconnect`)

`SMBClient.swift` は 2 つの commit を合わせて 482 行減った。`SMBSession+Commands.swift` は 507 行ある。型は薄くなっていない (extension なので、`SMBSession` のメソッドの数は変わらない)。
internal になったのは `transactOutputLength`・`creditCappedLength`・`negotiatedReadChunkSize`・`warnUndecodableNames` の 4 つと、新しい `commandTransaction`・`wirePerfLine`。

### 起票時の案から変えた所

計画の 39 個のうち、次の 7 個は `SMBClient.swift` に残した。

| 残した関数 | 理由 |
|---|---|
| `changeNotify` | private の `changeNotifyOnce` を呼ぶ |
| `write` 3 個 | 転送の driver と、ファイルの中だけで見える型を使う |
| `noteUploadCleanup` | session の private な callback を呼ぶ |
| `readChunk`・`readNamedPipeChunk` | 移せるが、READ の関数が 2 つのファイルに分かれる |

`commandTransaction` はどの packet も送れる。これで CREATE や CLOSE を送ると、関数の名前で探す 2 つの lint の規則に掛からない。
そこで、`SMBClient.swift` と `SMBSession+Commands.swift` の外から呼ぶと落ちる規則 `no_command_transaction_outside_commands` を足した。

### 前と違う所

- 接続の手順が済む前の session で複数 credit の QUERY_DIRECTORY を送ると、取る番号が credit の数から 1 つに変わる。この状態で送るのはテストだけ。手順が済んだ後は送信の列が番号を決め、前と同じように credit の数だけ進める
- LOCK の timeout の方針を計算する位置が、要求の組み立ての前に変わった。引数だけを読む計算なので結果は同じ
- log が無効のときも、コマンドの名前から文字列を 2 つ作る。命令の数の差は揺れの中 (ECHO −0.32%・FLUSH −0.08%・QUERY_INFO −0.29%・CLOSE +0.31%。
  接続を済ませた session、macOS の release build、2 万回ずつ 9 回の中央値。1 つの build を 9 回数えた値の幅は 0.4〜2.1%)

### わざと壊して確かめた結果

別々の 29 通りに壊し、全部でテストが落ちた。

- 1 つ目の commit が 24 通り: 番号の進み方・組み立てに失敗したとき・session id・エラーと log に出る名前・timeout の方針・CLOSE の FileId・CLOSE の perf log など。うち 5 通り (timeout の方針・CLOSE の FileId・debug log の順) で落ちたのは、前からあるテストだけ
- 2 つ目の commit が 5 通り: `SMBClient.swift` の字面を数えるテストは、移した関数を見ない。数える対象に触れるのは、このファイルの private な宣言を通したときだけになる。`testSourceShapeWhatTheScansCountIsPrivateToTheFileTheyRead` は、その宣言 5 つが private のままかを確かめる (`retirementLedger` は、数えるテスト自身が確かめる)。1 つずつ internal にすると落ちる

lint の規則は 6 通りに壊し、全部で規則の自己テストが落ちた。

### 検査

初めの 3 つは commit ごとに回した。タイマーの commit ([0336](0336-refactor-share-transfer-state-between-read-and-write.md) の「続き」) と、署名のテストの commit ([121](../pending/121-refactor-smbsession-state-collaborators.md)) も同じ。残りは 2 つの commit をまとめて測った。

- unit: Linux の container で、1,556 本と 1,557 本。失敗 0、skip 66
- E2E: `smb302-encrypted-required` と `smb311-signing-required` の 2 つのプロファイルで失敗 0
- macOS の debug と release の build、`make lint`、`make test-lint-rules`、`unused_declaration`
- 前後の bytes・log・警告・結果を、25 個の関数の 267 の場面で比べた (TREE_CONNECT は入っていない)。違うのは、上の 1 つ目に当たる 8 場面だけ
- コマンド 1 回が session のキューを通る回数は、前後で同じ (接続を済ませた session で ECHO 11・FLUSH 11・QUERY_INFO 11・CLOSE 18。release build、macOS、Swift 6.4)。`commandTransaction` の `@inline(__always)` を外すと、1 回か 2 回増える
- 行の coverage は `SMBClient.swift` が 91.30%、`SMBSession+Commands.swift` が 98.99% (rebase の前の commit で測った)。下限は 65% から 86% へ上げ、新しいファイルに 94% を置いた
- 64 KiB を転送する命令の数は、Linux で READ −0.001%・WRITE +0.003%。macOS は 2 回測り、READ が +0.039% と −0.066%、WRITE が +0.076% と −0.103%。符号が割れたので、差は見分けられない
- CI: [Performance](https://github.com/jiikko/swift-smbee/actions/runs/51331327753) と [E2E](https://github.com/jiikko/swift-smbee/actions/runs/51331327786) は通った。[Test](https://github.com/jiikko/swift-smbee/actions/runs/51331327758) は、macOS の 3 つの job が GitHub の機械を割り当てられずに落ち、Linux と lint の 10 個の job は通った。macOS のテストは、後の push の run で[通った](https://github.com/jiikko/swift-smbee/actions/runs/51366686001)。3 つの job がどれも 1,560 本を回し、失敗 0

Performance は、2 つの commit を合わせて前の master (`38e8c51`) と 20 組ずつ比べた。4 つの差はどれも、コードが同じ run でも出る幅の中。
差は組ごとの比の平均で、かっこの中は 95% 信頼区間と、Holm で補正した p。

| 測ったもの | 前の中央値 | 今の中央値 | 差 | コードが同じ 16 本の幅 |
|---|---|---|---|---|
| 読み取りの速さ | 580.6 MiB/s | 585.1 MiB/s | +1.09% (−0.24〜+2.46、p=0.66) | ±3.45% |
| 読み取りの user CPU | 485.5 ms | 479.4 ms | −1.06% (−2.39〜+0.32、p=0.66) | ±3.74% |
| 書き込みの速さ | 333.5 MiB/s | 337.2 MiB/s | +1.51% (−0.20〜+3.27、p=0.66) | ±2.43% |
| 書き込みの user CPU | 217.1 ms | 209.8 ms | −3.01% (−5.02〜−0.93、p=0.11) | ±4.29% |

### レビュー

opus のサブエージェントに、読み取りだけで攻めさせた。

| 回 | 見た範囲 | P1 | P2 | P3 |
|---|---|---|---|---|
| 1 | 旧実装との振る舞いの差 | 0 | 0 | 4 |
| 1 | 外れた検査 | 0 | 1 | 1 |
| 1 | message・コメント・テストの主張 | 1 | 4 | 7 |
| 2 | 1 回目の直し | 0 | 0 | 3 |
| 2 | タイマーと、署名のテストの commit | 0 | 1 | 5 |
| 3 | 転送の commit も合わせた 5 本 | 0 | 1 | 8 |
| 4 | 5 本の、旧実装との振る舞いの差 | 0 | 0 | 2 |
| 4 | 5 本の message・コメント・テスト・文書の主張 | 0 | 4 | 10 |

表の「タイマー」と「転送」の commit は [0336](0336-refactor-share-transfer-state-between-read-and-write.md) の「続き」、「署名のテスト」の commit は [121](../pending/121-refactor-smbsession-state-collaborators.md) のもの。一緒に頼んだので、件数はここにまとめて書いた。

採った主な指摘は次のとおり。

- P1: 初めの形は `charge` を引数で渡していた。製品ではこの値を使わず、送信の列が要求の header から番号を決める。テストだけが通る経路の規則を固定していたので、引数を消し、テストを製品の経路に直した
- lint を通り抜けて CREATE と CLOSE を送れる → 上の規則を足した
- `commandTransaction` を足すと、executor の指定が無い task ではキューの積み直しが 1 回増える → `@inline(__always)` で元の回数に戻した
- コマンドの名前を間違えても、19 個のうち 16 個ではテストが落ちない → 名前を表で比べるテストを足した
- TREE_CONNECT に同じ手順の写しが残っていた → `commandTransaction` を通した (上の 19 個に、これを足して 20 個)
- 4 回目の P2 は、message の事実の誤り 3 つと、`docs/smb-protocol.md` の誤った 1 文。push の前に直した

[288](288-design-audit-smbee-sources-2026-12-17.md) は、encode から応答の確認までの繰り返しを 1 つに寄せる案を却下した。理由は、decoder と応答の型が操作ごとに違い、薄い委譲が増えるだけになること。
`commandTransaction` が受け持つのは送受信までで、decode は各関数に残る。288 の理由には当たらず、目的も別 (private な採番と id を 1 か所に閉じ、関数を別のファイルへ移せるようにする)。

採らなかったのは次の 2 つ。

- 応答の本体を読まない 7 個のコマンドを、status の確認まで 1 つの関数にまとめる案。288 が却下した案の一部にあたる。288 の理由は 7 個には当てはまらないが、減るのは 1 個につき 2 行で、移すだけの変更に混ぜない
- 手で組んだ `[wire]` の行を `wirePerfLine` に寄せる案。候補 6 ([0335](0335-refactor-extract-session-diagnostics.md)) で決める

前からある小さな問題を 2 つ見つけた。どちらも直していない。

- `pipeTransceive` の `guard decoded.status == …` の else は通らない。直前の decode が、許した 2 つ以外の status で必ず throw する
- `validateNegotiateWireTransactionForTesting(packet:encrypt:)` は internal で、どの packet も送れる。新しい lint の規則はこれを見ない

## 関連ファイル

- `Sources/SMBee/SMBSession+Commands.swift`
- `Sources/SMBee/SMBClient.swift` (`commandTransaction`)
