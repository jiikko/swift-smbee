# 0326 (refactor): 大きな型からドメインを抽出する候補 (SMBSession・SMBClient・SMBClientSession)

起票日: 2026-12-23

## 子 issue

候補ごとに issue を分けた (2026-12-24)。各候補の中身は、下の節から順に移す。

| 候補 | issue | 着手の条件 |
|---|---|---|
| 1〜3. 接続の確立・ディレクトリの再帰転送・ファイル 1 つの upload | [0332](done/0332-refactor-extract-handshake-directory-transfer-and-upload.md) | 済み |
| 4. 応答の検証 | [0333](pending/0333-refactor-extract-response-validator.md) | 121 の候補 3 の本体と一緒に行う |
| 5. tree の受け入れ判定 | [0334](0334-refactor-tree-admission-in-retirement-ledger.md) | なし |
| 6. 診断 | [0335](pending/0335-refactor-extract-session-diagnostics.md) | log か warning の出し方を次に変えるとき |
| 7. 転送 1 本の共通の状態 | [0336](0336-refactor-share-transfer-state-between-read-and-write.md) | なし |
| 8. 転送の要求の所有権の遷移 | [0337](pending/0337-refactor-extract-transfer-request-ownership.md) | 121 の候補 3 の本体の後 |
| 9. 送信待ちの列 | [0338](pending/0338-refactor-extract-send-queue.md) | 121 の候補 3 の S7 の後 |
| 10. SMB コマンドの層 | [0339](done/0339-refactor-move-smb-commands-to-their-own-file.md) | 済み |

4・8・9 が待つ「要求の記録を 1 つの型に持たせる」作業は、[121](pending/121-refactor-smbsession-state-collaborators.md) の候補 3 にある。

2026-12-24 のユーザー指示は「つぎの 5h リセットのタイミングでそれらの sub issue をやりやすい順番で処理していって」。保留にしていた 4・6・8・9 も含めて、次の順で行う。

1. 候補 5 と候補 7。実装は済んでいて、残りは push と CI の結果の記録
2. 候補 6。小さく、ほかの候補を待たない
3. 121 の候補 3。候補 4・8・9 には、これが先に要る。「機能を足すまで始めない」という今までの決定は、この指示で変わったと読んだ
4. 候補 4 → 候補 8 → 候補 9

## 概要

`Sources` で 900 行を超える型は 6 つあり、変わる理由の違うまとまりが混ざっているのは `actor SMBSession`・`enum SMBClient`・`actor SMBClientSession` の 3 つ。
いちばん大きい `SMBSession` には、接続の確立・転送の状態遷移・応答の検証・要求の記録・診断などが入っている。
この issue には型として外へ出せるまとまりと出す順を書く。

| 候補 | 元の型 | 出す型 | READ / WRITE の経路 | 危険 | 着手の条件 |
|---|---|---|---|---|---|
| 1. 接続の確立 | `SMBSession` | `SMBNegotiatedSession`・`SMBSessionHandshake` | 大きさの上限を読む所だけ | 中 | 足りないテスト 2 本を先に足す |
| 2. ディレクトリの再帰転送 | `SMBClient` | `SMBDirectoryTransfer` | 通らない | 低 | なし |
| 3. ファイル 1 つの upload | `SMBClientSession` | `SMBLocalFileUpload` と、関数 `withUploadTarget` | WRITE の chunk を読む closure だけ | 低〜中 | なし |
| 4. 応答の検証 | `SMBSession` | `SMBResponseValidator` | 受信の frame ごと | 中 | 121 の候補 3 と一緒に行う |
| 5. tree の受け入れ判定 | `SMBSession` | 既にある `SMBResourceRetirementLedger` | 要求ごと | 低 | なし |
| 6. 診断 | `SMBSession` | `SMBSessionDiagnostics` | chunk ごと (log が無効でも判定が走る) | 低 | なし |
| 7. 転送 1 本の共通の状態 | `SMBSession` | `SMBSessionTransfer` | chunk ごと | 中 | 判断 1 |
| 8. 転送の要求の所有権の遷移 | `SMBSession` | 候補 7 の型 | chunk ごとに 16 回 | 高 | 候補 7 と、121 の候補 3 (判断 2) |
| 9. 送信待ちの列 | `SMBSession` | 未定 | 要求ごと | 中 | 121 が送信の経路を 1 本にした後 |
| 10. SMB コマンドの層 | `SMBSession` | 型は出さず、別のファイルへ移す | 通らない (READ / WRITE の 1 chunk は残す) | 低 | 判断 3 |

推奨する順は 1 → 2 → 3。5 と 6 は小さいので、間に挟むか省いてよい。その後は「判断が要ること」の答えで決まる。
1・2・3・7 は 2026-12-23 に済ませた。結果は「実装の記録」に書いた。候補 1〜3・7 の節の「いまの形」は、抽出の前のコードを指す。

### 3 つの型がどれだけ薄くなるか (起票時の見積もり。1〜3 の後の実測は「実装の記録」)

- `SMBSession`: 今すぐ出せる候補 1・5・6 で actor から出るのは、多くても 340 行ほどで、製品のメソッド 8,965 行の 4% にあたる (候補 5 は、判定を含む関数 3 つを丸ごと数えた)。4・7・8 まで出しても 15% ほど
- `SMBSession` を大きく薄くするには、121 (pending) の候補 3 が先に要る。残りの大半では状態の更新と await が交互に並ぶか、1 つの要求の状態を 2 つの型が分けて持っている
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

## 今すぐ出せる候補

### 1. 接続の確立 (`SMBSession` → `SMBNegotiatedSession`・`SMBSessionHandshake`)

いまの形: `connect()` が、NEGOTIATE と SESSION_SETUP 2 回の送受信・dialect と policy の判定・NTLM / SPNEGO の組み立て・鍵の導入・最終の応答の検証を 1 つの関数で行う。
交渉の規則は、`connect()` のほか `requireEncryptionKeyIfDemanded`・`verifyFinalSessionSetupResponse`・`negotiatedSecurity`・`validateNegotiateAfterTreeConnect` にもある。
交渉の条件と結果は stored property 4 つ (`negotiateRequestSnapshot`・`negotiateResponseResult`・`sessionFlags`・`credentialWasAnonymous`) に分かれている。製品のコードでこの 4 つを読むのは、この領域のメソッドだけ。

出すと、交渉と認証の規則を transport と actor なしでテストできる。この 4 つの持ち主は 1 つの値になる。

