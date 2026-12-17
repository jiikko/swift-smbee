# 147 chore: polymorphism 監査 (2026-12-05) の発見と、外した候補の記録

起票日: 2026-12-05
関連: [121](pending/121-refactor-smbsession-state-collaborators.md), [130](done/130-design-cli-only-types-in-library-public-api.md), [139](done/139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [146](146-chore-duplication-audit-low-findings-and-rejections.md), [136](136-chore-responsibility-audit-low-findings-and-rejections.md), [131](done/131-chore-design-audit-low-findings-and-rejections.md)

## 概要

2026-12-05 の polymorphism 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の全数勘定を記録する。
統合の結果は high 0・medium 1・low 10・除外 1・評価の対立 3。今すぐ直す不具合は無く、構造を変える候補は「次にその箇所を触るときに行う」扱いにした。例外は待たずにできる 2 件 (low-3 の写しの削除と low-10 のテストの追加) で、どちらも後に済んだ (下の各項)。個別の issue は起こしていない。
監査は 123〜146 を読んだ上で回した。エラーの分類は 139、転送の停止の優先度と変更通知の語は 146、署名のラベルと completionTarget は 121 と重なるので、出し直していない。
→ 2026-12-12 (codex のレビュー): 本文で重なりを確かめられるのは、139 のエラーの分類・146 の転送の停止の優先度・121 の候補 1 (`logNegotiatePerf` の署名の accessor) だけ。`completionTarget` は 121・146 の本文に無く、146 の変更通知の項は offset と名前の decode の話で、語の扱いではない。

この issue は low の記録なので、opus の反証レビューは通していない (issue 運用の規約の「low は自己レビュー」)。main が grep で確かめた事実は、項ごとに書いた。

## 発見 (着手する条件つき)

### D1: dialect の規則が、生の UInt16 の比較で散っている (medium。評価が割れた)

- 所在 (main が `grep` で確かめた): `SMBClient.swift` に `result.dialect == SMBNegotiateConstants.dialect311` などの比較が 5 か所 (2026-12-12 の HEAD: `connect`・`logNegotiatePerf`・`validateNegotiateAfterTreeConnect`・`verifyFinalSessionSetupResponse`・テスト用の口 `installPerformanceSigningStateForTesting`。監査はテスト用の口を除いた 6 か所 (全ファイル) と数えた)、`SMBSessionCrypto.swift` に 1 か所、`SMBNegotiate.swift` に 1 か所
- connect は `SMBDialect` を最小の dialect の判定 (`securityPolicy.minimumDialect` との比較) に使うが、その後の 3.1.1 と 3.0.x の分岐は生の `UInt16` で書いている。
  `SMBDialect` は wire の値からの init を持つが、wire の値や 3.0.x / 3.1.1 の性質を返す property は無い (2026-12-12 に codex のレビューで確かめた)
- `SMBNegotiateCodec.authenticatedUnsupportedMessage` の文 (`SMB 3.x (3.0, 3.0.2, or 3.1.1)`) にも一覧が書かれている。`probeDialects` と `authenticatedDialects` の部分集合の関係を固定するテストが無い (どちらも監査の指摘。未確認)
- 壊れ方: 新しい dialect を `authenticatedDialects` と `SMBDialect` に足し、生の値の分岐を直し忘れると、その dialect は知らせなしに 3.0.x の枝に入る (compile は止めない)。
  一覧に足していない値は、connect が分岐より前に `supportsAuthenticatedConnection` で断るので、分岐までは届かない
- 寄せ先: `SMBDialect` に wire の値と性質の property を、全部の case を並べる switch で持たせる。最初は 3.0.x と 3.1.1 を分ける property 1 つに留める。
  `authenticatedDialects` を `allCases` から作るなら、NEGOTIATE で提示する順が enum の宣言の順に結び付くので、順を assert するテストを同じ commit に入れる
- **着手する条件**: 新しい dialect を足すか、SMB 2.x の認証を入れると決めたとき (2026-12-12 に改めた。前は「negotiate か鍵の導出を次に触るとき (121 の中)」だったが、121 の鍵の導出の作業 (817d5d9。12-04 で、監査はその後のコードを見た) は済み、監査の後に `SMBNegotiate.swift` を変えた 2aff1e7 (181) もこの項を扱わなかった。集合が閉じているうちは、negotiate を触るたびに動かす理由が弱い)。それまでは動かさない (MS-SMB2 に 3.1.1 より後の dialect は無く、集合が増える根拠が弱い)。wire に触るので smoke が要る

### D1: 資格情報の種別 (password・ntHash・anonymous) が Bool と Optional の組で表されている (low)

- 所在: `SMBCredential` (`NTLM.swift`) は `password: String`・`ntHash: [UInt8]?`・`isAnonymous: Bool` を public の stored property で持つ (main が確かめた)。種別の分岐は 9 か所 (監査の数え。`NTLM.makeType3`・`ntowfv2(credential:)`・`SMBClient.swift` の init・connect・`validateNegotiateAfterTreeConnect`・`negotiatedSecurity`・`SMBDfsReferralCache.Key.init`。main は数え直していない)
- 壊れ方: 種別を足すと、DFS の cache の鍵の「それ以外は password」に入る。公開の `SMBNegotiatedSecurity.isAnonymous` は false になり、利用者から区別できない
- 寄せ先: internal の `SMBCredential.Kind`。分岐の優先の順は今と同じ (anonymous → ntHash → password) にする
- **着手する条件**: 063 の手順 2 (新しい資格情報の表現) と同時。先回りしない。connect と SESSION_SETUP に触るので smoke が要る
- 待たずに入れられるテスト: anonymous の鍵が、domain と user が空の password の鍵と重ならないこと → 2026-12-11 に足した (下の進捗)

### D1: `TransferVerifyMode` の switch が `verifyTransfer` と `verifyRemoteCopyPair` にある (low。評価が割れた)

- 所在: `Sources/smbcli/SMBCLI.swift` (2 関数の実在は main が確かめた)。`default` が無いので、mode を足すと compile error で止まる
- 寄せるなら: 端点ごとの指紋 (size か SHA-256) を返す関数を mode の側に置く。size の確認は、download はリモートの stat が先、upload はローカルの size が先なので、失敗のときに先に出る error の順が変わる。hash の経路を並列にしない (接続の数が変わる)
- **着手する条件**: 130 か 136 で検証のコードを動かすとき。挙動を変えない単独の commit にする
- 解消済み (監査の指摘の「待たずに消せる写し」): `verifyLocalRemoteHash` が `remoteHashForVerify` の本体を写している → 解消済みだった (下の進捗。203 の e39d252 で reader へ寄せた)

### D4: 署名の algorithm に `logLabel` が無い (low。評価が割れた)

- 所在: `SMBClient.swift` の `logNegotiatePerf` の三項演算子と、テスト用の口 (`"AES-CMAC"` / `"AES-GMAC"`。main が確かめた)。暗号の enum は `logLabel` を持つので、形が揃っていない
- テスト用の口の `"AES-CMAC"` は `SMBeePerformanceRegressionTests` が assert するので、値は変えない (`"AES-GMAC"` を assert するテストは無い)
- **着手する条件**: 署名のログか algorithm を次に触るとき (2026-12-12 に改めた。前の「署名の経路を次に触る commit」は、監査の後の 201 (be6a9ab。最後の SESSION_SETUP の署名) で来たが扱わなかった。ラベルは署名のログに閉じた話なので、ログか algorithm に絞る)

### D4: CMAC の backend の `#if` が `SMBSessionSecurityContext` に 3 か所ある (low)

- 所在: `SMBSessionCrypto.swift` の `signingCMACContext` まわり (監査の指摘。main は未確認)。`AESCMAC.Context` は `canImport(CryptoExtras) && !canImport(CommonCrypto)` のときだけある
- 寄せるなら「Context の無い backend では sign の速い経路が無いこと」を `AESCMAC.swift` の側に閉じるだけにする
- **着手する条件**: どの issue でも、`SMBSessionSecurityContext` の署名の鍵・algorithm・CMAC の Context の持ち方を変えるとき (監査 (2026-12-05) より後の変更のこと。型と署名の処理を移した d91ca6e・da7dc48 は 12-04 で、監査はその後のコードを見た。2026-12-12 に「121 で型を触るとき」から改めた。監査の後の e48ec33 (186) は setter の名前を `…ForTesting` に変えただけで、持ち方は変えていないので、この条件は来ていない)。hot path なので Performance の gate と smoke が要る

## 外した候補 (再提起するなら、ここに書いた条件を満たすこと)

- **signingKey・signingAlgorithm・signingCMACContext を enum 1 つにまとめる**: 3 か所の `#if` を直すのに要らない構造の変更で、algorithm を足すたびに case と準備の処理が増え、hot path の性能を測り直すことになる。再提起の条件: 3 つ目の署名の algorithm を足すとき
- **`AESCMAC.Context` を全部の backend に作る** (監査の統合の数えでは、除外は上の 1 件だけ。これは CMAC の項で採らなかった案の理由): CommonCrypto の側は鍵を持つだけの Context になり、性能の得が無いまま hot path を触る

## 評価が割れた点

1. **dialect を候補に数えるか**: 数える (6〜7 か所に同じ規則があり、`SMBDialect` は最小の dialect の判定には使われるが、その後の dialect ごとの分岐では使われていない。3.1.1 は後から足された) / 数えない (集合が閉じている。SMB 2.1 の認証は docs/coverage.md で対象外で、connect の guard が先に断る)。上のとおり、着手する条件つきの記録にした
2. **`TransferVerifyMode` を寄せる価値**: ある (mode を足すときに触る場所が 1 か所になる) / 無い (2 つの switch は同じファイルにあり (約 90 行離れている)、hash を足したときも同じファイルの中で済んだ)
3. **署名のラベルを件数に入れるか**: 入れる (`logNegotiatePerf` の三項演算子は、case を足しても compile error にならず `cmac` と出す。`wireValue` とテスト用の口の switch は網羅しているので、そちらは compile が止める) / 入れない (集合が閉じていて、表示の値)

## 攻めて見つからなかった範囲

監査のエージェントは、担当したファイルごとに「候補あり / なし / 未読」を返した。統合の出力には未読の一覧が含まれていない。統合の出力 (`tmp/audit-20261204/polymorphism-integrated.md`) は git の外の tmp に残っているが、エージェントごとの読んだ範囲の表は残っていない (2026-12-12 に確かめた)。
D2 (届かない arm) と D3 (種別の表の書き漏れ) の発見は 0 件だった。次の polymorphism 監査は、種別ごとの値の表 (Dictionary・配列) を探したかを最初に確かめること。

## 記録の監査から移したもの (2026-12-10)

資格情報の種別 (D1) を触るときに一緒に扱う:
- [163](done/163-chore-entry-parity-audit-low-findings-and-rejections.md): password の読み方が入口で違う。stdin は前後の CR / LF を落とし、env は落とさない。TTY の `getpass` は長い入力を切り詰めうる (macOS で未実測)。
  正規化を 1 つの関数にする。`getpass` を自前の termios に替える案は、シグナルで抜けたときに echo を戻す後始末が要るので、`readpassphrase(3)` と比べてから
- [163](done/163-chore-entry-parity-audit-low-findings-and-rejections.md): 空の username を anonymous に読み替える判断が CLI の `makeCredential` にしか無い。実サーバが空の username をどう扱うかは未確認
- [169](done/169-chore-security-audit-low-findings-and-rejections.md) の記録 2: `--nt-hash` の値と URL の中の password が argv に載り、`ps` や shell の履歴から読める (`AuthOptions` / `makeCredential`、`SMBURLParser`)。
  `--nt-hash` の help と README に書き、`SMB_NT_HASH` か stdin を勧める。`--nt-hash-stdin` を足すか・URL の password を受けたときに stderr へ警告を出すかは判断が要る。
  URL の password を断る変更は done/161 の方向とぶつかるので採らない

## 進捗

- [x] 着手する条件が来た項目から扱う (この issue は記録)。2026-12-17 にユーザー指示「これらを対応して」で次のとおり決着して閉じた
  - 署名の `logLabel` (D4): 入れた。`SMBSessionSigningAlgorithm.logLabel` (`cmac`・`gmac`) を足し、`logNegotiatePerf` の三項演算子を置き換えた。ログに出る値は同じ。テスト用の口 (`performanceSigningStateForTesting`) の `"AES-CMAC"` は `SMBeePerformanceRegressionTests` が assert するので変えていない。
    テストは足していない (ログの値は変わらず、algorithm を足すと `default` の無い switch が compile で止める)
  - dialect の比較 (D1)・資格情報の種別 (D1)・`TransferVerifyMode` の switch (D1)・CMAC の `#if` (D4): 着手する条件と寄せ先を、それぞれコードの直近のコメントへ移した (`SMBDialect` の直前 (`SMBSecurityPolicy.swift`)・`SMBCredential` の直前 (`NTLM.swift`)・`TransferVerifyMode` の直前 (`SMBCLI.swift`)・`SMBSessionSecurityContext.signingKey` の下 (`SMBSessionCrypto.swift`))。
    コメントに書いた dialect の比較の場所は、`dialect30x` / `dialect311` を参照する箇所を `git grep` で数え直した (SMBClient.swift の connect・logNegotiatePerf・validateNegotiateAfterTreeConnect・verifyFinalSessionSetupResponse と、テスト用の口 1 か所。SMBSessionCrypto.swift 1・SMBNegotiate.swift 4)
  - 「記録の監査から移したもの」の 3 件 (163 の password の読み方・空の username、169 の argv): 資格情報の種別と一緒に扱うので、063 の本文へ移した
  - 「外した候補」(署名の 3 つを enum 1 つにまとめる) は、CMAC の `#if` のコメントに再提起の条件 (3 つ目の署名の algorithm) を書いた
- [x] 待たずに入れられる 2 つ (2026-12-11):
  - anonymous の鍵のテスト: `SMBIoctlCodecTests.testDfsReferralCacheKeySeparatesCredentialIdentities` に、anonymous と、user と domain が空の password の資格情報で鍵が分かれることを足した。
    `SMBDfsReferralCache.Key` の anonymous の枝を外す変異で red (Linux)
  - `verifyLocalRemoteHash` の写し: 解消済みだった。`remoteHashForVerify` は今の Sources と Tests に無く (`grep` で 0 件)、smbcli の `verifyLocalRemoteHash` は
    リモートのハッシュを `RemoteVerifyReader.sha256Hex` (中身は `SMBTransferVerification.remoteSHA256Hex`) から取る。写しは残っていない
- 2026-12-11: 131 は done (L1〜L9 は決着。L8 の残り (DFS の cache のリセットと注入の口・鍵に transport を含まない・鍵が password を持たないので同じ user 名で誤った password の呼び出しにも cache が当たる・向き先の allowlist) は利用者の需要が出たときに新しい issue で扱う)。
  鍵の 2 つは、この issue の資格情報の種別 (D1) と同じ `SMBDfsReferralCache.Key.init` を触る。種別を入れるときに 131 の L8 の鍵の 2 つも一緒に見る (2026-12-12 に codex のレビューの指摘で直した。前は「影響は無い」と書いていた)
- 2026-12-12: codex のレビュー (1 周目) の指摘で、dialect の壊れ方の条件・`SMBDialect` の使われ方・署名のラベルのテストと compile の説明・switch の位置・131 の L8 を直した。
  却下: 「121 の着手する条件は起票の前日 (12-04) の commit で既に来ている」(条件は監査より後の変更を指す。監査は 12-04 の後のコードを見て、それでも残る分岐を記録した。上の D1 の条件にこれを書き足した)
