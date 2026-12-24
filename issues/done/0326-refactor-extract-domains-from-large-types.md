# 0326 (refactor): 大きな型からドメインを抽出する候補 (SMBSession・SMBClient・SMBClientSession)

起票日: 2026-12-23

## 概要

`Sources` で 900 行を超える型は 6 つあり、変わる理由の違うまとまりが混ざっているのは `actor SMBSession`・`enum SMBClient`・`actor SMBClientSession` の 3 つ。
いちばん大きい `SMBSession` には、接続の確立・転送の状態遷移・応答の検証・要求の記録・診断などが入っている。
外へ出せるまとまりを 10 個挙げ、2026-12-24 に候補ごとの issue へ分けた。この issue には、子の一覧と順番、全部の候補に共通することを書く。

## 子 issue

候補の番号は、commit message・コードのコメント・ほかの issue が使っているので、変えない。

| 候補 | 元の型 | 出す型 | READ / WRITE の経路 | 危険 | 状態 |
|---|---|---|---|---|---|
| [1. 接続の確立](0332-refactor-extract-handshake-directory-transfer-and-upload.md) | `SMBSession` | `SMBNegotiatedSession`・`SMBSessionHandshake` | 大きさの上限を読む所だけ | 中 | 済み (2026-12-23) |
| [2. ディレクトリの再帰転送](0332-refactor-extract-handshake-directory-transfer-and-upload.md) | `SMBClient` | `SMBDirectoryTransfer` | 通らない | 低 | 済み (2026-12-23) |
| [3. ファイル 1 つの upload](0332-refactor-extract-handshake-directory-transfer-and-upload.md) | `SMBClientSession` | `SMBLocalFileUpload` と、関数 `withUploadTarget` | WRITE の chunk を読む closure だけ | 低〜中 | 済み (2026-12-23) |
| [4. 応答の検証](0333-refactor-extract-response-validator.md) | `SMBSession` | `SMBResponseValidator` | 受信の frame ごと | 中 | 済み (2026-12-24) |
| [5. tree の受け入れ判定](0334-refactor-tree-admission-in-retirement-ledger.md) | `SMBSession` | 既にある `SMBResourceRetirementLedger` | 要求ごと | 低 | 済み (2026-12-24) |
| [6. 診断](0335-refactor-extract-session-diagnostics.md) | `SMBSession` | `SMBSessionDiagnostics` | chunk ごと (log が無効でも判定が走る) | 低 | 済み (2026-12-24) |
| [7. 転送 1 本の共通の状態](0336-refactor-share-transfer-state-between-read-and-write.md) | `SMBSession` | `SMBSessionTransfer` | chunk ごと | 中 | 済み (2026-12-23) |
| [8. 転送の要求の状態を変える規則](0337-refactor-extract-transfer-request-ownership.md) | `SMBSession` | `SMBTransferRequest` | chunk ごとに READ 16 回・WRITE 14 回 | 高 | 済み (2026-12-24) |
| [9. 送信待ちの列](0338-refactor-extract-send-queue.md) | `SMBSession` | `SMBSendQueue` | 要求ごと | 中 | 済み (2026-12-24) |
| [10. SMB コマンドの層](0339-refactor-move-smb-commands-to-their-own-file.md) | `SMBSession` | 型は出さず、別のファイルへ移す | 通らない (READ / WRITE の 1 chunk は残す) | 低 | 済み (2026-12-23) |

残りは、次の順で行った。S1〜S7 は [121](../pending/121-refactor-smbsession-state-collaborators.md) の候補 3 の段階で、中身は 121 の「段階」の表にある。

1. S1。1 つの要求の状態の写しを消す commit 3 本。済み (2026-12-24)
2. 候補 6 ([0335](0335-refactor-extract-session-diagnostics.md))。小さく、ほかの候補を待たない。済み (2026-12-24)
3. S2・S4a〜d・S5。1 つの要求の状態を、1 つの型に持たせる。済み (2026-12-24)
4. 候補 4 ([0333](0333-refactor-extract-response-validator.md))。S6 として行った (2026-12-24)
5. 候補 8 ([0337](0337-refactor-extract-transfer-request-ownership.md))。S7 の前に行った (2026-12-24)
6. S3・S7。接続前の経路に乗るテストを直し、送信の経路を 1 本にした。済み (2026-12-24)
7. 候補 9 ([0338](0338-refactor-extract-send-queue.md))。済み (2026-12-24)