- 出すもの (値の型): `SMBNegotiatedSession`。交渉の結果と、そこから決まる規則を持つ。`negotiatedSecurity`・VALIDATE_NEGOTIATE の要否と応答の比較・暗号で送るかの判定がこれに当たる。`connect()` の最後に 1 回だけ作るので、途中までしか埋まっていない状態は無くなる
- 出すもの (手順の型): `SMBSessionHandshake`。I/O をしない同期の struct で、NEGOTIATE・SESSION_SETUP の 1 回目・2 回目・鍵の導入を、段ごとに別の型にする。各段は送る `packet` を持ち、その応答を受けて次の段を返す。段を飛ばす・順を替える誤りは、コンパイルが通らない
- actor に残すもの: transport の connect と送受信、message id の採番、途中の log、`connectAttempted`・`connectInFlight` と待ち手、`sessionId` と `postAuthActive` の代入、credential の保持と解放、失敗したときに transport を閉じる処理、接続の入力の `securityPolicy`、`security`。署名と暗号の方式の設定 (NEGOTIATE の応答の後) と鍵の導入は、`security` を `inout` で渡してその場で変える (写しを書き戻すと transform の nonce が重なりうる)
- 保つこと (hash): request は preauth の hash に入れた bytes をそのまま送り、最終の SESSION_SETUP の応答は hash に入れない (MS-SMB2 §3.2.5.3.1)
- 保つこと (順): 鍵の導入 → 暗号の policy による断り → guest / null session の断り → 署名の準備 (`prepareSigningContext`) → 最終の応答の署名の検証
- 保つこと (署名の準備): `prepareSigningContext` を呼び忘れても署名の値は同じで、Linux の署名だけが packet ごとに鍵の展開からやり直す形になる
- 保つこと (credential): SESSION_SETUP が成功して結果の種類 (鍵あり・anonymous・guest / null) が決まった直後に手放す。guest / null を断るときも手放す (201)
- 危険: 中。認証と暗号に触る
- 121 との関係: 121 が `requireEncryptionKeyIfDemanded` を「actor に残す」と決めたのは、`SMBSessionSecurityContext` へは入れないという意味。この候補も入れずに、交渉の型へ移す
- 179 との違い: 179 は READ / WRITE / TRANSACT の上限だけをまとめる値の型を、「1 か所から読む形で足りる」として採らなかった。この候補がまとめるのは交渉の結果の全部で、上限は今までどおり 1 か所から読む
- commit: 足りないテスト (production の挙動は変えない) → `SMBNegotiatedSession` → `SMBSessionHandshake`。それぞれ単独で build とテストが通る形にする

既存のテストが `connect()` の何を固定しているかは、わざと壊して確かめた (2026-12-23、Linux の全 unit 1,461 本)。

| 壊した所 | 結果 |
|---|---|
| 暗号の policy の断りを、guest の断りの後か、署名の検査の後へ移す | 落ちる。0318 が、壊したら落ちるテストがあるか未確認としていた順 |
| 最終の応答を hash に入れる・SESSION_SETUP#1 の応答を hash に入れない | 落ちる |
| 交渉の結果を保存しない・最終の応答の SessionId を使わない | 多数が落ち、実行が途中で終わる |
| 断りの後まで credential を持ち続ける | 緑のまま。テストを足す |
| `prepareSigningContext` を呼ばない | 緑のまま。テストを足す |

### 2. ディレクトリの再帰転送 (`SMBClient` → `SMBDirectoryTransfer`)

いまの形: `downloadDirectoryRecursive` (引数 18) と `uploadDirectoryRecursive` (引数 17) が、下のディレクトリへ入るたびに overwrite・continueOnError・skipExisting・resume・dryRun・include・exclude・進捗・失敗の集計を渡し直す。
呼び出しは `SMBClient.downloadDirectory` → `SMBClientSession.downloadDirectory` → `SMBClient.downloadDirectoryRecursive` と、2 つの型の間を往復する (upload も同じ)。
12-04 以降に `SMBClient` のディレクトリの操作を変えた commit は 22 (うち単独 10) あり、この型の中でいちばん多い。このうち再帰の 2 関数と補助を変えたのは 16 (単独 6)。

出すと、選択肢を 1 つ足すときに、再帰の引数と再帰の呼び出しを直さなくて済む。`SMBClientSession` から `SMBClient` へ戻る呼び出しも、再帰の分は無くなる。
`if let actionReporter { await actionReporter.report(onAction, action: …) }` の組も、知らせる関数 1 つにまとまる。

- 出すもの: 選択肢をまとめた値の型と、ディレクトリをたどる型。再帰専用の `remoteResumeTarget`・`existingLocalFileSize`・`createDirectoryIfNeeded` も移す。`localFileSize` は `downloadCore` の resume も使うので、共通の補助として残す
- 保つこと (download の判定の順): 名前の検査 → reparse point (skip を知らせる) → exclude → resume の大きさの比較 → skipExisting → include
- 保つこと (upload の判定の順): 名前と symlink の検査 (列挙の `smbLocalDirectoryChildren` の中) → exclude → include → resume の照合 → 転送の後の同名の失敗による skipExisting。ディレクトリの skipExisting は、再帰の先頭で見る
- 先に足すテスト: exclude に当たる reparse point と、include に当たらない既存のファイルについて、download が skip を知らせること。include / exclude を渡す今のテストは dry run だけで、この順を変えても落ちない
- 順の統一は、146 が「この 3 つの判定のどれかを次に変えるとき」と決めているので、この抽出に混ぜない
- 保つこと (include): include はファイルにだけ当て、ディレクトリには当てずに入る
- 保つこと (executor): `onAction` は、転送では専用の直列の executor、copy と delete では session の executor で呼ぶ。再帰の本体は actor の外で走らせ、手元のファイルの読み書きで actor を止めない
- 入れないもの: 再帰の `copyDirectory` (引数 14) と `deleteRecursively` (引数 9)。引数の渡し直しは同じ形だが、actor の中で再帰し、順と executor が転送と違う。選択肢の型も共有しない (理由は「実装の記録」)
- 危険: 低
- 126 との違い: 126 は再帰の本体を `SMBSession+Operations.swift` へ移す案を「移しても呼ぶ側が変わるだけで、責務は減らない」として採らなかった。この候補は選択肢と再帰の状態を持つ型を新しく作る
- 一緒に直すコメント: `Sources/smbcli/BatchCommands.swift` が `downloadDirectoryRecursive` を名指ししている
- 299 (pending) の再開の条件は「照合・stat を次に変える変更」。挙動を変えない抽出は当たらない

### 3. ファイル 1 つの upload (`SMBClientSession` → `withUploadTarget`・`SMBLocalFileUpload`)

いまの形: `upload` の 3 つの overload (data・chunk を供給する closure・ローカルのファイル) と `SMBSession.copyFile` が、「宛先を開く → 書く → flush → 確定、失敗したら捨てる」の順をそれぞれ書いている。
この順を守る義務は `SMBUploadTarget` の doc comment にだけある。新しい呼び出し元が捨て忘れても、コンパイラと lint は止めない (`no_unscoped_smb_create` のコメントが、見つけない形として挙げている)。
過去には同じ直しを複数の overload に書いた commit が 4 本ある。192 の `7189c69` と 132 の `845924e`・`183ac5d` は 3 つ、174 の `31a2d6f` は 2 つを直した。12-04 以降に upload を変えた 15 commit のうち、9 は upload だけを変えている。

出すと、「失敗したら必ず捨てる」を 1 か所で守れる。進捗を届け終えてから投げる規則も、`SMBTransferProgressEmitter.finish(after:)` の 1 か所になった (起票時は body の側に残ると書いていた)。

