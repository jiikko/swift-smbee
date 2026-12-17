# 283 (refactor): get / put / cp の再帰転送後の照合を切り出し、CLI の実入口で守る

起票日: 2026-12-17

対象: `master` の `9a59bc4844e6a176ce6a388a73a435d2aa18f904`。

## 現状と影響

[SMBCLI.swift](../Sources/smbcli/SMBCLI.swift) の `Get.run`、`Put.run`、`Copy.run` はそれぞれ、転送対象の記録、転送後の照合、要約・成功出力をつなぐ。照合側の `verifyRecursiveDownloads` / `verifyRecursiveUploads` / `verifyRecursiveCopies` と、そのセッションの寿命やパスの組み立ても同じファイルにある。CLI の認証、引数、転送本体を変更せず照合だけ直す境界が見えにくい。[136](done/136-chore-responsibility-audit-low-findings-and-rejections.md) の「転送の検証を次に変えるとき」の具体的な続き。

[272](272-perf-skip-unused-recursive-verification-actions.md) は照合しない場合のバッファを省いた。残った課題は、[既存のテスト](../Tests/SMBeeTests/SMBCLIVerificationFailureTests.swift) が `Get/Put/Copy.parse` と `RecursiveTransferVerifier.init` を別々に呼ぶだけで、`run()` の一箇所が無条件に recorder を作る退行を捕まえないこと。[203](done/203-perf-smbcli-verify-and-parent-creation-repeat-connections-and-creates.md) の照合テストには helper を直接呼ぶものもあり、helper の成功から CLI 全経路が照合を呼ぶとは言えない。現在ユーザーの転送が誤ること、または実サーバーで遅いことは、この調査では確認していない。

## 修正案と維持する契約

1. 先に隔離した合成データ・模擬 transport を用い、構文解析済みの `Get/Put/Copy.run()` を検証する。記録なしの経路は、照合用接続がないだけでなく、recorder が作られず action が保存されないことも、小さな呼び出し観測点などで確かめる。
2. テストが守る契約を変えず、転送後の対象の記録、パスの解決、照合の実行順を `smbcli` 内の専用ファイルへ移す。転送の実行、引数、標準出力・標準エラーは各コマンドに残す。local↔remote と remote↔remote を無理に同じ計算にしない。[147](done/147-chore-polymorphism-audit-findings-and-rejections.md) で見送った mode switch の統合やライブラリ公開 API の変更は行わない。
3. 別途評価: `size/hash` では recorder が保持した action 配列から、上記の各照合関数が対象を `filter` して新しい配列を作る。実入口で順序・kind・遅延接続の契約が守れると分かってから、コマンドに必要な kind のみを蓄える案と比較する。変更前後の論理 action 数・累計割当と、必要なら大きな合成ツリーでのピーク RSS を区別する。速くなるとはまだ言わない。

## 切り出し第1段階（remote reader/session の境界）

再帰照合が使う session の所有、各 `stat` / SHA-256 への期限の適用、transport 切断・時間切れ時の1回だけの再接続、終了時の close を CLI の readback 専用型へ閉じ込める。呼び手への契約はパスを照合する reader とその利用範囲だけにする。action の絞り込み（PR #22）、パス解決、照合順序、成功出力には手を入れない。照合の実コマンド入口から、同じ share の session 利用と「失敗した照合だけ再試行」を確認する。recorder の起動・全3コマンドからの対象選定はこの段階では完了としない。

macOS の `SMBCLIAtomicReplaceTests` で12件が通過。合成の3ファイルを転送する `Put.parse(...).run()` は、照合中に切れた接続を1回だけ作り直し、2番目のファイルの照合だけを再試行して3番目を同じ接続で照合する。転送は繰り返さず、置き換えた接続では tree disconnect / logoff まで行う。この段階のテストで実 NAS・性能は測定していない。

## 完了条件・次のアクション

- 3 コマンドで `--verify none`・`--dry-run`・`size/hash` を照合対象の action の有無に応じて確認する。最低限、実際に完了した項目だけを元の順で読み戻し、skip/ディレクトリは照合しない。照合先を入れ替える、照合呼び出しを落とす、無条件 recorder 化の負対照のうち、各契約に対応するものが実入口のテストで赤になること。
- 同じ share の照合セッション再利用と、transport の切断・時間切れ時に失敗した remote stat または SHA-256 読み戻しの呼び出しだけを新しいセッションで一度再試行する挙動、[224](done/224-bug-smbcli-url-errors-exit-1-and-verify-mismatch-exits-2.md) の exit code / `--continue-on-error`、成功 JSON の出力順を変えない。不一致が出ても転送済みデータの rollback を約束する機能に変えない。
- まず入口テストを作る。構造変更と配列の最適化は分離できる。必要な lint / unit と、変更に応じた smoke をそれぞれ最終コミットで確認する。