2026-12-24 のユーザー指示「つぎの5hリセットのタイミングでそれらのsub issueをやりやすい順番で処理していって」による。どれから行うかは指示に無いので、先に要るものが無い小さい候補から並べた。
それまで保留にしていた候補 4・6・8・9 も、この指示で行う。

## 結果 (2026-12-24)

候補 10 個がすべて済んだ。

- `SMBSession` は 11,818 行から 8,720 行 (−26.2%) になった。`SMBClient` は −9.5%、`SMBClientSession` は −6.6%
- CI の 20 組で、変更のせいで遅くなったと言える差は無い。速くなったのは 121 の S4 で、READ が +6.81%、WRITE が +5.29%。値は、それぞれの issue と 121 の記録にある
- 署名だけの 64 KiB の転送の命令は、121 の S2 から S7 までで macOS は READ −17.57%・WRITE −16.77%、Linux は −7.26%・−7.73% になった。候補 9 でさらに減った
- 起票時 (`4c9b3dd`) と、全部が済んだ後 (`bd78a81`) を直接比べた命令の数は、Linux で READ −9.71%・WRITE −11.65% (2026-12-25)。所要は、この 2 つを直接は比べていない
- 途中で見つけた前からの不具合 2 つを直した ([0340](0340-bug-cleanup-request-past-its-deadline-gets-connection-closed.md)・[0341](0341-bug-request-never-returns-when-the-connection-ends-at-the-queue.md))

`SMBSession` に残る大きいまとまりは、送信の loop・転送の step・後片付け。どれも途中に await があり、その前後で session のほかの状態を変える。
これ以上出すには、[121](../pending/121-refactor-smbsession-state-collaborators.md) に残した 2 つの作業が先に要る。送信の経路・応答の照合・transfer の engine のどれかに機能を足すときに行う。

## 3 つの型の大きさ

候補を出した後の行数は次のとおり。数え方は「型の大きさ」と同じ。

| 型 | 起票時 (`4c9b3dd`) | 候補 1〜3 の後 (`14f30bd`) | 候補 7・10 の後 (`9182333`) | 候補 5・6 と 121 の S1 の後 (`b04f7bb`) | 121 の S2〜S5 の後 (`5655f77`) | 候補 4・8 の後 (`658a2b9`) | 121 の S7・0341・候補 9 の後 (`938c37b`) |
|---|---|---|---|---|---|---|---|
| `SMBSession` | 11,818 | 11,647 | 11,233 | 10,983 | 10,119 | 9,444 (−20.1%) | 8,720 (−26.2%) |
| `SMBClient` | 3,048 | 2,759 | 2,759 | 2,759 | 2,759 | 2,759 (−9.5%) | 2,757 (−9.5%) |
| `SMBClientSession` | 1,700 | 1,583 | 1,583 | 1,583 | 1,583 | 1,583 (−6.9%) | 1,587 (−6.6%) |

`SMBSession` の行数には、候補 10 で `SMBSession+Commands.swift` へ移した 499 行も入っている。

起票時の見積もりは次のとおり。

- `SMBSession`: 今すぐ出せる候補 1・5・6 で actor から出るのは、多くても 340 行ほどで、製品のメソッド 8,965 行の 4% にあたる (候補 5 は、判定を含む関数 3 つを丸ごと数えた)。4・7・8 まで出しても 15% ほど
- `SMBSession` を大きく薄くするには、121 の候補 3 が先に要る。残りの大半では状態の更新と await が交互に並ぶか、1 つの要求の状態を 2 つの型が分けて持っている
- `SMBClient`: 候補 2 で 265 行。3,048 行のうち 1,600 行ほどは、引数を渡し直すだけの公開の関数とその説明で、ドメインを出しても減らない
- `SMBClientSession`: 候補 3 で 110 行ほど

## 計測 (2026-12-23、`4c9b3dd`)

### 型の大きさ

行数は宣言と extension の範囲の合計。関数の数に、入れ子の型の関数と `init` / `deinit` は入れていない。

