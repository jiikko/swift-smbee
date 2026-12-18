# 283 (refactor): get / put / cp の再帰転送後の照合を切り出し、CLI の実入口で守る

起票日: 2026-12-17

対象: `master` の `9a59bc4844e6a176ce6a388a73a435d2aa18f904`。

## 起票時の状況と影響

[SMBCLI.swift](../../Sources/smbcli/SMBCLI.swift) の `Get.run`、`Put.run`、`Copy.run` はそれぞれ、転送対象の記録、転送後の照合、要約・成功出力をつなぐ。照合側の `verifyRecursiveDownloads` / `verifyRecursiveUploads` / `verifyRecursiveCopies` と、そのセッションの寿命やパスの組み立ても同じファイルにある。CLI の認証、引数、転送本体を変更せず照合だけ直す境界が見えにくい。[136](136-chore-responsibility-audit-low-findings-and-rejections.md) の「転送の検証を次に変えるとき」の具体的な続き。

[272](272-perf-skip-unused-recursive-verification-actions.md) は照合しない場合のバッファを省いた。残った課題は、[既存のテスト](../../Tests/SMBeeTests/SMBCLIVerificationFailureTests.swift) が `Get/Put/Copy.parse` と `RecursiveTransferVerifier.init` を別々に呼ぶだけで、`run()` の一箇所が無条件に recorder を作る退行を捕まえないこと。[203](203-perf-smbcli-verify-and-parent-creation-repeat-connections-and-creates.md) の照合テストには helper を直接呼ぶものもあり、helper の成功から CLI 全経路が照合を呼ぶとは言えない。現在ユーザーの転送が誤ること、または実サーバーで遅いことは、この調査では確認していない。

## 修正案と維持する契約

1. 先に隔離した合成データ・模擬 transport を用い、構文解析済みの `Get/Put/Copy.run()` を検証する。記録なしの経路は、照合用接続がないだけでなく、recorder が作られず action が保存されないことも、小さな呼び出し観測点などで確かめる。
2. テストが守る契約を変えず、転送後の対象の記録、パスの解決、照合の実行順を `smbcli` 内の専用ファイルへ移す。転送の実行、引数、標準出力・標準エラーは各コマンドに残す。local↔remote と remote↔remote を無理に同じ計算にしない。[147](147-chore-polymorphism-audit-findings-and-rejections.md) で見送った mode switch の統合やライブラリ公開 API の変更は行わない。
3. 別途評価: `size/hash` では recorder が保持した action 配列から、上記の各照合関数が対象を `filter` して新しい配列を作る。実入口で順序・kind・遅延接続の契約が守れると分かってから、コマンドに必要な kind のみを蓄える案と比較する。変更前後の論理 action 数・累計割当と、必要なら大きな合成ツリーでのピーク RSS を区別する。速くなるとはまだ言わない。

## 切り出し第1段階（remote reader/session の境界）

再帰照合が使う session の所有、各 `stat` / SHA-256 への期限の適用、transport 切断・時間切れ時の1回だけの再接続、終了時の close を CLI の readback 専用型へ閉じ込める。呼び手への契約はパスを照合する reader とその利用範囲だけにする。action の絞り込み（PR #22）、パス解決、照合順序、成功出力には手を入れない。照合の実コマンド入口から、同じ share の session 利用と「失敗した照合だけ再試行」を確認する。recorder の起動・全3コマンドからの対象選定はこの段階では完了としない。

macOS の `SMBCLIAtomicReplaceTests` で12件が通過。合成の3ファイルを転送する `Put.parse(...).run()` は、照合中に切れた接続を1回だけ作り直し、2番目のファイルの照合だけを再試行して3番目を同じ接続で照合する。転送は繰り返さず、置き換えた接続では tree disconnect / logoff まで行う。この段階のテストで実 NAS・性能は測定していない。

## 完了条件・次のアクション

- 3 コマンドで `--verify none`・`--dry-run`・`size/hash` を照合対象の action の有無に応じて確認する。最低限、実際に完了した項目だけを元の順で読み戻し、skip/ディレクトリは照合しない。照合先を入れ替える、照合呼び出しを落とす、無条件 recorder 化の負対照のうち、各契約に対応するものが実入口のテストで赤になること。
- 同じ share の照合セッション再利用と、transport の切断・時間切れ時に失敗した remote stat または SHA-256 読み戻しの呼び出しだけを新しいセッションで一度再試行する挙動、[224](224-bug-smbcli-url-errors-exit-1-and-verify-mismatch-exits-2.md) の exit code / `--continue-on-error`、成功 JSON の出力順を変えない。不一致が出ても転送済みデータの rollback を約束する機能に変えない。
- まず入口テストを作る。構造変更と配列の最適化は分離できる。必要な lint / unit と、変更に応じた smoke をそれぞれ最終コミットで確認する。

## 部分対応: 再帰照合の対象選択

`390f613117e44ac0b62d743e2b8a448c0c445f82` では、再帰 get / put / cp の照合で recorder の配列とは別に、該当 kind の action 配列を一つ作っていた。ここでは recorder 自体を変更せず、スナップショットから対象を元の順で読む。対象ゼロのときに照合用の接続を開かないこと、先頭不一致で止まる・不一致を集約する動作は従来通り。最初の対象を見つけるまでの述語は空判定と反復で再評価されるので、CPU 時間が常に減るとは言わない。