- 出すもの (順を閉じる関数): body が返れば確定し、body か確定が投げれば捨てる `withUploadTarget`。CREATE と CLOSE を閉じた `withOpenedHandle` (170) と同じ形にする。開き方と捨て方は引数で受ける (resume は `openForUploadResume` で開く。`SMBClientSession` は、再接続の後だけ別の接続で一時ファイルを消す)
- 出すもの (型): ローカルのファイルの upload の本体。元のファイルの snapshot・resume の照合・書いている間に元のファイルが変わったかの検査を持つ。ファイルの handle の位置を `initialOffset` に揃える義務 (155 が `SMBLocalUploadSource` の直前のコメントに書いた) も、この型の中で果たす
- actor に残すもの: `ensureOpen`、`liveSession` と `treeId` を最初に 1 回だけ控えること (132)、再接続した後に一時ファイルをどちらの接続で消すかの選択 (`abandonUpload`)
- 動かさないもの: `SMBLocalTransferHelpers.swift` にある snapshot・resume・読み取りの型。136 がそれぞれの振る舞いを変えるときまで動かさないと決めている。今の型をそのまま使う
- 保つこと (CREATE の前): 手元のファイルを開いて大きさを読むのは、宛先の CREATE より前。body の中で開くと、手元のパスを間違えた upload が remote の既存のファイルを 0 byte にしてから失敗する
- 先に足すテスト: 存在しない手元のファイルを渡した upload が何も送らないこと。今のテストには無い
- 保つこと (flush の後): ローカルのファイルの upload は、flush の後で確定の前に、元のファイルが変わっていないかをもう一度見る。このため flush は body の側に残す
- 保つこと (resume): remote の方が大きいときは、開いた宛先を `bestEffortClose` で閉じて error を投げる。「捨てる」処理は呼ばない (呼ぶと後片付けの期限が付き、間に合わないときに warning が出る)。この検査は `withUploadTarget` へ渡す開き方の中に置く
- 危険: 低〜中。失敗の経路の順 (進捗・後片付け・error) が変わらないことを、既存の `SMBUploadTargetTests`・`SMBClientSessionUploadReconnectTests` と、`SMBClientSessionTests` の `…UploadFailureWaitsForThePendingProgressCallbackBeforeThrowing` の 3 本で確かめる
- download を候補にしない理由: 本体は 125・173・290 で外へ出ていて、残る差は 125 が残すと決めた

### 5. tree の受け入れ判定 (`SMBSession` → `SMBResourceRetirementLedger` のメソッド)

いまの形: 「この tree に新しい要求を出してよいか」を、`validateTreeAdmission` が `retirementLedger.treeLifecycle` の中身を直接読んで決める。
FileId の側は 293 の A で `SMBResourceRetirementLedger.hasUnresolvedClose` に移してある。

出すと、隔離した tree の規則も、その状態を持つ型の中で読める。

- 出すもの: tree の identity と、後片付けの持ち主を受けて、出してよいかを答える ledger のメソッド。書き換えを伴わない
- actor に残すもの: TreeId から identity を引くこと (`connectedTreeIdentity` は、テスト用の設定のときだけ ledger に登録する)、packet の中の FileId の位置、error の組み立て、断った後の処理
- 保つこと: tree を名指ししない command は、TreeId から identity を引く前に通す。転送の FileId が 16 byte かどうかの検査は、tree の検査より先
- 危険: 低。要求ごとに走る

### 6. 診断 (`SMBSession` → `SMBSessionDiagnostics`)

いまの形: `diagnosticSessionId`・`debugLogger`・`warningHandler` の 3 つを、`init` と `warn` が組で `emitWarning` に渡す。`diagnosticSessionId` は log の行が、`warningHandler` は `noteUploadCleanup` が、単独でも読む。

出すと、stored が 3 つから 1 つになる。得るものは小さいので、優先は最後。

- 出すもの: 3 つを持つ値の型と、`warn`・`emitWarning`・`debugLine`。`warn` は `SMBClientSession` から同期で呼ばれるので、actor は `nonisolated let` で持つ
- `debugDump` は `security` に暗号の鍵があるかも読むので、引数で渡す
- 動かさないもの: 利用者の callback を呼ぶ関数。136 が callback の契約を変えるときに契約の側へ移すと決めている
- 保つこと: `[wire]` で始まる性能の log と、warning の書式。195 は、`emitWarning` を次に変えるときか、利用者の error の文が warning に出て困るという報告が来たときに、`error=` に載せるものを絞ると決めている (`diagnosticError` の直前のコメント)。書式を変えない抽出は、この条件に当たらないと読んだ
- 書式のテストだけが目的なら、`emitWarning` を internal にすれば足りる
- 危険: 低。ただし `debugDump` は READ / WRITE の chunk ごとと受信の frame ごとに呼ばれ、log が無効でも判定が走る。前に `52729c0` が、packet ごとに環境変数を読む logger で read が 4 割遅くなったのを直している

## 判断が要る候補

### 7. 転送 1 本の共通の状態 (判断 1)

121 は 2026-12-18 に、read と write の写しを 1 つにする作業を「機能を足すときに行い、先回りしない」と決めた。

いまの形: `SMBSessionReadTransfer` と `SMBSessionWriteTransfer` はどちらも class で、同じ名前の stored property を 13 個ずつ持つ。`handle` だけは型が違う。
actor には名前の Read と Write だけが違う関数が 20 組ある。名前を置き換えて空白と改行を無視すると、本文が一致するのは 8 組。3 組は 1 行だけ、6 組は一部が違う。残りの 3 組 (step・応答の完了・早い最終応答) は中身が違う。
減る行は 80〜100 行ほど。主に得るのは、規則の置き場が 1 か所になること。

出すと、止め方・drain・終端の規則を 1 か所で直せる。候補 8 の遷移を置く型もできる。

- 出すもの: `handle` を除く 12 個を持つ `SMBSessionTransfer`。read と write の型はそれを持ち、固有の値だけを足す (read は `endOffset`・`pendingReadDecodes`、write は `retireSuccessfulWritesInline`・`sourceEOF`・`drainTimerDeadline`)。この型のメソッドにするのは、待ち手の登録と起床、drain のタイマーの property の差し替えと identity の照合まで
- `handle` を共通にしない理由: 型を 1 つにすると、read の handle を write の関数へ渡す誤りをコンパイラが止めなくなる
- actor に残すもの: 起床を待つ async の関数と、drain のタイマーの Task を作る・終わりを待つ処理 (Task は actor を捕まえる)。Sendable でない型の async メソッドにすると、actor の外で走ることになる
- `drainTimerDeadline` を持つのは write だけだが、タイマーの共通の操作が書き込む。共通の側に置いた (「実装の記録 (候補 7)」)
- 保つこと: 写しの間の差。drain のタイマーの張り直し・`discardCompleted…Slots` の signal・`failTransferRequest` の 3 つは 121 に記録がある。ほかに、read だけが `pendingReadDecodes` を空にする所などの小さい差がある。差をなくすかは別の commit で決める
- 採らない形: protocol や継承で read と write を切り替える形 (288 の決定)
- 危険: 中。転送の chunk ごとに走る関数を含む