| 型 | 行数 | stored | 関数 (instance / static) | 中身 |
|---|---|---|---|---|
| `SMBSession` (actor) | 11,818 | 114 (製品 68・テスト用 46) | 486 / 11 | 次の節 |
| `SMBClient` (enum) | 3,048 | 0 | 0 / 97 | 65 は引数を渡し直すだけ。残りは download・READ の stream・ディレクトリの再帰など |
| `SMBee` (enum) | 1,744 | 0 | 0 / 73 | 全部が引数を渡し直すだけ |
| `SMBClientSession` (actor) | 1,700 | 26 | 72 / 1 | 再接続・watch・keepalive・close の順序と、公開の操作 |
| `POSIXSocketTransport` | 964 | 17 | 43 / 2 | socket 1 本の状態機械 |
| `SMBTransferWindow` | 914 | 19 | 44 / 4 | 転送 1 本の window の状態機械 |

`Sources/smbcli` の最大は `Put` の 181 行。テストの最大は `SMBUnsentRequestActivationTests` の 4,440 行・テスト 62 本で、状態を持たないテストの集まりなので対象にしない。

### `SMBSession` に入っているまとまり

`SMBClient.swift` にある製品のメソッドは、計算 property と `init` を含めて 312 個・8,965 行。このうち 298 個・8,791 行を役割で分けた。
残りの 14 個・174 行は、message id と要求の番号の採番・取り消した要求の待ち合わせ・復号などの小さい補助。
`SMBSession+Operations.swift` の高レベルの操作 (905 行) は数えていない。その中の候補は「見て、候補にしなかったもの」に書く。

「単独」は、その commit が変えた製品のメソッドが全部その領域に入るもの。「12-04 以降」は、119 がファイルを分けた 2026-12-04 からの 96 commit (分けた commit も含む) で、製品のメソッドを変えたのはそのうち 75。

| 領域 | stored | メソッド | 行数 | 12-04 以降の commit (単独) | 全期間の commit (単独) | 行き先 |
|---|---|---|---|---|---|---|
| 転送 (READ / WRITE の pipelining) | 3 | 64 | 2,504 | 18 (4) | 30 (7) | 候補 7・8。残りは 121 の後 |
| 後片付けの intent | 3 | 17 | 882 | 13 (1) | 21 (2) | 121 の後 |
| SMB コマンド | 1 | 43 | 743 | 24 (13) | 84 (41) | 候補 10 |
| sender loop と送信待ちの列 | 7 | 6 | 615 | 10 (2) | 18 (2) | 候補 9 (列だけ) |
| 要求の記録 | 8 | 17 | 541 | 4 (0) | 34 (1) | 121 の候補 3 |
| credit | 4 | 15 | 456 | 7 (1) | 30 (2) | 121 の後 |
| 接続・交渉・認証 | 8 | 18 | 406 | 21 (12) | 61 (25) | 候補 1 |
| 応答の適用 | 0 | 10 | 405 | 7 (0) | 18 (0) | actor に残す |
| 要求を送って待つ入口 | 3 | 9 | 345 | 15 (0) | 53 (4) | actor に残す |
| 応答の検証 | 0 | 7 | 321 | 5 (0) | 8 (0) | 候補 4 |
| close と終端 | 5 | 13 | 243 | 3 (0) | 37 (3) | actor に残す |
| frame の送信 | 0 | 9 | 240 | 5 (1) | 33 (4) | actor に残す |
| 取り消し | 0 | 9 | 232 | 2 (1) | 15 (1) | actor に残す |
| 受け入れ判定 | 0 | 17 | 217 | 9 (0) | 21 (0) | 候補 5 (tree の判定だけ) |
| operation の barrier | 3 | 8 | 162 | 4 (0) | 8 (0) | 121 の後 |
| reader | 3 | 10 | 144 | 2 (1) | 15 (1) | 121 の候補 4 |
| wire drain | 0 | 5 | 138 | 2 (0) | 6 (0) | 293 の D |
| 診断 | 3 | 15 | 107 | 9 (0) | 18 (1) | 候補 6 |
| 返金の待ち行列 | 5 | 6 | 90 | 0 (0) | 4 (0) | actor に残す |

stored の残り 12 個は host・port・timeout などの設定。

履歴は、commit の前後のファイルを解析し、変わった行を含むメソッドの領域で数えた。空行とコメントだけの変更・merge・テスト用の関数・stored property は除いた。`init` は別の領域として数えたので、`init` と一緒に変えた commit は単独に入らない。
名前の変わったメソッドは今の領域に割り当たらないので、全期間の数は実際より少ない。

12-04 以降に接続・交渉・認証を変えた 21 commit のうち、12 はこの領域だけを変えた。変わる理由がほかの領域から独立している。

