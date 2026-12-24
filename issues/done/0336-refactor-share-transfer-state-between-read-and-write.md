# 0336 (refactor): READ と WRITE の転送に共通の状態を `SMBSessionTransfer` にまとめる (0326 の候補 7)

起票日: 2026-12-23

## 概要

READ と WRITE の転送が別々に持っていた、止め方・drain・終わらせ方の状態と規則を、1 つの型にまとめた (2026-12-23)。
親は [0326](0326-refactor-extract-domains-from-large-types.md)。型の大きさの計測・候補を選んだ理由・共通の進め方と受け入れ条件は、親に書いてある。

## 案

「いまの形」は、変える前のコードを指す。

121 は 2026-12-18 に、read と write の写しを 1 つにする作業を「機能を足すときに行い、先回りしない」と決めた。

いまの形: `SMBSessionReadTransfer` と `SMBSessionWriteTransfer` はどちらも class で、同じ名前の stored property を 13 個ずつ持つ。`handle` だけは型が違う。
actor には名前の Read と Write だけが違う関数が 20 組ある。名前を置き換えて空白と改行を無視すると、本文が一致するのは 8 組。3 組は 1 行だけ、6 組は一部が違う。残りの 3 組 (step・応答の完了・早い最終応答) は中身が違う。
減る行は 80〜100 行ほど。主に得るのは、規則の置き場が 1 か所になること。

出すと、止め方・drain・終端の規則を 1 か所で直せる。候補 8 の遷移を置く型もできる。

- 出すもの: `handle` を除く 12 個を持つ `SMBSessionTransfer`。read と write の型はそれを持ち、固有の値だけを足す (read は `endOffset`・`pendingReadDecodes`、write は `retireSuccessfulWritesInline`・`sourceEOF`・`drainTimerDeadline`)。この型のメソッドにするのは、待ち手の登録と起床、drain のタイマーの property の差し替えと identity の照合まで
- `handle` を共通にしない理由: 型を 1 つにすると、read の handle を write の関数へ渡す誤りをコンパイラが止めなくなる
- actor に残すもの: 起床を待つ async の関数と、drain のタイマーの Task を作る・終わりを待つ処理 (Task は actor を捕まえる)。Sendable でない型の async メソッドにすると、actor の外で走ることになる
- `drainTimerDeadline` を持つのは write だけだが、タイマーの共通の操作が書き込む。共通の側に置いた (「実装の記録」)
- 保つこと: 写しの間の差。drain のタイマーの張り直し・`discardCompleted…Slots` の signal・`failTransferRequest` の 3 つは 121 に記録がある。ほかに、read だけが `pendingReadDecodes` を空にする所などの小さい差がある。差をなくすかは別の commit で決める (1 つはこの候補の commit で、残りの 2 つは後の commit で無くした)
- 採らない形: protocol や継承で read と write を切り替える形 (288 の決定)
- 危険: 中。転送の chunk ごとに走る関数を含む

## 進めるかの判断

転送に機能を足すのを待たずに進めるかをユーザーに聞いた。返事は 0329 を指した「これもやっといて」だった。聞いた候補 7 と 10 も進めてよいという返事と読み、そう伝えて始めた (2026-12-23)。

- 進める (推奨): 止め方・drain・終端の規則が 1 か所になる。121 の 2026-12-18 の決定を変える。chunk ごとに走る処理を変えるので、性能を測り、遅くなったら戻す
- 進めない: この規則を直すときは、今までどおり read と write の 2 か所を直す

## 同じ commit で直す検査

関数を移すと、落ちるか、何も見ないまま通るようになる検査がある。扱い方は [0326](0326-refactor-extract-domains-from-large-types.md) の「進め方」に書いた。

| 検査 | 読んでいるもの |
|---|---|
| `SMBWritePipelineTests.testTransferRefundPumpUsesOneStructuredTaskGroupCoordinator` | `beginWriteTransfer` を区切りに使い、返金の処理の本文を読む |

## 受け入れ条件

[0326](0326-refactor-extract-domains-from-large-types.md) の「受け入れ条件」にある共通の 3 つと、次の条件を当てる。