### 10. SMB コマンドの層 (判断 3)

いまの形: QUERY_INFO・SET_INFO・CREATE などを encode し、送り、decode する 43 メソッド 743 行が `SMBClient.swift` にある。このうち 21 個が `sessionId` と `nextMessageId()` を直接使う。
119 はこの 2 つに触るメソッドを `SMBSession+Operations.swift` へ移さずに残した。

messageId と sessionId を渡して encode させ、送受信までする internal の関数を 1 つ足せば、39 メソッド 562 行を別のファイルへ移せる。
残りの 4 つ (181 行) は、この関数 1 つでは移せないので残す。READ と WRITE の 1 chunk (`readChunkReportingRequestedLength`・`writeChunk`) は credit の予約と reader の状態に触る。`changeNotifyOnce` は送受信の入口が違い、`runDetachedCleanup` は後片付けの期限を読む。

得るものは 2 つある。コマンドのコードが wire の private な状態に触れないことをコンパイラが守る。コマンドを探す範囲も狭くなる。

- 条件: stored property を internal へ広げない。広げる形は 102・119・121 が採らないと決めている
- 型は薄くならない。extension なので、`SMBSession` のメソッドの数と行数は変わらない
- 別の型にする形は採らない。コマンドは actor の中の操作から呼ばれるので、外の型にすると呼ぶたびに actor をまたぐ
- 288 が却下したのは「encode → 送受信 → decode の繰り返しを 1 つに寄せる」案で、層を分ける案は扱っていない
- 危険: 低。READ / WRITE の経路は動かさない

## 121 の候補 3 が先に要るもの (判断 2)

| まとまり | 今は出せない理由 | 先に要ること |
|---|---|---|
| 要求の記録 (`pendingResponses`・`activePostAuthRequestRecords`・`pendingMessageIdByIdentity`) | 1 つの要求の状態を `SMBPendingResponse` (property 40 個) と `SMBSessionActiveRequestRecord` (36 個) が分けて持ち、組で書いている。`pendingResponses` に触る製品のメソッドは 37 個 | 121 の候補 3 そのもの。293 の B・C・D も一緒に寄せる |
| 候補 4: 応答の検証 (`validateResponseSlice` など 7 メソッド) | 同期で、actor の状態を書き換えない。ただし 121 は、応答の照合を候補 3 の範囲に入れ、`validateResponseSlice` の 2 段の確定を表せる API を候補 3 の難所に挙げている。先に境界を決めると作り直しになりうる | 121 の候補 3 と同じ設計の中で境界を決める。`logReceivedResponseHeader` と、テスト用の `responseSliceValidatedHookForTesting` の行き先もそこで決める。要求を引けない応答も、署名を検証してから捨てる (検証に落ちれば接続を切る)。先に捨てる形にしても、今のテストは緑のまま通る見込み |
| 候補 8: 転送の要求の所有権の遷移 (`transitionTransferRequest` と補助、589 行) | 次の節 | 候補 7 と、121 の候補 3 |
| 転送の step (`stepWriteTransfer`・`commitWriteTransferRequest`・`admitReadTransferRequest`・`stepReadTransfer`) | 状態の更新と await が交互に並ぶ | 候補 8。その後で、step を「同期の決定」と「await する処理」に分ける |
| 候補 9: 送信待ちの列 (`queuedPostAuthRequests`・`queuedControlSends`・`cancelledBeforeEnqueue`) と sender loop | 送信の経路が 2 本あり (`usesSenderLoop` の分岐)、列の要素が要求の記録を指す。tree を隔離する処理は、列をたどる途中で要求を失敗させ、その処理が同じ列から要求を外しに戻る | 121 が送信の経路を 1 本にした後 |
| 後片付けの intent | cleanup のタイマーの task と identity を、record・pending・tree の intent の 3 か所が持つ | 121 の候補 3 で持ち主を 1 つにする |
| operation の barrier | 状態機械は `SMBOperationLease.swift` に出してある。actor に残る判定は record と `pendingResponses` を読む | 121 の候補 3 |
| wire drain | 期限と Task を record が持つ | 293 の D |
| reader の世代 | 終わり方の判定が `pendingResponses` を読む | 121 の候補 4 (121 の候補 3 の後) |
| credit | 予約の途中に await が何度も入り、その間に要求の状態が変わる | 要求の記録の後に見直す |

要求の記録・後片付けの intent・operation の barrier・wire drain だけで 1,723 行あり、製品のメソッドの 19% にあたる。このうち実際に actor から出せる量は見積もっていない。

### 候補 8 を先に出せない理由

`transitionTransferRequest` と補助 5 つは、要求の record・owner (`SMBTransferRequestOwner`)・window (`SMBTransferWindow`) を組で書き換える。全部が同期で、await が無い。
owner の property を書くのは、このうち 4 つの関数だけ。この規則はソースの字面を読むテスト (`testSourceShapeTransferOwnershipWritesStayInsideCanonicalTransition`) で確かめている。
型へ移せば、owner の側はコンパイラが守れる。record の側は守れない。遷移が書く record の property 13 個のうち 12 個を、遷移の外の関数も書いているため。record の持ち主を変えるのは 121 の候補 3。

- 決まっていること: 106 の設計 (2026-10-12 にユーザーが承認) は、所有の変更を `transitionTransferRequest` に集めると決めている。型へ移しても、遷移の入口は 1 つのまま保つ
- 遷移の後に actor が行うこと: 待ち手を起こす・送信待ちの列から外す・返金を積む・record の回収を試みる
- 遷移が読む actor の値: 断りの遷移 (`.admissionRefusal`・`.admissionRefusalPreparation`) は `cleanupTimeout` を読む。テスト用の hook は遷移の途中の状態を 18 か所で写す
- 遷移の途中で actor の状態に触ること: 始めの遷移 (`.beginPreparing`) は `sessionId` と `security` を読み、record を `activePostAuthRequestRecords` に登録する。終端の遷移 (`.terminalJoin`) は `normalizeActiveRequestRecordAtTerminalJoin` を呼び、`wireFailure` を読んで `treeCreditPreparations` から消す。この正規化の結果を、直後の `closeTransferRetirementReceiptIfReady` が読むので、遷移の後へは回せない。正規化の関数は、transport を閉じる処理からも転送でない要求に対して呼ばれる
- 性能: 106 の計測 (2026-10-14) では、READ の 1 chunk がこの遷移を 16 回通る。その後の変更の後は数え直していない。この関数を入れた commit (`2d3923c`) で、read の throughput は 8.5% 下がり、user CPU は 12.0% 増えた。106 は原因を、遷移ごとの排他アクセスの検査・ARC・enum の payload と読んでいる
- 未計測: 結果を戻り値で返す形は、この費用を増やしうる。遷移ごとのメソッドに分ければ enum の payload の分は減る可能性があるが、入口を 1 つにする 106 の決定を変えることになる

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
- push の後に `bin/ci/verify-agent-push <full-sha>` を回す。候補 2・3・10 のほかは、READ / WRITE の要求や chunk ごとに走る所を変えるので、ほかの変更と混ぜずに push し、20 ペアの性能の測定の値をこの issue に書く
- 一緒に直す文書は、`docs/architecture.md`「レイヤリング」の表と、`docs/coverage.md` の Implementation の列
- `scripts/check-code-coverage.sh` の `SMBClient.swift` の床は 65% で、今の値は 91.33% (`3fc0e7c` の Test の run)。抽出で下回る心配は小さい。出した先のファイルに床を置くかは、候補ごとに決める。候補 1 の 2 ファイルには置いた。候補 2・3 は、移した元のファイルに床が無いので置いていない