### 候補を同じ物差しで比べる

分けた後に良くなるかを、次の 3 つで見た。○ は良くなる、△ は一部だけ、× は良くならない。

| 候補 | 変わる理由が分かれる | 変更箇所を探す範囲が狭くなる | 1 つの変更で読む範囲が型に収まる |
|---|---|---|---|
| 1. 接続の確立 | ○ (単独 12 / 21) | ○ (交渉の規則が 5 つの関数に分かれている) | ○ |
| 2. ディレクトリの再帰転送 | △ | ○ | ○ |
| 3. ファイル 1 つの upload | ○ (単独 9 / 15) | ○ (同じ順が 4 か所にある) | ○ |
| 4. 応答の検証 | × | × (既に 1 か所にある) | △ |
| 5. tree の受け入れ判定 | × | △ | ○ |
| 6. 診断 | × | △ | △ |
| 7. 転送 1 本の共通の状態 | × | ○ (read と write の 2 か所が 1 か所になる) | ○ |
| 8. 所有権の遷移 | × | △ | △ (record の書き込みは外に残る) |
| 10. SMB コマンドの層 | ○ (単独 13 / 24) | ○ | ○ |

## 121 の候補 3 が先に要るもの

候補 4・8・9 には、121 の候補 3 が先に要る。理由は候補ごとに違い、子 issue に書いた。
子 issue にしていないまとまりのうち、起票時に出せなかったものは次のとおり。121 の S5 までで、2 つは済んだ (2026-12-24)。

| まとまり | 起票時に出せなかった理由 | 今 |
|---|---|---|
| 要求の記録 | 1 つの要求の状態を 2 つの型 (property 40 個と 36 個) が分けて持ち、組で書いていた | 済み。`SMBWireRequest` と `SMBWireRequestTable` にまとめた (121 の S4・S5) |
| wire drain | 期限と Task を 2 つの型が持っていた | 済み。要求の記録だけが持つ。期限切れで接続を終わらせる手順も 1 つにした (121 の S1、293 の D) |
| 後片付けの intent | 判定が上の 2 つの型を読む | 出さない (S7 の後に見直した)。期限の規則 (`SMBCleanupDeadlines`) と、FileId・tree の状態 (`SMBResourceRetirementLedger`) は、もう外にある。残るのは、要求を断る・credit を返す・タイマーを起こすという処理の並びで、間に await がある |
| operation の barrier | 状態機械は `SMBOperationLease.swift` に出してある。actor に残る判定は上の 2 つの型を読む | 出さない (S7 の後に見直した)。要求 1 つについての判定は `SMBWireRequest` へ移した (S5)。残るのは、要求の表・準備中の credit・`SMBOperationLease.swift` の状態機械をつなぐ所 |
| reader の世代 | 終わり方の判定が、応答を待つ要求の表を読む | 121 の候補 4。機能を足すまで待つ |
| credit | 予約の途中に await が何度も入り、その間に要求の状態が変わる | 出さない (S7 の後に見直した)。残高と待ちの列は `SMB2CreditWindow` にある。残るのは、待つ前と後に session と tree の状態を確かめる所。`readChunk`・`writeChunk` と転送が、同じ手順を別々に持つ (`reserveVariableCredit`・`reserveTransferCredit`)。1 つにできるかは、credit の待ち方を次に変えるときに見る |

要求の記録・後片付けの intent・operation の barrier・wire drain は、起票時に合わせて 1,723 行あった (製品のメソッドの 19%)。

## 見て、候補にしなかったもの