- 局所計測: Linux x86_64、Swift 6.2.0 `-O`、10 万件すべて download、生成したパスを持つ実際の `SMBRecursiveAction` 配列から、旧／新の選択と `verifyEach` で全件の相対パスの UTF-8 長を加算。旧／新各 20 プロセスを AB/BA 順で比較し、全件の合計は毎回 4,188,890。プロセスのピーク RSS（`VmHWM`）の中央値は 42,428 → 38,632 KiB、ペア差の中央値は −3,804 KiB（ペア bootstrap 95% 区間 −3,900〜−3,562 KiB、両側符号検定 p = 0.00000191、指標は一つ）。配列全体の保持は残る。ネットワーク／実ファイルの I/O は計測していないので、実転送の速度やピーク RSS の予測値ではない。
- 入口試験: 合成転送が成功した後、別の模擬セッションが異なるサイズを返す。解析済みの get / put / cp の run が失敗し、それぞれで照合に使ったリモートパスと接続数を検査する。3 コマンドとも対象を 0 件にする負対照では、各コマンドで本来の不一致を取りこぼし、接続数とパスも期待に反した。実サーバーやすべてのモードを検証したことにはしない。
- この段階では未完了とした。当時の範囲は照合開始後の二重配列のみ。`--verify none` / `--dry-run` で recorder が作られないことを 3 コマンドの実入口で検出すること、照合責務の切り出し、実サーバーでの包括的な測定は別の確認とする。
- PR #22 の反証レビュー (2026-12-17、Fable 1 体・Opus 1 体、読み取りだけ): P1・P2 なし。記録だけの P3: `.lazy` を配列の `filter` に戻してもテストは緑のまま (メモリの主張は上の局所計測だけが支える。計測の harness は repo に無く再現できない) /
  対象 0 件で接続しないテストは upload と copy だけで、`verifyRecursiveDownloads` の `guard !downloads.isEmpty` を外す変異を捕まえるテストがあるかは未確認。
- PR #27 の反証レビュー (2026-12-17、Fable 1 体、読み取りだけ): P1・P2 なし。master と合わせた木でも #22 の `.lazy.filter` と `some Sequence`、対象 0 件で接続しない guard は残る。
  新しいテストは master に合わせた木の Linux で通った (16 件、失敗 0)。記録だけの P3: 移したときに、再試行がある理由 (大きいローカルのファイルを hash している間に NAS が idle の session を切る) のコメントが消え、`issues/done/203` にだけ残る /
  投げた誤り・取り消しで session を閉じること、hash の経路、get / cp、2 回目の切断を再試行しないことは、テストに無い (前から)。

## 完了: 照合責務と CLI の実入口（2026-12-18）

- 基点 `049edc06d60c5fdb4eed8fc8b761ab26a5c0bd12`。
  [専用ファイル](../../Sources/smbcli/TransferVerification.swift) に転送対象の記録、相対パスの解決、照合順序・エラーの扱いを移した。
  転送と出力は get / put / cp に残し、再接続とセッションの close は #27 の reader のまま。ライブラリの公開 API は変えていない。
- [.none の場合、factory は記録用オブジェクトを生成する前に戻る](../../Sources/smbcli/TransferVerification.swift)。
  [入口試験](../../Tests/SMBeeTests/SMBCLIRecursiveVerificationEntryTests.swift) は各コマンドの parse と run を通す。
  通常・明示 none・dry-run では recorder の生成 0 回で、転送の 1 接続のみ。size / hash の対象 0 件は recorder を作っても照合用接続がない。
  hash は同じサイズで内容だけ違う upload を含め、別の接続が返した内容・開いたパス・実際の READ を確認する。
  size は 2 件の完了ファイルの順序と、途中の skip・ディレクトリを読み戻さないことを 3 経路で確かめた。
- 負対照は一つずつ戻す: 無効時に recorder を生成して捨てる、cp で source の代わりに destination を読む、
  get の照合対象を取り落とす、get の空集合でも照合用接続を開く。それぞれ対象の入口試験が失敗することを確認。
  公開 NAS や実ファイルは使用していない。ここで示したのは照合契約であり、実転送の性能改善を主張しない。

## merge の前の反証レビューと CI の修正 (2026-12-18、opus、PR #32)

- CI の test-registration-coverage が落ちていた: ソースを読む検査 (`scripts/check-test-discovery.sh` の `TEST_CLASS_BASES`) が、新しい中間の基底
  `SMBCLIScriptedTransferTestCase` を知らなかった (Linux の `--list-tests` には 21 件とも出ていた)。基底を一覧に足し、自己テストにその基底のクラスが
  一覧から消えたら落ちる場面を足した (commit「ci: test discovery の検査が SMBCLIScriptedTransferTestCase のクラスも…」)。基底を外すとその場面が落ちることを確かめた
- 移したコードの前後の差: 壊せなかった (照合の順・文言・exit code・`--verify none` / `--dry-run` の経路が同じ)。失ったカバレッジは無い
- P3 (受け入れた): `TransferVerification.swift` の先頭のコメントは `verifyTransfer` と `verifyRemoteCopyPair` を分けたままにすると結論を変えたが、
  その判断はこの issue に無い。`--dry-run` に固有の recorder の退行を見る assert は無い (今は `--dry-run` が必ず mode `.none` になる)。
  `didCreate` は verifier を作ったことだけを見て、別の配列に action を溜める形は見ない
- squash で merge (e0f773c)