### 同じ commit で直す検査

次の検査はソースを文字列で読む。関数を移すと、落ちるか、何も見ないまま緑になる。読む先を直し、検査が守っている形をわざと崩して落ちることを確かめる。

| 候補 | 検査 | 読んでいるもの |
|---|---|---|
| 1 | `testSourceShapeSenderHotPathHasNoNestedTasksOrGlobalExecutorHops` | `requireEncryptionKeyIfDemanded` を関数の区切りに使う |
| 3 | `SMBClientSessionIncarnationShapeTests`・SwiftLint の `no_unscoped_smb_create` | `SMBClientSession.swift` の `liveSession` を読む回数。宛先を開く所の例外の書き方 |
| 5 | `testSourceShapeCleanupLedgerIsMutatedOnlyThroughTransitionFunction`・`testSourceShapeTreeCleanupStatesStayInsideOwnerTransitions` | ledger への書き込み。判定が読むだけなら変更は要らない見込み |
| 7 | `SMBWritePipelineTests.testTransferRefundPumpUsesOneStructuredTaskGroupCoordinator` | `beginWriteTransfer` を区切りに使い、返金の処理の本文を読む |
| 8 | `testSourceShapeTransferOwnershipWritesStayInsideCanonicalTransition`・`testSourceShapeTransferNoTicketCloseUsesCanonicalSynchronousTransition`・`testSourceShapeTreeAdapterAndUnsentReceiptShareTheCanonicalTransition`・`SMBTransferM4Tests.testNoTicketCloseDoesNotCreateReceiptOrStartRetirementPump`・`testActiveRecordRemovalUsesReclaimerAndTerminalJoinNormalization`・`testSourceShapeOnlyJoiningTerminalizersEndTheSessionWithoutJoin` | 遷移の関数と、終端の正規化の関数の名前と本文 |
| 9 | `testSourceShapeTreeAdapterAndUnsentReceiptShareTheCanonicalTransition`・`testSourceShapeSenderHotPathHasNoNestedTasksOrGlobalExecutorHops` | `queuedPostAuthRequests` から外す式。`enqueuePostAuthRequest`・`runSenderLoop`・`sendQueuedControl` の本文 |

候補 2・4・6 が移す名前を文字列で読む検査は見つからなかった。`Tests`・`bin`・`scripts`・`.swiftlint.yml`・`test`・`.github`・`docs` を、移す関数の名前で探した。

## 受け入れ条件

どの候補にも次の 3 つを当てる。

- 既存のテストが上の表の読む先を除いて変更なしで緑になる
- 出した型だけを使うテストがあり、規則を 1 つ壊すと落ちる
- `verify-agent-push` の Test / E2E / Performance が緑になる

候補 1〜3 は 3 つとも満たした (2026-12-23、`14f30bd`)。候補ごとの条件は次のとおり。

- [x] 候補 1: 断った接続が credential を手放すことと、署名の準備が済むことを、抽出の前の commit で固定してある。交渉の結果の持ち主が 1 つで、`SMBSessionHandshake` は送受信と await をしない
- [x] 候補 2: 選択肢を 1 つ足すときに、再帰の引数と再帰の呼び出しを直さない。download が skip を知らせる 2 つの場合のテストを、抽出の前の commit で足してある
- [x] 候補 3: 宛先を確定するか捨てるかを選ぶのが `withUploadTarget` だけになる (捨てる手段は引数で渡す)
- [ ] 候補 5: `SMBSession` が `retirementLedger.treeLifecycle` の中身を、受け入れの判定のために直接読まない
- [ ] 候補 6: 3 つの値を組で渡す呼び出しが無い
- [x] 候補 7 (候補 8 は未着手): 着手の前に、許す性能の低下の幅をここに数字で書き、着手前の master と比べて収まっている。CI の gate (throughput −15%・user CPU +25%) は広く、`2d3923c` の低下も通したので、この判定には使わない
  - 候補 7 の幅 (2026-12-23、着手の前に決めた): 64 KiB を 1 回送るあたりの命令の数が、着手前の master (`fe813c4`) より、READ と WRITE のどちらでも 0.1% を超えて増えない。Linux と macOS の両方で数える。CI の 20 組では、速さの低下が、コードが同じ run に出た幅 (読み取り 3.45%、書き込み 2.43%) に収まる
  - 0.1% にした理由: Linux で同じコードを 2 回 build した差は、READ が 0.002%、WRITE が 0.005% だった。候補 1 の後に見つけて直した低下は、macOS で +0.21% と +0.48% だったので、この幅なら見つかる
- [ ] 候補 8: owner の property を、製品のコードではファイルの外から書けない。`SMBTransferWindowTests.testTransferRetirementReceiptWaitsForSlotReleaseOwnersAndTheReleasedSlot` は property を直接書いて組み合わせを作るので、作り方だけを直す
- [ ] 候補 10: stored property を internal へ広げていない

## 実装の記録 (候補 1〜3、2026-12-23)

テストの無い規則を先の commit で固定してから、挙動を変えない commit で移した。

| 型 | 前の行数 (`4c9b3dd`) | 後の行数 |
|---|---|---|
| `SMBSession` | 11,818 | 11,647 |
| `SMBClient` | 3,048 | 2,759 |
| `SMBClientSession` | 1,700 | 1,583 |

数え方は「型の大きさ」と同じ。出した型は `SMBSessionHandshake` 265 行・`SMBNegotiatedSession` 55 行・`SMBDirectoryTransfer` 211 行・`SMBLocalFileUpload` 70 行。

### 起票時の案から変えた所

- 候補 1: 1 回目の SESSION_SETUP の応答の SessionId を actor に入れる行は、読む処理が無いので消した
- 候補 1: `SMBNegotiatedSession` は値の型にせず、class にした。READ と WRITE が 1 回送るたびに中の値を読むため (「性能」)
- 候補 2: `copyDirectory` と `deleteRecursively` は選択肢の型を共有しない。copy には `resume` が無く、`skipExisting` が `overwrite` より優先される。delete はどちらも取らない
- 候補 3: 開いた接続と TreeId も宛先の型 `SMBUploadTarget` が持つ。再接続した後の接続では、同じ FileId が別のファイルを指しうる (132)。宛先と一緒に渡すので、本体は接続を選ばない
- 候補 3: 「動かさない」とした型のうち、`SMBLocalUploadSource` だけは変えた。読み始める位置を init で決める。155 は「init で seek する案は使えない」と書いたが、308 で resume の照合が init の前へ移ったので使えるようになっていた

