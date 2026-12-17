# 273 (bug): `mput -r` が NFC と NFD の別の親を作成済みとみなす

調査時点: `master` の `f646f160ea3381f30bf9bef58422ad19738ed72f`。対象は 1 回の `mput -r` で複数ファイルの親を用意する処理。

## 発生条件と影響

- 入力側で同じ階層に `caf\u{E9}` (NFC) と `cafe\u{301}` (NFD) のディレクトリが共存し、どちらにも転送対象がある。ここでは文字の綴りを Swift のエスケープ表記で書いた。
- 転送先が綴りを区別し、後から処理する親がまだない場合、その親への MKDIR が抜ける。子ファイルを開けず途中まででバッチが止まり得る。既存ファイルの破損を観測したわけではない。
- 両方を同じ名前として扱うサーバーでは、別のディレクトリを作れるとは限らない。名前衝突時の判断と上書きの指定は従来どおりサーバーの応答と既存の処理に委ねる。

## 根拠と切り分け

- `Sources/smbcli/BatchCommands.swift` の `localRecursiveBatchGlobEntries` は相対名を組み立て、`MPut.upload` はファイルごとに同じ `RemoteParentDirectoryMaker` を使う。問題は `makeParents(of:)` の確認済み集合が `Set<String>` で、Swift の等価判定が正規等価な別の綴りを区別しないこと。
- 既存の issue 203 は作成・確認を祖先ごとに 1 回に減らす変更。issue 115 が直したのは一覧のページ指紋と名前照合で、今回は CLI で MKDIR を省略する判定。単発の `put --create-dirs` はこの集合をファイル間で使い回さない。
- `Tests/SMBeeTests/SMBCLIAtomicReplaceTests.swift` の `testMPutChecksEachParentSpellingOnceEvenWhenTheServerFoldsNames` はファイルシステムの正規化に依存しないよう、CLI の親作成処理に両表記を直接渡す。模擬 transport に送った CREATE の名前をバイト列で比べる。転送元の列挙からの実行や実サーバーでの結果ではない。
- 修正前の実装では、別名として作れる台本でも、後者の MKDIR が衝突して stat する台本でも、実際の CREATE は「共通の親・NFC」の 2 件だけだった。障害として観測したのはこの要求の欠落まで。転送先での子の作成失敗は上の条件からの予測。

## 修正案・維持する契約

組み立て済みの親パスの UTF-8 バイト列を集合のキーにする。MKDIR が成功したか、名前衝突後に stat でディレクトリと確認できた場合にだけ登録する。同じ綴りの祖先の再確認を抑える。エラーのファイル名、通常ファイルとの衝突時の停止、dry run、上書き・スキップの方針は変えない。

## 完了条件と次のアクション

両表記それぞれに子を 2 件ずつ渡し、共通の親は 1 回、各表記の MKDIR は 1 回ずつ、後者の衝突時だけ同じ綴りで追加の stat が走ることを確かめる。既存の親が通常ファイルである場合の停止も壊さない。単体テスト、lint、コミット後の container Samba smoke、push 後の最終 tip の検証を区別して記録する。

## 修正と検証 (2026-12-17)

- 集合を `Set<[UInt8]>` に変えた。通信処理・公開 API・CLI のオプションや出力形式は変更していない。
- 修正前に追加テストだけを走らせた負対照は 2 条件で失敗。修正後の `swift test --filter SMBCLIAtomicReplaceTests` は 11 件すべて成功（skip なし）。`make lint` は違反 0 件。
- Mac の `make test` は調査時の master (1,355 件) と修正後 (1,356 件) の両方で、34 件 skip、2 テストが失敗（3 failures）。`testProductionReadDrainTimerUsesTheFixedDeadlineAfterALateFailure` と `testSupplierWaitsForCreditBeforeChoosingTheNextWriteSize` で、親名の判定とは別の転送テスト。ここでは失敗を成功に数えず、別の修正は混ぜない。
- 続き: この 2 テストの失敗を解消した上で全体の単体テストを再確認する。コミットしたツリーで `make smoke`、push した最終 SHA で `bin/ci/verify-agent-push` の結果を照合する。Samba の標準スモークだけでは双方の表記が同一階層にあるシナリオを証明できない。実機で追加確認する場合は、正規化の違いを残せる隔離した転送元と模擬共有に、片方ずつ別名の空の子ファイルを置く入力を用意する。空の転送先へ `mput -r` し、区別する共有で両ディレクトリと各子を別々に列挙できることを確かめる。同一視する共有でディレクトリ数が 2 になることは要求しない。

## merge と検証 (2026-12-17)

- PR #11 を master へ rebase merge した (commit「fix(smbcli): mputで親を作成済みと判断する際にUnicodeの綴りを区別する (issue 273)」)。merge の前に opus の read-only の反証レビューを通し、止める指摘は無かった
- PR 7 本 (#9〜#15) を積んだ木で、`make lint` (strict) は違反 0、Linux の全 unit は 1,351 件・skip 34・失敗 0。master で落ちていた
  `SMBTransferM4Tests.testProductionReadDrainTimerUsesTheFixedDeadlineAfterALateFailure` と
  `SMBWritePipelineTests.testSupplierWaitsForCreditBeforeChoosingTheNextWriteSize` も、このとき通った (#12 と #14 で直った)
- merge した後の master (51bedac) で、macOS の `swift build` と Linux の E2E 2 プロファイル (smb302-encrypted-required: 117 件・skip 12、
  smb311-signing-required: 99 件・skip 33、どちらも失敗 0) が通った。この Mac では `make smoke` が動かないので、この 2 つで代えた
  (smoke の印は書かない)
- PR の CI のうち macOS の job の一部は runner が付かずに取り消された (issue 278)。`bin/ci/verify-agent-push` は 278 を積んだ後の最終の tip で回す
- レビューの P3 (範囲の外・未確認): `Sources/SMBee/SMBDfsResolver.swift` の `visited` も String の集合で、NFC と NFD の綴りを同じとみなす。DFS の参照の綴りが正規化だけ違う形は起きにくいと見て、ここでは直さない。この判断と再評価の条件は `SMBDfsResolver.resolve` の `visited` の直前のコメントに残した

## 完了 (2026-12-18)

- push した最終の先頭 75abe5b (master) の `bin/ci/verify-agent-push` が rc=0: Test run 50167964725・E2E run 50167964679・Performance run 50167964715 が success、
  性能の regression gate は PASS (監査のセッションが回した。run の結論は gh で確かめた)。この commit はこの issue の変更を含む
