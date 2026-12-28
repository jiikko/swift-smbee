# 0332 (refactor): 接続の確立・ディレクトリの再帰転送・ファイル 1 つの upload を型に出す (0326 の候補 1〜3)

起票日: 2026-12-23

## 概要

`SMBSession` の接続の確立、`SMBClient` のディレクトリの再帰転送、`SMBClientSession` のファイル 1 つの upload を、それぞれ型に出した (2026-12-23)。
親は [0326](0326-refactor-extract-domains-from-large-types.md)。型の大きさの計測・候補を選んだ理由・共通の進め方と受け入れ条件は、親に書いてある。

## 案

「いまの形」は、抽出の前のコードを指す。

### 候補 1: 接続の確立 (`SMBSession` → `SMBNegotiatedSession`・`SMBSessionHandshake`)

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

### 候補 2: ディレクトリの再帰転送 (`SMBClient` → `SMBDirectoryTransfer`)

いまの形: `downloadDirectoryRecursive` (引数 18) と `uploadDirectoryRecursive` (引数 17) が、下のディレクトリへ入るたびに overwrite・continueOnError・skipExisting・resume・dryRun・include・exclude・進捗・失敗の集計を渡し直す。
呼び出しは `SMBClient.downloadDirectory` → `SMBClientSession.downloadDirectory` → `SMBClient.downloadDirectoryRecursive` と、2 つの型の間を往復する (upload も同じ)。
12-04 以降に `SMBClient` のディレクトリの操作を変えた commit は 22 (うち単独 10) あり、この型の中でいちばん多い。このうち再帰の 2 関数と補助を変えたのは 16 (単独 6)。

出すと、選択肢を 1 つ足すときに、再帰の引数と再帰の呼び出しを直さなくて済む。`SMBClientSession` から `SMBClient` へ戻る呼び出しも、再帰の分は無くなる。
`if let actionReporter { await actionReporter.report(onAction, action: …) }` の組も、知らせる関数 1 つにまとまる。

- 出すもの: 選択肢をまとめた値の型と、ディレクトリをたどる型。再帰専用の `remoteResumeTarget`・`existingLocalFileSize`・`createDirectoryIfNeeded` も移す。`localFileSize` は `downloadCore` の resume も使うので、共通の補助として残す
- 保つこと (download の判定の順): 名前の検査 → reparse point (skip を知らせる) → exclude → resume の大きさの比較 → skipExisting → include
- 保つこと (upload の判定の順): 名前と symlink の検査 (列挙の `smbLocalDirectoryChildren` の中) → exclude → include → resume の照合 → 転送の後の同名の失敗による skipExisting。ディレクトリの skipExisting は、再帰の先頭で見る (→ [0351](0351-bug-smbcli-put-creates-remote-directory-before-checking-local-source.md) から、手元の一覧と名前の検査が先)
- 先に足すテスト: exclude に当たる reparse point と、include に当たらない既存のファイルについて、download が skip を知らせること。include / exclude を渡す今のテストは dry run だけで、この順を変えても落ちない
- 順の統一は、146 が「この 3 つの判定のどれかを次に変えるとき」と決めているので、この抽出に混ぜない
- 保つこと (include): include はファイルにだけ当て、ディレクトリには当てずに入る
- 保つこと (executor): `onAction` は、転送では専用の直列の executor、copy と delete では session の executor で呼ぶ。再帰の本体は actor の外で走らせ、手元のファイルの読み書きで actor を止めない
- 入れないもの: 再帰の `copyDirectory` (引数 14) と `deleteRecursively` (引数 9)。引数の渡し直しは同じ形だが、actor の中で再帰し、順と executor が転送と違う。選択肢の型も共有しない (理由は「実装の記録」)
- 危険: 低
- 126 との違い: 126 は再帰の本体を `SMBSession+Operations.swift` へ移す案を「移しても呼ぶ側が変わるだけで、責務は減らない」として採らなかった。この候補は選択肢と再帰の状態を持つ型を新しく作る
- 一緒に直すコメント: `Sources/smbcli/BatchCommands.swift` が `downloadDirectoryRecursive` を名指ししている
- 299 (pending) の再開の条件は「照合・stat を次に変える変更」。挙動を変えない抽出は当たらない