- [x] 着手の前に、許す性能の低下の幅をここに数字で書き、着手前の master と比べて収まっている。CI の gate (throughput −15%・user CPU +25%) は広く、`2d3923c` の低下も通したので、この判定には使わない
  - 決めた幅 (2026-12-23、着手の前に決めた): 64 KiB を 1 回送るあたりの命令の数が、着手前の master (`fe813c4`) より、READ と WRITE のどちらでも 0.1% を超えて増えない。Linux と macOS の両方で数える。CI の 20 組では、速さの低下が、コードが同じ run に出た幅 (読み取り 3.45%、書き込み 2.43%) に収まる
  - 0.1% にした理由: Linux で同じコードを 2 回 build した差は、READ が 0.002%、WRITE が 0.005% だった。候補 1 ([0332](0332-refactor-extract-handshake-directory-transfer-and-upload.md)) の後に見つけて直した低下は、macOS で +0.21% と +0.48% だったので、この幅なら見つかる

## 実装の記録 (2026-12-23)

READ と WRITE の転送が共に持つ状態を `SMBSessionTransfer` (`SMBTransferSessionState.swift`) に出し、`SMBSessionReadTransfer` と `SMBSessionWriteTransfer` がそれを 1 つずつ持つ形にした。
名前の Read と Write だけが違う関数 20 組のうち、13 組が 1 つになった。待つ・止める・drain のタイマー・drain の後の確認・session の失敗の伝え方が入る。

残りの 7 組は 2 つのまま。

| 組 | 1 つにしなかった理由 |
|---|---|
| `begin…`・`signal…ForCreditAvailability`・`stop…ForCancellation` | 数行で、handle か表の型が違うだけ |
| `finish…AfterDrain` | READ だけが、短く返った応答の続きを読み直す |
| `step…`・`complete…Request`・`stop…ForEarlyFinal` | 中身が違う |

`SMBClient.swift` は 824 行減り、485 行増えた。`SMBTransferSessionState.swift` は 47 行減り、120 行増えた。

### 起票時の案から変えた所

- `drainTimerDeadline` は、タイマーの task・identity と組の `DrainTimer` にして、共通の側に置いた。3 つを別々に書き換えられなくなった
- 転送が session から外れたことを `isRemoved` で持つ。前は、待つたびに `readTransfers` か `writeTransfers` を引いていた。表から外すのは `removeTransfer` だけで、ほかの関数で外す行を足すと `testSourceShapeOnlyRemoveTransferTakesATransferOutOfItsTable` が落ちる
- 121 が挙げた 3 つの差のうち、`failTransferRequest` の差 (READ は関数に、WRITE は呼び出し元に書いていた) は無くなった。この commit で残した差は 2 つ。drain のタイマーの張り直しと、捨てた slot の後の signal (後の commit で無くした)

### わざと壊して確かめた結果

移した規則を 1 つずつ、67 通りに壊した。49 通りでテストが落ちた。
落ちなかった 18 通りは次のとおり。ほかの経路が同じ結果にするか、今の呼び方では差が出ない。(読) は、コードを読んで判断しただけのもの。

| 壊した所 | テストが落ちない理由 |
|---|---|
| `discardCompletedTransferSlots` の signal を READ から消す・WRITE に足す | 呼ぶのは driver 自身。そのとき待っている driver は居ない |
| `transferSendStarted` で driver を起こさない | 送信の開始では、driver が先へ進む条件は成り立たない |
| `transferFullySent` で driver を起こさない (読) | すぐ後に `transferSendOwnerFinished` が起こす |
| `markTransfersSessionFailure` で、止まっている転送の driver を起こさない | 続く終端の処理が、間に待ちを挟まずに起こす |
| `failTransferRequest` で epoch の違う ticket を断らない | epoch が進むのは、前の epoch の要求を誰も持たなくなった後 |
| `drainedTransferError` が、終端した session の error を返さない | 終端の前に必ず `.sessionFailure` が記録され、そちらが返る |
| `stopTransfer` が、期限で止めたことを覚えない | 同じ理由でもう一度止めるだけ |
| `stopTransferIfCancelledOrExpired` が取り消しを見ない | 取り消しの handler と、要求を受け入れる関数も同じ判断をする |
| `removeTransfer`・`markTransfersTerminalJoinComplete` で、残った decode を捨てない (2 通り) | 表から外れたか終端した後は、誰も読まない |
| `settleDrainedTransfer` が、終端した window の slot を回収しない (読) | `markTransfersTerminalJoinComplete` が同じ遷移を通す |
| `failPendingResponse` が、時間切れの要求を transport の失敗と記録する | この値を読む所は、2 つを区別しない |
| `cancelTransferDrainTimer` が、READ のタイマーだけを待つ | 待たない形にすると、READ のテストが落ちる。WRITE だけのテストは無い |
| `prepareTreeCleanupIntent` が、READ だけを起こす・タイマーを張らない (2 通り、読) | driver は送信の終わりと予約の決着でも起きる。送信済みの要求は、tree の後片付けの期限も打ち切る |
| `refuseTransferRequestForAdmission` が、タイマーを張らない・driver を起こさない (2 通り、読) | 同上 |