- サーバ側コピーの進み方 (`SMBSession+Operations.swift` の `copyFileServerSide`・`writeCopyChunks`・`makeCopyChunks`): 上限の交渉・進まないときの打ち切り・断りの分類は copy だけの規則で、178 と 320 で変わった。291 の `SMBWatchReconnectPolicy` と同じ同期の struct に出せる。ただし既に 1 か所にまとまっていて、得るものが小さい。再提起の条件: この規則を次に変えるとき
- `SMBClientSession` の再接続・watch・close・keepalive: 136 の「125 で操作が抜けた後に見直す」に従って見直した。watch の判定は 291 が外へ出し、回数の比較・世代・待ちの Task は actor に残すと決めている。再接続が `liveSession`・`treeId`・世代を差し替え、watch はその世代を控えて再接続を頼む。keepalive は毎回 `liveSession` を引き直し、close は途中の再接続の候補・待ち手・backoff の Task まで止める。別の型に分けると、この状態を 2 つの型が分けて持つ。再提起の条件: 再接続の規則 (いつ作り直すか・誰が待つか) を変える issue が起きたとき
- `SMBee` と、`SMBClient` の引数を渡し直すだけの 65 関数: 判断と状態のどちらも持たない。分けると、探す場所が増える
- `POSIXSocketTransport`・`SMBTransferWindow`・`SMB2ReadCodecs.swift`: 136 が分けないと決めた。再提起の条件も 136 にある
- 返金の待ち行列 (`transferRetirementRefundWorklist` と起床の revision・continuation): 12-04 以降 1 度も変わっていない
- 行数だけを理由に `SMBSession` を extension のファイルへ分ける: stored property を internal へ広げる必要があり、状態の共有は減らない (102・119・121)
- テスト用の stored property (46 個) と関数 (151 個・943 行) を 1 つの型に束ねる: 使う所は減らない (121)。hook を動かすのは、その hook が見ている状態を外へ出すとき
- 待ち手の列 5 種類 (`connectCompletionWaiters`・`cancelledRequestDrainWaiters`・`requestReclaimWaiters`・`treeCleanupIntentPreparationWaiters`・`eventWaiters`) を 1 つの型に寄せる: 起こす条件が全部違い、共通なのは continuation の配列を持つことだけ
- 出した型を actor にする・protocol を挟む: frame ごとに actor をまたぐか、existential を通ることになる (121)

## 進め方

- 1 つの候補は、挙動を変えない commit で入れる。判定の順の統一や差の解消は混ぜない
- 出す型は、同期で閉じ、actor のほかの状態を読まずに自分の不変条件を守れるものに限る (121 と同じ基準)。候補 2 と、候補 3 の `withUploadTarget` は I/O をするので、この基準の外
- 各 commit で、unit (`make test`。Xcode の無い Mac では `bin/linux-test unit`)・container Samba の E2E (`bin/e2e/smoke-all`。Xcode の無い Mac では `bin/linux-test e2e <profile>`)・`make lint` を回す。宣言を消したら `make lint-analyze`、`#if DEBUG` に触れたら `swift build -c release` も回す
- push の後に `bin/ci/verify-agent-push <full-sha>` を回す。候補 2・3・10 のほかは、READ / WRITE の要求や chunk ごとに走る所を変えるので、ほかの変更と混ぜずに push し、20 ペアの性能の測定の値を候補の issue に書く
- 一緒に直す文書は、`docs/architecture.md`「レイヤリング」の表と、`docs/coverage.md` の Implementation の列
- `scripts/check-code-coverage.sh` の `SMBClient.swift` の床は、起票時は 65% で、値は 91.33% だった (`3fc0e7c` の Test の run)。抽出で下回る心配は小さい。床は候補 10 で 86% へ上げた。出した先のファイルに床を置くかは、候補ごとに決める。候補 1 の 2 ファイルには置いた。候補 2・3 は、移した元のファイルに床が無いので置いていない
- ソースを文字列で読む検査がある。関数を移すと、落ちるか、何も見ないまま通るようになる。同じ commit で読む先を直し、検査が守っている形をわざと崩して落ちることを確かめる。どの検査かは、候補の issue に書いた。
  候補 2・4・6 が移す名前を文字列で読む検査は見つからなかった。`Tests`・`bin`・`scripts`・`.swiftlint.yml`・`test`・`.github`・`docs` を、移す関数の名前で探した

## 受け入れ条件

どの候補にも次の 3 つを当てる。候補ごとの条件は、それぞれの issue に書いた。

- 既存のテストが、「進め方」に書いた検査の読む先を除いて、変更なしで通る
- 出した型だけを使うテストがあり、規則を 1 つ壊すと落ちる
- `verify-agent-push` の Test / E2E / Performance が成功する

## 判断 2: 121 の候補 3 を、機能を足すのを待たずに始めるか

始める (2026-12-24)。前の日には「始めない」を選んでいた。推奨どおりに決めたもので、ユーザーが選んだ決定ではなかった。
2026-12-24 のユーザー指示は、この issue の子を処理していくこと。そのうち 3 つ (候補 4・8・9) には、121 の候補 3 が先に要る。指示は 121 を名指ししていない。含まれると読み、ユーザーにそう伝えた。
設計は [121](../pending/121-refactor-smbsession-state-collaborators.md) の「候補 3 の設計」にある。