### わざと壊して確かめた結果

移した処理を 1 か所ずつ壊し、関係するテストを Linux で回した。

| 対象 | 壊した数 | 落ちるテストが無かった数 | テストを足した後に残った数 |
|---|---|---|---|
| 候補 1 | 39 | 4 | 0 |
| 候補 2 | 69 | 26 | 2 |
| 候補 3 の抽出の前のコード | 37 | 13 以上 | 6 |
| 候補 3 | 34 | 1 | 0 |

- 候補 2 に残った 2 通りは atomic の download に `skipExisting` か `resume` を渡す形。毎回新しい空のディレクトリへ書くので、差が出ない
- 候補 3 の 6 通りの理由は commit「test: ファイル 1 つの upload が断る条件と、進捗を待つ順を固定する」に書いた
- 候補 3 で 1 通り残ったのは、再接続した後の接続へ書く形。宛先の型に接続を持たせ、本体はその接続を使う。本体で `liveSession` を読むと `SMBClientSessionIncarnationShapeTests` が落ちる (3 本目のレビュー)

### 検査

断りの無いものは、Linux の container で回した。

- unit: 全部で 1,521 本。失敗 0、skip 66。skip の内訳は、E2E 58 本、測定用の 7 本、root で動くと成り立たない 1 本。macOS は CI の `build-test` と `macos-15` で 1,513 本を回し、失敗 0、skip 34
- E2E: 12 のプロファイルのうち 11 を手元で回し、失敗は 0。`msdfs` は手元では回せない (リンクの行き先が `127.0.0.1`。180)。CI では 12 とも成功した。性能を直した後も、手元で 2 つ (`smb302-encrypted-required`・`smb311-signing-required`)、CI で 12 とも回し直して成功した
- macOS の暗号と署名: macOS で build した `smbcli` を、8 つのプロファイルの Samba へつないだ。`bin/e2e/smbcli-smoke.sh` と 32 MiB の put / get が、どれも通った。つないだ設定は SMB 3.0.2 の暗号・署名と、SMB 3.1.1 の署名 2 つ・AES-128 / 256 の CCM / GCM
- 行の coverage: 全体で 90.43%。出した型のファイルは、どれも 95% 以上
- lint: `make lint` と `make test-lint-rules` で違反 0。SwiftLint の `unused_declaration` も、204 ファイル全部に当てて 0 件
- 既存のテスト: 抽出の commit で変えたのは、`testSourceShapeSenderHotPathHasNoNestedTasksOrGlobalExecutorHops` が関数の区切りに使う名前の 1 行だけ。`SMBClientSessionIncarnationShapeTests` は、後から別の commit で数え方を直した (3 本目のレビュー)。upload が進捗を待つテストの補助の関数も、固定の時間を待たない形に直した ([0329](0329-retro-extract-domains-from-large-types-2026-12-23.md) の 6)

macOS では、XCTest の E2E を回していない。この Mac には Xcode が無く、`make smoke` が動かない。

### 性能

READ と WRITE の速さに、抽出の前からの低下は残っていない。この測定で否定できるのは、2% を超える低下まで。
抽出の直後は、実行する命令が少し増えていた。原因を直し、抽出の前とほぼ同じ数に戻した (commit「perf: 交渉の結果を class にして、転送の 1 回ごとの写しを無くす」)。

- 原因: 接続の確立を出したときに、大きさの上限 (`maxReadSize`・`maxWriteSize`) を `SMBNegotiatedSession` の中へ移した。READ と WRITE は 1 回送るたびに上限を読む。`SMBNegotiatedSession` は配列を含む struct だったので、整数を 1 つ読むだけでも全体が写されていた
- 直し方: `SMBNegotiatedSession` を `final class` にした。写すのは参照 1 つだけになる。struct に戻すと `testReadingASizeLimitForEachChunkOfATransferCopiesOnlyAReference` が落ちる

64 KiB を 1 回送るあたりの命令の数は次のとおり。CI の Performance と同じ読み書きのループで数えた。

| | 抽出の前 (`94ebcb0`) | 抽出の後 (`8e589ef`) | 直した後 |
|---|---|---|---|
| macOS の READ | 715,353 | 716,841 (+0.21%) | 715,023 (−0.05%) |
| macOS の WRITE | 724,841 | 728,320 (+0.48%) | 724,899 (+0.01%) |
| Linux の READ | 1,080,072 | 1,080,428 (+0.03%) | 1,080,071 (±0.00%) |
| Linux の WRITE | 665,994 | 666,503 (+0.08%) | 666,175 (+0.03%) |

macOS は Swift 6.4 で `proc_pid_rusage` の値 (5 回の中央値)、Linux は Swift 6.2.4 で `valgrind --tool=callgrind` の値 (3 回の中央値)。
数えた範囲は違う。macOS は計測の区間だけ、Linux はプロセスの全部で、応答の準備も含む。
Linux でも計測の区間だけを数え直すと、抽出の後は前より READ が +0.05%、WRITE が +0.06% だった (`bin/linux-test instructions`)。

#### CI の測定