### 検査

- unit: Linux の container で 1,546 本。失敗 0、skip 66。macOS は CI の `build-test` で 1,538 本を回し、失敗 0、skip 34
- E2E: 手元の 2 つのプロファイル (`smb302-encrypted-required`・`smb311-signing-required`) と、CI の 12 のプロファイルで、失敗 0。手元の分は、master に載せ替える前の同じ変更で回した
- macOS の build は debug と release の両方が通った。`make lint` は違反 0、`unused_declaration` も 205 ファイルに当てて 0 件
- `macos-tsan` は、候補 7 の run では 4 回とも GitHub の機械が割り当てられなかった。次の commit の run で通った
- 行の coverage は全体で 90.50%。`SMBTransferSessionState.swift` は 99.55%
- 足したテストのうち、`SMBSessionTransfer` を直に使わないものは、抽出の前のコード (`02b612a`) でも通る

### 性能

性能は、着手の前に決めた幅を超えて悪くならなかった。命令の数は、どちらの OS でも減った。

64 KiB を 1 回送るあたりの命令の数は次のとおり。候補 7 の前は `fe813c4`。

| | 前 | 後 | 差 |
|---|---|---|---|
| Linux の READ | 641,259 | 638,689 | −0.40% |
| Linux の WRITE | 622,927 | 620,397 | −0.41% |
| macOS の READ | | | −0.82% (−0.85〜−0.78) |
| macOS の WRITE | | | −0.55% (−0.59〜−0.50) |

Linux は `bin/linux-test instructions` で、計測の区間だけを数えた。macOS は前後を交互に 20 回ずつ動かした比で、かっこの中は 95% 信頼区間。
同じコードを build し直しただけの差は、macOS で READ +0.06%・WRITE +0.07% だった。