### 候補 3: ファイル 1 つの upload (`SMBClientSession` → `withUploadTarget`・`SMBLocalFileUpload`)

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

## 同じ commit で直す検査

関数を移すと、落ちるか、何も見ないまま通るようになる検査がある。扱い方は [0326](0326-refactor-extract-domains-from-large-types.md) の「進め方」に書いた。

| 候補 | 検査 | 読んでいるもの |
|---|---|---|
| 1 | `testSourceShapeSenderHotPathHasNoNestedTasksOrGlobalExecutorHops` | `requireEncryptionKeyIfDemanded` を関数の区切りに使う |
| 3 | `SMBClientSessionIncarnationShapeTests`・SwiftLint の `no_unscoped_smb_create` | `SMBClientSession.swift` の `liveSession` を読む回数。宛先を開く所の例外の書き方 |

## 受け入れ条件

[0326](0326-refactor-extract-domains-from-large-types.md) の「受け入れ条件」にある共通の 3 つは、どれも満たした (2026-12-23、`14f30bd`)。候補ごとの条件は次のとおり。

- [x] 候補 1: 断った接続が credential を手放すことと、署名の準備が済むことを、抽出の前の commit で固定してある。交渉の結果の持ち主が 1 つで、`SMBSessionHandshake` は送受信と await をしない
- [x] 候補 2: 選択肢を 1 つ足すときに、再帰の引数と再帰の呼び出しを直さない。download が skip を知らせる 2 つの場合のテストを、抽出の前の commit で足してある
- [x] 候補 3: 宛先を確定するか捨てるかを選ぶのが `withUploadTarget` だけになる (捨てる手段は引数で渡す)

## 実装の記録 (2026-12-23)

テストの無い規則を先の commit で固定してから、挙動を変えない commit で移した。

| 型 | 前の行数 (`4c9b3dd`) | 後の行数 |
|---|---|---|
| `SMBSession` | 11,818 | 11,647 |
| `SMBClient` | 3,048 | 2,759 |
| `SMBClientSession` | 1,700 | 1,583 |

数え方は [0326](0326-refactor-extract-domains-from-large-types.md) の「型の大きさ」と同じ。出した型は `SMBSessionHandshake` 265 行・`SMBNegotiatedSession` 55 行・`SMBDirectoryTransfer` 211 行・`SMBLocalFileUpload` 70 行。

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
- メモリの最大の行からは、転送のメモリが増えたかどうかは分からない。この値は `swift test` 自身の最大値から始まり、転送のメモリがそれを超えるまで動かない ([0331](0331-ci-peak-memory-gate-reads-the-maximum-of-swift-test.md)。2026-12-25 に、この行を表から外した)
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

## 関連

- [299](../pending/299-perf-upload-directory-resume-stats-each-file.md): 再帰の upload の照合を速くする案。候補 2 と同じ関数を触る
- [192](192-design-overwrite-upload-truncates-destination-before-transfer-succeeds.md): `SMBUploadTarget` を作った issue
- [126](126-perf-library-recursive-transfer-reconnects-per-file.md): 再帰の本体を移さなかった決定

## 関連ファイル

- `Sources/SMBee/SMBSessionHandshake.swift`・`Sources/SMBee/SMBNegotiatedSession.swift` (候補 1)
- `Sources/SMBee/SMBDirectoryTransfer.swift`・`Sources/SMBee/SMBClientAPI.swift` (候補 2)
- `Sources/SMBee/SMBLocalFileUpload.swift`・`Sources/SMBee/SMBUploadTarget.swift`・`Sources/SMBee/SMBClientSession.swift`・`Sources/SMBee/SMBLocalTransferHelpers.swift`・`Sources/SMBee/SMBSession+Operations.swift` (候補 3)