CI の Performance で、2 つの commit を同じ runner で交互に 20 組測った。これを 3 回行った ([1 回目](https://github.com/jiikko/swift-smbee/actions/runs/51226104165)・[2 回目](https://github.com/jiikko/swift-smbee/actions/runs/51235625981)・[3 回目](https://github.com/jiikko/swift-smbee/actions/runs/51239039458))。
値は組ごとの比の平均。かっこの中は 95% 信頼区間と、Holm で補正した p。右端は、測るコードが前後で同じ過去の 16 本の run に出た差の幅。
この表は 0329 で計算し直した。初めは、メモリの最大に、build をした側の 1 組目を入れていた。この組だけ値が大きく、3 回目は符号も逆に出ていた。

| 測ったもの | 1 回目: 抽出の後と前 (`8e589ef` / `94ebcb0`) | 2 回目: 直した後と抽出の後 (`643a3a1` / `8e589ef`) | 3 回目: 直した後と抽出の前 (`643a3a1` / `94ebcb0`) | コードが同じ 16 本の幅 |
|---|---|---|---|---|
| 読み取りの速さ | −4.0% (−5.8〜−2.3、p=0.0011) | +1.7% (+0.4〜+3.1、p=0.15) | −0.5% (−2.0〜+0.9、p=1) | −3.5〜+2.4% |
| 読み取りの user CPU | +3.7% (+1.7〜+5.7、p=0.0060) | −1.4% (−2.7〜−0.2、p=0.27) | +0.0% (−1.1〜+1.2、p=1) | −2.1〜+3.7% |
| 読み取りの system CPU | +5.9% (+1.6〜+10.4、p=0.0331) | −2.4% (−7.7〜+2.6、p=0.78) | +7.0% (+1.2〜+13.2、p=0.20) | −4.9〜+5.1% |
| 書き込みの速さ | −2.8% (−3.9〜−1.7、p=0.0011) | +1.6% (−0.5〜+3.8、p=0.65) | −0.2% (−2.0〜+1.5、p=1) | −2.4〜+1.0% |
| 書き込みの user CPU | +1.9% (+0.1〜+3.8、p=0.0654) | −2.1% (−4.2〜+0.1、p=0.50) | +1.9% (−0.6〜+4.5、p=0.83) | −2.5〜+4.3% |
| 書き込みの system CPU | +5.3% (+3.3〜+7.2、p=0.0007) | −1.2% (−4.6〜+2.1、p=0.78) | −2.7% (−6.2〜+0.9、p=0.83) | −2.8〜+4.0% |
| メモリの最大 | +0.21% (+0.15〜+0.26、p=0.0001) | −0.05% (−0.11〜+0.01、p=0.65) | +0.26% (+0.22〜+0.30、p=0.0000) | −0.05〜+0.08% |

3 回目の速さの中央値は、読み取りが 592.7 → 586.1 MiB/s、書き込みが 340.6 → 335.7 MiB/s。

- 3 回目は、判定の条件を決めてから測った。読み取りが −3.5%、書き込みが −2.4% より悪ければ、原因を調べ続ける。どちらもこれより良かったので、低下は残っていないと判断した。95% 信頼区間の下端は、どちらも −2.0%
- 3 回目の読み取りの system CPU は、コードが同じ run の幅を超えて増えた。user と system の内訳は揺れやすく、system は 1 本の run の中でも 11% ばらつく。合計は 0.9% しかばらつかず、差は +0.5% (−1.1〜+2.1) だった
- 1 回目の低下のうち、増えた命令で説明できるのは 0.5% まで。残りが何だったかは分かっていない。変えていない CMAC の計算も、この run では 1.3% 遅かった
- メモリの最大の行からは、転送のメモリが増えたかどうかは分からない。この値は `swift test` 自身の最大値から始まり、転送のメモリがそれを超えるまで動かない ([0331](0331-ci-peak-memory-gate-reads-the-maximum-of-swift-test.md))
- p だけでは判断できない。コードが同じ 16 本のうち 5 本で、どこかの行が p < 0.05 になった。コードが同じでも run ごとに片側へ偏り、p はその偏りも差に数える。偏りの原因は分かっていない

push の前に手元の Linux の container で測った 20 組では、差が見えなかった (読み取りの速さ +4.1%、95% 信頼区間は −0.8〜+10.3%)。区間が広く、この大きさの差は見分けられない。

### レビュー

抽出の後のコードを、opus のサブエージェントに読み取りだけで攻めさせた。採る前に、どの指摘も実コードで確かめた。

#### 1 本目: 候補 1 と旧実装の差

製品の経路に届く差は無かった。届かない差が 1 件あった。
認証の後に断られた `SMBSession` で続けて `treeConnect` を呼ぶと、SMB 3.0 / 3.0.2 で VALIDATE_NEGOTIATE を省いて TreeId を返していた。
製品の呼び出し元 3 か所は失敗した session を閉じる。どの dialect でも断る形に直した (commit「fix: connect が失敗した session では TREE_CONNECT を送らない」)。

次の 3 つは新旧で同じで、直していない。

- 最終の SESSION_SETUP が成功する前に失敗した接続は、`SMBSession` が解放されるまで credential を持つ。製品の呼び出し元は失敗した session を捨てる
- 最終の応答の SessionId が 0 でも受け入れる
- 最終の応答を受け取った後に transport が閉じても、`connect()` は成功を返しうる。次の要求は `connectionClosed` で失敗する

#### 2 本目: 候補 1 の、壊しても落ちるテストの無い所

壊し方 22 件と、型の誤用 3 件が挙がった。
重い 6 件・中 6 件と、低 10 件のうち 4 件は、壊すとテストが落ちるようにした (commit「test: 接続の確立で、壊しても落ちるテストの無かった所を固定する」)。
低の 1 件は coverage の下限の話で、`scripts/check-code-coverage.sh` に `SMBSessionHandshake.swift` と `SMBNegotiatedSession.swift` を足した。

残る低の 5 件は採らなかった。

- `NegotiateRequest.receive` で署名の方式を設定しない: 提案する方式が AES-CMAC だけなので、結果が変わらない (`SMB311CryptoNegotiation.offeredSigningAlgorithms`)。方式を足すときに、選ばれた方式で署名するテストを足す
- `SPNEGO.unwrapNTLMToken` へ応答の全体を渡す: この関数は `NTLMSSP` の文字列を探し、そこから後ろを全部返す。security buffer は応答の末尾にあるので、結果が変わらない
- 接続の途中の log の行を消す: log の行が出ることは約束していない
- ClientGuid を固定する: 接続ごとに変えることは約束していない。SMB 3.1.1 の hash は salt も含み、salt は毎回変わる (168)
- `SMBSessionSecurityContext.seal` で nonce の番号を進める位置を後ろへ動かす: 封じるのに失敗した要求は送られない。番号が進まなくても、同じ nonce は wire に出ない

型の誤用 3 件も、コードは変えていない。

- 手順の型を stored property に入れて credential を残す・同じ request を 2 回送る: 値の型では止められない。今は `connect` のローカル変数だけが持つ
- 手順の型を文字列にすると、password か session key が出る: 元は `SMBCredential` に秘密を伏せる実装が無いこと。063 の受け入れ条件が扱う

#### 3 本目: 候補 2・3 と旧実装の差

呼び出し側から見える結果・error・送る要求の順・callback の順に、差は見つからなかった。
再帰の判定は、新旧の式を全部の組み合わせで突き合わせて一致した (download 128 通り、upload のファイル 144 通り・ディレクトリ 16 通り)。
挙がった 3 件は、どれも低。

- 直した: `upload` の本体が `liveSession` を読み直しても、`SMBClientSessionIncarnationShapeTests` が落ちなくなっていた。最初の 1 回が `performUpload` へ移り、読み直しても 1 回にしかならない。`performUpload` の呼び出しも 1 回に数える (commit「test: upload の本体が接続を読み直したら、また検査が落ちるようにする」)
- 説明だけ直した: 3 つの `upload` の本体は、`SMBClientSession` の actor の外で動くようになった。`self` を使わない closure なので、actor に入らない。手元のファイルの seek と fstat もここで動く。結果と送る順は変わらず、actor を塞ぐ時間は減る。`withUploadTarget` の説明は「呼び出し側の隔離で実行する」と書いていた
- 直してあった: 003 と 299 が、消えた関数の名前を指していた

再接続の後に失敗した upload が宛先や一時ファイルを残しうることは、新旧で同じ。132 に記録がある。

## 実装の記録 (候補 7、2026-12-23)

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
- 121 が挙げた 3 つの差のうち、`failTransferRequest` の差 (READ は関数に、WRITE は呼び出し元に書いていた) は無くなった。残した差は 2 つ。drain のタイマーの張り直しと、捨てた slot の後の signal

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
- メモリの最大は載せていない。今の測り方では `swift test` 自身の最大値が出る ([0331](0331-ci-peak-memory-gate-reads-the-maximum-of-swift-test.md))

### レビュー

opus のサブエージェント 3 本に、読み取りだけで攻めさせた。観点は、旧実装との振る舞いの差・並行処理と寿命・テストの見落としと設計。
呼び出し側に見える差は見つからなかった。P1 は 0 件。採った指摘は次のとおり。

- drain の期限で終わった転送が `timedOut` を返すことを、READ と WRITE のどちらでも、どのテストも見ていなかった。記録する 2 行のどちらを消しても、テストは全部通った。呼び出し元には `connectionClosed` が届くようになる。`SMBWarningTests` に 2 本を足した
- `settleDrainedTransfer` の後で待つ前の revision を読むと、間に起きた変化を見落としうる。決めたときの revision を戻り値で返す形にした
- WRITE が drain のタイマーを張り直さないことを、固定するテストが無かった。2 本を足した
- `retireWritePrefixWithoutCallback` は WRITE の転送だけを受け取る型に戻した。`recordTransferStop` と `stopTransfer` の違いを 1 行書いた
- `scripts/check-code-coverage.sh` に `SMBTransferSessionState.swift` の下限を足した

採らなかった指摘は 2 件。`isTransferAdmissionBlocked` を使うのは WRITE だけだが、中身は READ にも当てはまるので名前を戻さない。`direction` から command を決める式と、READ 専用・WRITE 専用のテスト用の hook を 1 つにするのは、この commit では行わない。

### 残した差

次の 2 つは、どちらかに揃えても困る場面が見つかっていない。揃えるなら、挙動を変える commit として分ける。

- drain のタイマー: WRITE の規則 (期限が同じか早ければ張り直さない) に揃えられる。READ の 2 本のテストが、張り直すことを前提にしている (`testEarlyFinalDoesNotShortenAnotherReadDrainDeadline`・`testProductionReadDrainTimerUsesTheFixedDeadlineAfterALateFailure`)
- 捨てた slot の signal: READ から消しても、WRITE に足しても、落ちるテストは無い

## 反証レビュー (2026-12-23)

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

次の 3 つは確かめていない。

- 候補 7 の形がコンパイルを通るか (候補 3 の形は通った) → 通った
- 候補 4 の「先に捨てても、今のテストは緑のまま通る」という見込み
- 候補 9 で、sender loop を抜けた後の列に転送の要素が残りうるか

## 判断が要ること

どれも候補 1〜3 の後でよい。

答え (2026-12-23): 1 と 3 を、この順で始めてよいかとユーザーに聞いた。返事は 0329 を指した「これもやっといて」だった。聞いた 2 つも進めてよいという返事と読み、そう伝えて始めた。2 は推奨どおり、始めない。

1. 候補 7 (read と write の写しを 1 つにする) を、転送に機能を足すのを待たずに進めるか
   - 進める (推奨): 止め方・drain・終端の規則が 1 か所になる。121 の 2026-12-18 の決定を変える。chunk ごとに走る処理を変えるので、性能を測り、遅くなったら戻す
   - 進めない: この規則を直すときは、今までどおり read と write の 2 か所を直す
2. 121 の候補 3 (1 つの要求の状態を 1 つの型に持たせる) を、機能を足すのを待たずに始めるか
   - 始める: `SMBSession` を大きく薄くする道が開く。候補 4・8・9、293 の B〜D、後片付けの intent が続けられる。受信と送信のすべての要求が通る経路の作り替えで、この issue のどの候補よりも危険が大きい
   - 待つ (推奨): `SMBSession` から出るのは、今すぐ出せる候補の 4% ほどと候補 7 の分に留まる。候補 1〜3 と 7 を終え、性能の測り方が固まってから決め直す
3. 候補 10 (SMB コマンドを別のファイルへ移す) を行うか
   - 行う (推奨): READ / WRITE と CHANGE_NOTIFY のほかは、コマンドを足す・直す変更が `SMBClient.swift` を開かずに済む。`SMBSession` の行数は変わらない。送受信までする internal の関数が 1 つ増える
   - 行わない: コマンドの変更は今までどおり `SMBClient.swift` で行う

## 関連

- [121](pending/121-refactor-smbsession-state-collaborators.md): `SMBSession` の状態を struct へ出す計画。121 の候補 1・2 は済み、3・4 と転送の engine は保留
- [293](pending/293-refactor-smbsession-send-cleanup-duplicated-rules.md): 送信と後片付けの経路の写し。残りの B・C・D は 121 の候補 3 と一緒に寄せる
- [299](pending/299-perf-upload-directory-resume-stats-each-file.md): 再帰の upload の照合を速くする案。候補 2 と同じ関数を触る
- [288](done/288-design-audit-smbee-sources-2026-12-17.md)・[136](done/136-chore-responsibility-audit-low-findings-and-rejections.md)・[146](done/146-chore-duplication-audit-low-findings-and-rejections.md): 却下した案と、再提起の条件
- [291](done/291-refactor-extract-watch-reconnect-policy.md)・[134](done/134-refactor-dfs-resolution-embedded-in-one-shot-client.md)・[290](done/290-refactor-isolate-local-download-installation.md): 規則だけを外へ出した前例
- [192](done/192-design-overwrite-upload-truncates-destination-before-transfer-succeeds.md): `SMBUploadTarget` を作った issue
- [126](done/126-perf-library-recursive-transfer-reconnects-per-file.md): 再帰の本体を移さなかった決定
- [106](done/106-feat-unsent-request-retirement-primitive.md): 転送の遷移の性能の記録
- [102](done/102-task-architecture-review-2026-10-01.md)・[119](done/119-refactor-split-smbclient-and-test-monoliths.md): ファイルを分けるだけの分割の結論

## 関連ファイル

- `Sources/SMBee/SMBClient.swift` (`actor SMBSession` と転送の `extension SMBSession`)
- `Sources/SMBee/SMBTransferSessionState.swift` (転送の状態・record・owner)
- `Sources/SMBee/SMBResourceRetirementLedger.swift`・`Sources/SMBee/SMBSessionCrypto.swift` (出した型の前例)
- `Sources/SMBee/SMBClientAPI.swift`・`Sources/SMBee/SMBClientSession.swift`・`Sources/SMBee/SMBLocalTransferHelpers.swift` (再帰転送)
- `Sources/SMBee/SMBUploadTarget.swift`・`Sources/SMBee/SMBSession+Operations.swift` (upload と copy)

## 進捗

- [x] 候補を探し、順位を付けた。反証レビュー 3 本の指摘を反映した (2026-12-23)
- [x] 候補 1・2・3 を出した (2026-12-23。「実装の記録」)
- [ ] 候補 5・6: 1〜3 と一緒には行わなかった。どちらも得るものが小さい。5 は tree を閉じる間の要求の断り方を、6 は log や warning の出し方を、次に変えるときに行う
- [x] 候補 7 を出した (2026-12-23。「実装の記録 (候補 7)」)
- [ ] 候補 10 を行う (判断 3 の答え)。121 の候補 3 は始めない