CI の 20 組 ([run](https://github.com/jiikko/swift-smbee/actions/runs/51279643929)) は、今の commit `28906f7` と前の master `7e4df06` を交互に測った。この間に `Sources/SMBee` で変わったのは候補 7 だけ。
値は組ごとの比の平均。かっこの中は 95% 信頼区間と、Holm で補正した p。右端は、測るコードが前後で同じ過去の 16 本の run に出た差の幅。

| 測ったもの | 前の中央値 | 今の中央値 | 差 | コードが同じ 16 本の幅 |
|---|---|---|---|---|
| 読み取りの速さ | 575.5 MiB/s | 577.7 MiB/s | +0.68% (−0.63〜+1.91、p=1) | ±3.45% |
| 読み取りの user CPU | 486.0 ms | 480.8 ms | −0.79% (−2.20〜+0.76、p=1) | ±3.74% |
| 読み取りの system CPU | 69.5 ms | 68.7 ms | −0.74% (−4.96〜+3.49、p=1) | ±5.11% |
| 書き込みの速さ | 329.2 MiB/s | 324.3 MiB/s | −1.33% (−3.22〜+0.49、p=0.97) | ±2.43% |
| 書き込みの user CPU | 215.5 ms | 221.0 ms | +2.36% (+0.72〜+4.01、p=0.086) | ±4.29% |
| 書き込みの system CPU | 124.0 ms | 122.2 ms | −1.06% (−5.36〜+3.42、p=1) | ±3.97% |

- 差はどれも、コードが同じ run の幅の中。書き込みの速さは、95% 信頼区間の下端 (−3.22%) だけが幅の外にある
- メモリの最大は載せていない。当時の測り方では `swift test` 自身の最大値が出た ([0331](0331-ci-peak-memory-gate-reads-the-maximum-of-swift-test.md) で、表から外した)

### レビュー

opus のサブエージェント 3 本に、読み取りだけで攻めさせた。観点は、旧実装との振る舞いの差・並行処理と寿命・テストの見落としと設計。
呼び出し側に見える差は見つからなかった。P1 は 0 件。採った指摘は次のとおり。

- drain の期限で終わった転送が `timedOut` を返すことを、READ と WRITE のどちらでも、どのテストも見ていなかった。記録する 2 行のどちらを消しても、テストは全部通った。呼び出し元には `connectionClosed` が届くようになる。`SMBWarningTests` に 2 本を足した
- `settleDrainedTransfer` の後で待つ前の revision を読むと、間に起きた変化を見落としうる。決めたときの revision を戻り値で返す形にした
- WRITE が drain のタイマーを張り直さないことを、固定するテストが無かった。2 本を足した
- `retireWritePrefixWithoutCallback` は WRITE の転送だけを受け取る型に戻した。`recordTransferStop` と `stopTransfer` の違いを 1 行書いた
- `scripts/check-code-coverage.sh` に `SMBTransferSessionState.swift` の下限を足した

採らなかった指摘は 2 件。`isTransferAdmissionBlocked` を使うのは WRITE だけだが、中身は READ にも当てはまるので名前を戻さない。`direction` から command を決める式と、READ 専用・WRITE 専用のテスト用の hook を 1 つにするのは、この commit では行わない (command の式とタイマーの hook は、後の 2 つの commit で 1 つにした)。

### 続き: credit の予約と要求の送信 (2026-12-23)

READ と WRITE の step に 2 つずつ残っていた手順を、`reserveTransferRequestCredit` (credit の予約と、失敗したときの止め方) と `sendTransferRequest` (送信の列に入れる経路と直に登録する経路、断られたときの後始末) の 2 つにした。
方向から SMB2 の command を決める式は `SMBTransferDirection.command` に 1 つだけ置いた。

次の 3 つは、動作に影響しないので落とした。

- READ が予約に失敗したときの 2 回目の signal。`stopTransfer` が同じ signal を出す
- WRITE が予約の前に接続の世代を確かめる 2 回目。直前の `isGenerationActive` と同じ条件で、間に待ちが無い
- `SMBWriteTransferCommitResult` の `.wait` と `.stopped` の revision。読む所が無かった

2 つの関数には `@inline(__always)` を付けた。付けないと、64 KiB を送るあたりの命令が 0.2〜0.3% 増える。

わざと壊した 29 通りのうち、19 通りでテストが落ちた。このうち 5 通りは前のテストでは落ちなかったので、次の 3 本を足した。

- 断られた後に届いた credit を見落とす形 (1 通り): `testATransferAsksAgainWhenCreditCameWhileItWasRefused`
- 失敗した offset を取り違える形 (2 通り): `testATransferThatLosesItsTreeFailsWithTheErrorOfAnEarlierChunk`
- credit を頼む間に届いた応答を、READ が見落とす形 (2 通り): `testAReadDeliversTheResponseThatComesWhileItAsksForCredit`

落ちなかった 10 通りは次のとおり。

| 壊した所 | テストが落ちない理由 |
|---|---|
| 送信の断りの catch (6 通り): 断りの理由を見分けない・tree の喪失を見分けない・session を止めない・credit の後始末を待たない・credit を返さない・送ったと答える | 今のコードでは、この catch に届かない。予約の後で断りと隔離を確かめ直し、そこから列に入れるまで待ちが無い。要求の長さも予約した credit から決まるので、credit は余らない |
| 予約の失敗で、file の断りを見分けない | 記録を消してから読むので、この枝にはほぼ届かない。tree の断りは、後にある tree の枝が同じように扱う |
| 予約の失敗で、取り消しを見分けない | 記録する error がもともと `CancellationError` なので、呼び出し元に届く型は同じ。期限切れは、外側の `SMBOperationDeadline.run` が自分の `timedOut` を投げる |
| 応答の label を READ と WRITE で取り違える | label は perf log と debug の行にだけ出る |
| READ が、断られた時点の revision の後を待つ | 使わなかった slot を片付けるときに必ず signal が出るので、待ちはすぐ戻る。片付けた後の revision を使うと `testAReadDeliversTheResponseThatComesWhileItAsksForCredit` が落ちる |

2 行目の枝を直すなら、断りを先に控える必要がある。同じ FileId の CLOSE は転送の後にしか走らないので、今は害が無い。前からある枝で、1 つの関数に移しただけなので、振る舞いは変えていない。
同じ理由で害の無い抜けが、もう 1 つある。`beginFileCleanupIntent` は、転送を止めても drain のタイマーを張らない。tree を閉じる処理 (`prepareTreeCleanupIntent`) は張る。

検査の結果は次のとおり。

- unit: Linux の container で 1,549 本。失敗 0、skip 66。足した 3 本は 30 回繰り返して失敗 0
- E2E: 2 つのプロファイル (`smb302-encrypted-required`・`smb311-signing-required`) で失敗 0
- macOS の build は debug と release の両方が通った。`make lint` と `unused_declaration` は違反 0
- CI の Test ([run](https://github.com/jiikko/swift-smbee/actions/runs/51300896218)) は、job `macos-15 / .swift-version` が 5 回とも GitHub の機械を割り当てられず、failure のまま残る。ほかの job は通った。同じテストは、後の push の run で[通った](https://github.com/jiikko/swift-smbee/actions/runs/51366686001)。3 つの job がどれも 1,560 本を回し、失敗 0

64 KiB を転送する命令の数は、候補 7 で決めた条件 (抽出の前の `fe813c4` より 0.1% を超えて増えない) を満たす。

| 計測 | 比べた相手 | READ | WRITE |
|---|---|---|---|
| Linux (Swift 6.2.4、callgrind) | 候補 7 (`28906f7`) | +0.007% | −0.028% |
| macOS (Swift 6.4、5 回の中央値) | 候補 7 (`28906f7`) | +0.17% | +0.19% |
| macOS (同上) | 抽出の前 (`fe813c4`) | −0.67% | −0.38% |

- Linux は `fe813c4` と直には比べていない。候補 7 で 0.4% 減っているので、足しても条件に収まる
- macOS の READ は、書きかけの形と build し直したものも合わせて 4 回測り、どれも増えた (+0.05〜+0.21%)。0.1% ほど増えたとみる。WRITE は −0.08〜+0.19% で、符号が割れた
- 増えた理由は調べていない。転送が session のキューを通る回数は変わらない (macOS で 64 KiB あたり READ 3.19 回、WRITE 3.29 回)

CI でも、遅くなったとは言えない。`38e8c51` と `28906f7` を、20 組ずつ 3 回比べた。この間に `Sources/SMBee` で変わったのは、この commit だけ。
値は組ごとの比の平均で、かっこの中は 95% 信頼区間と、Holm で補正した p。

| 回 | 読み取りの速さ | 書き込みの速さ |
|---|---|---|
| [1](https://github.com/jiikko/swift-smbee/actions/runs/51300896247) (push) | 564.5 → 544.9 MiB/s、−3.39% (−4.66〜−2.16、p=0.0004) | 326.6 → 322.1 MiB/s、−1.45% (−2.34〜−0.62、p=0.020) |
| [2](https://github.com/jiikko/swift-smbee/actions/runs/51305041530) | 576.3 → 575.2 MiB/s、−0.34% (−1.59〜+0.83、p=1) | 329.7 → 334.4 MiB/s、+1.30% (+0.07〜+2.44、p=0.43) |
| [3](https://github.com/jiikko/swift-smbee/actions/runs/51309443213) | 583.0 → 569.0 MiB/s、−1.88% (−3.25〜−0.34、p=0.13) | 337.5 → 332.5 MiB/s、−1.89% (−3.12〜−0.72、p=0.049) |
| 2 回目と 3 回目の平均 | −1.11% | −0.29% |
| コードが同じ 16 本 | 平均 −0.72%、標準偏差 1.70、最大 3.45% | 平均 −0.58%、標準偏差 1.08、最大 2.43% |

- 1 回目の読み取りは、コードが同じ run に出た幅の端に近かった。そこで 2 回足し、「足した 2 回の平均が −2% より悪ければ低下とみなす」と、結果を見る前に決めた。1 回目は測り直すかを決めるのに使ったので、平均に入れない
- コードが同じ run の平均との差は、読み取りの速さが −0.4% (95% 信頼区間 −3.1〜+2.3)、書き込みの速さが +0.3% (−1.4〜+2.0)。読み取りの 3% までの低下は、この測り方では否定できない
- user CPU は、読み取りが +3.47%・+0.17%・+2.53%、書き込みが +2.67%・−1.11%・+2.13%。どれもコードが同じ run の幅の中 (±3.74% と ±4.29%)
- 3 回目の今の側は `5722430`。`38e8c51` との差は `issues/` だけ

反証レビューは、opus のサブエージェント 1 本ずつに 2 回頼んだ。1 回目はこの commit だけを見て、P1 0 件・P2 0 件・P3 5 件。2 回目は後に続く 4 本の commit も見た ([0339](0339-refactor-move-smb-commands-to-their-own-file.md) の「レビュー」の表の 3 回目)。
2 回目の P2 1 件はこの commit のもの。関数の説明が、READ の眠る条件を取り違えていた。説明を直し、READ だけが使う revision を関数の戻り値から外した。

### 続き: drain のタイマーと、捨てた slot の signal (2026-12-23)

候補 7 で残した 2 つの差を、WRITE の書き方に揃えた。どちらも結果は変わらない。

- drain のタイマー: 動いているタイマーの期限が遅くなければ残す。期限は最初の停止で決まる。その後は早まるだけなので、残したタイマーが起きる時刻は、作り直したときと同じ。読み直しを始めると期限は無くなり、タイマーも取り消す
- 捨てた slot の後の signal: READ も出さない。捨てるのは転送の driver 自身で、signal を待つ driver は居ない

タイマーの書き方をわざと 6 通りに壊し、全部でテストが落ちた。前のテストでは落ちない形が 2 つあったので、2 本を足した (1 本目は反証レビューの指摘から)。signal を元に戻しても落ちるテストは無い (結果が同じため)。

- 読み直しの後も古いタイマーを残す形: `testAReadThatStopsAgainAfterARebaseClosesAtItsOwnDrainDeadline`
- 読み直しを始める前にタイマーの取り消しを待つ形: `testAConnectionThatEndsWhileAReadGivesUpItsDrainTimerIsReportedAsLost`。待つ間に接続が切れると、接続の喪失と違う error が呼び出し元に届く

[274](274-test-read-drain-timer-rearm-at-fixed-deadline.md) は「製品のタイマーは変えない」と書いている。時々落ちるテストを直すときの範囲の話なので、この変更とは食い違わない。

候補 10 ([0339](0339-refactor-move-smb-commands-to-their-own-file.md)) の「検査」の初めの 3 つを、この commit でも回した。unit は 1,559 本。
macOS の暗号と署名は、macOS で build した `smbcli` を 8 つのプロファイルの Samba へつないで確かめた。`bin/e2e/smbcli-smoke.sh` と 32 MiB の put / get が、どれも通った
(SMB 3.0.2 の暗号と署名、SMB 3.1.1 の署名 2 つと AES-128 / 256 の CCM / GCM)。

64 KiB を転送する命令の数は、候補 10 の 2 つの commit までと比べて、READ で少し増えた。

| 計測 | READ | WRITE |
|---|---|---|
| Linux (Swift 6.2.4、callgrind) | +0.041% | −0.001% |
| macOS (Swift 6.4、5 回の中央値)、1 回目 | +0.040% | +0.008% |
| macOS (同上)、2 回目 | +0.079% | +0.029% |

変えた 2 つの関数は、転送が止まったときと、転送の最後の 1 回だけ呼ばれる。chunk ごとには通らない。
増えたのは、async の関数が一時領域を確保する分 (`swift_task_alloc` など)。
短くなった `discardCompletedTransferSlots` を、コンパイラが呼び出し元の中へ展開するため。`@inline(never)` を付けると、Linux の READ は +0.004% に戻った。
抽出の前の `fe813c4` と比べると、最後の commit まで減ったままで、候補 7 で決めた条件を満たす。だから属性は足していない。

| `fe813c4` と比べた、macOS の命令の数 | READ | WRITE |
|---|---|---|
| 候補 7 | −0.84% | −0.57% |
| credit の予約と要求の送信 | −0.67% | −0.38% |
| 候補 10 | −0.74% | −0.48% |
| drain のタイマー | −0.66% | −0.45% |

6 つの build を順に 5 回ずつ動かした中央値。最後の行のコードは 2 回 build し、2 つ目の build は READ −0.66%・WRITE −0.51% だった。

CI: [Performance](https://github.com/jiikko/swift-smbee/actions/runs/51361698497) と [E2E](https://github.com/jiikko/swift-smbee/actions/runs/51361698593) は通った。[Test](https://github.com/jiikko/swift-smbee/actions/runs/51361698897) は、macOS の 3 つの job が GitHub の機械を割り当てられずに落ち、ほかの job は通った。macOS のテストは、次の push の run で[通った](https://github.com/jiikko/swift-smbee/actions/runs/51366686001) (3 つの job がどれも 1,560 本、失敗 0)

この push で `Sources/SMBee` を変えた commit は、この 1 つだけ。Performance は、前の master (`f535b69`) と 20 組ずつ比べた。4 つの差はどれも、コードが同じ run でも出る幅の中。
差は組ごとの比の平均で、かっこの中は 95% 信頼区間と、Holm で補正した p。

| 測ったもの | 前の中央値 | 今の中央値 | 差 | コードが同じ 16 本の幅 |
|---|---|---|---|---|
| 読み取りの速さ | 573.0 MiB/s | 571.5 MiB/s | −0.57% (−2.11〜+1.07、p=1) | ±3.45% |
| 読み取りの user CPU | 488.5 ms | 488.1 ms | +0.02% (−1.69〜+1.75、p=1) | ±3.74% |
| 書き込みの速さ | 328.6 MiB/s | 329.5 MiB/s | +0.40% (−0.55〜+1.30、p=1) | ±2.43% |
| 書き込みの user CPU | 219.8 ms | 218.2 ms | −1.44% (−2.95〜−0.01、p=0.47) | ±4.29% |

### 続き: 確かめていなかった動作のテスト (2026-12-23)

候補 7・10 と 121 の設計を調べる間に、わざと壊してもどのテストも落ちない所が見つかった。製品のコードは変えず、テストだけを足した。unit は 1,565 本になった。

- 止まった転送が返す error は、取り消し・期限・接続の失敗が無ければ、offset の一番小さい失敗のもの: `testStopErrorSelectionPriorityAndLowestOffset` を広げた
- 短い応答の続きを読み直す READ は、drain のタイマーが終わるまで次の READ を送らない: `testAConnectionThatEndsWhileAReadGivesUpItsDrainTimerIsReportedAsLost` を広げた
- 署名を確かめる前に捨てる応答
  - 取り消した要求への 2 つ目の応答: `testASecondAnswerToACancelledRequestIsDiscardedBeforeItsSignatureIsChecked`
  - MessageId が 0xFFFFFFFFFFFFFFFF のものと、command が OPLOCK_BREAK のもの: `testAMessageForTheReservedMessageIdOrAnOplockBreakIsDiscardedBeforeItsSignatureIsChecked`
  - 知らない MessageId への応答は逆で、署名を先に確かめる。[121](../pending/121-refactor-smbsession-state-collaborators.md) の S0 の 1
- tree の後片付けの 2 本は、[121](../pending/121-refactor-smbsession-state-collaborators.md) の「段階」の S0 に書いた

規則を 1 つずつ壊した 10 通りで、落ちたのは足したか広げたテストだけだった。

## 関連

- [0337](0337-refactor-extract-transfer-request-ownership.md): 候補 8。転送の要求 1 つの状態を変える規則を、`SMBTransferRequest` に出した。ここで出した `SMBSessionTransfer` へ移す案は採らなかった
- [0339](0339-refactor-move-smb-commands-to-their-own-file.md): 候補 10。同じ時期に入れた commit で、反証レビューの一部を一緒に頼んだ

## 関連ファイル

- `Sources/SMBee/SMBTransferSessionState.swift` (`SMBSessionTransfer` と、READ・WRITE の転送の型)
- `Sources/SMBee/SMBClient.swift` (転送の driver)