- 始める: `SMBSession` を大きく薄くする道が開く。候補 4・8・9 と 293 の C が続けられる。受信と送信のすべての要求が通る経路の作り替えで、候補 1〜10 のどれよりも危険が大きい
- 待つ (前の日の推奨): `SMBSession` から出るのは、今すぐ出せる候補の 4% ほどと候補 7 の分に留まる。候補 1〜3 と 7 を終え、性能の測り方が固まってから決め直す

判断 1 (候補 7 を進めるか) は [0336](0336-refactor-share-transfer-state-between-read-and-write.md)、判断 3 (候補 10 を行うか) は [0339](0339-refactor-move-smb-commands-to-their-own-file.md) に移した。どちらも行った。

## 反証レビュー (2026-12-23)

分ける前の本文に行ったもの。

この本文を、観点を分けた 3 本 (opus、読み取りのみ) に「誤りがある前提で」攻めさせた。指摘は 55 件 (P1 2・P2 17・P3 36) で、重なりを含む。採る前に、どれも実コードか履歴で確かめた。

| 観点 | P1 | P2 | P3 | 大きかった指摘 |
|---|---|---|---|---|
| 順位・既存の決定・見落とし | 1 | 6 | 0 | 薄くなる量の見積もりが大きすぎた (2 割 → 4%)。SMB コマンドの層を比べていなかった |
| 事実と数 | 0 | 4 | 26 | 行数・commit 数・関数の数の数え方 |
| 抽出の実現性と、守る不変条件 | 1 | 7 | 10 | 候補 1 の `prepareSigningContext`、候補 3 の CREATE より前に開く順、候補 8 と両立しないテスト |

3 本目は、候補 1〜9 の全部を「条件つきで成り立つ」とした。条件は各候補の「保つこと」に書いた。

採らなかったのは 2 件、一部だけ採ったのは 2 件。

- 「`sessionId` と `nextMessageId()` を直接使うコマンドは 21 個でなく 22 個」: 22 個目の `treeDisconnect` は、「SMB コマンド」として数えた 43 個に入っていない
- 「診断だけを変えた commit は 0 でない」: `init` を別の領域に数える規則では 0 のまま。規則は表の前に書いた
- 「候補 10 を 1 の次に置く」(一部だけ採用): 比較と判断には入れた。`SMBSession` の型が薄くならないので、順は判断 3 に回した
- 「候補 7・8 で許す性能の低下の幅を、今決めて書く」(一部だけ採用): 着手の前に数字で書くことを、受け入れ条件に入れた

後から書き足した「実装の記録」(今は子 issue にある) と、121・0329・0331 などの本文も、同じ頼み方で攻めさせた。1 周目は P1 1 件・P2 6 件・P3 35 件で、P1 は 0331 の前提の誤り。
直したものを 2 本で見た 2 周目は、P1 0 件・P2 7 件・P3 22 件。どれも一次の記録と照らしてから直した。

## 関連

- [121](../pending/121-refactor-smbsession-state-collaborators.md): `SMBSession` の状態を struct へ出す計画。121 の候補 1・2 は済み。3 はこの issue の続きとして行う。4 と、転送の step を分ける作業は、機能を足すまで待つ
- [293](293-refactor-smbsession-send-cleanup-duplicated-rules.md): 送信と後片付けの経路の写し。全部寄せた (2026-12-24)
- [288](288-design-audit-smbee-sources-2026-12-17.md)・[136](136-chore-responsibility-audit-low-findings-and-rejections.md)・[146](146-chore-duplication-audit-low-findings-and-rejections.md): 却下した案と、再提起の条件
- [291](291-refactor-extract-watch-reconnect-policy.md)・[134](134-refactor-dfs-resolution-embedded-in-one-shot-client.md)・[290](290-refactor-isolate-local-download-installation.md): 規則だけを外へ出した前例
- [102](102-task-architecture-review-2026-10-01.md)・[119](119-refactor-split-smbclient-and-test-monoliths.md): ファイルを分けるだけの分割の結論

## 進捗

- [x] 候補を探し、順位を付けた。反証レビュー 3 本の指摘を反映した (2026-12-23)
- [x] 候補ごとの issue に分けた (2026-12-24)。それぞれの進み具合は「子 issue」の表に書く
- [x] 候補 1〜10 がすべて済んだ (2026-12-24)
