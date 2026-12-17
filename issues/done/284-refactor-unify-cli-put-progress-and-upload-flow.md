# 284 (refactor): put の --progress を単一ファイル転送の分岐にしない

起票日: 2026-12-17

対象: `master` の `9a59bc4844e6a176ce6a388a73a435d2aa18f904`。

## 事実と影響

[SMBCLI.swift の Put.run](../../Sources/smbcli/SMBCLI.swift) (`Put.run` の `if progress {`) は単一ファイルの `--progress` の有無で、親作成、期限、upload、完了後の照合、成功 JSON をほぼ二重に実装する。選択する upload の引数ラベルも `fileURL:` と `localFile:` で異なる。仮に片方だけ変更してもコンパイラは揃っているかを検査しない。現行の 2 経路が異なる出力を誤って返すことは確認していない。

単一ファイルの `Get.run` は転送本体を一度だけ書き、進捗が必要なときだけ callback を渡す。これと別に、再帰の `Get.run` / `Put.run` は `progressWriter` が nil の場合でも `onProgress` に writer を呼ぶ optional chaining の closure を渡す。表示を必要としない経路にも callback が登録されることは静的に確認したが、スケジュール回数や時間の差は未測定。

## 修正案

- 単一ファイルの `put` に対象を絞り、writer と callback をともに optional にし、親作成から upload、照合までを一度だけ書く。どの upload overload が現在の選択と同じ期限・取消・resume・atomic の契約を持つかを呼び出し先で確かめる。
- 成功なら進捗行を照合・要約・成功 JSON より前に閉じ、失敗・取消なら defer でも閉じる。[227](227-ux-smbcli-progress-line-mixes-with-error-and-json-output.md) の端末出力と NDJSON の境界を維持する。
- 次段階の候補: 再帰 get/put では `--progress` がなければ callback 自体を渡さない。まず模擬 transport で進捗 callback 登録の有無と表示を比較する。CPU や時間を改善すると主張するなら、実転送を含む比較が別途必要。

## 完了条件・次のアクション

- `Put.parse(...).run()` を進捗あり・なしで回し、合成ファイルの bytes、親の作成、操作回数、verify の成功・失敗と終了値が等しい。確認するのは表示の差だけ。resume / atomic / エラー / 取消を既存テストと必要な入口テストで保つ。
- `--json` は進捗を stdout に混入させず、照合不一致では成功を出さない。callback を渡し忘れるか、照合より後に進捗を閉じる負対照を、実際の出力・イベントを見て落とせること。
- まず単一ファイルの対照テストから着手し、再帰の無表示経路は挙動と計測を確認した後に別コミット／別 PR で扱える。[283](../283-refactor-isolate-cli-recursive-readback-verification.md) の read-back の設計変更は混ぜない。

## 対応

- 単一ファイルの `put` を1経路に統合。既存の `localFile:` overload は `fileURL:` に委譲していたため、表示の有無にかかわらず同じ転送処理を呼ぶ。進捗なしなら callback は nil。
- 進捗行を照合の開始前に閉じ、転送が失敗／取り消された場合は defer で閉じる。照合後にだけ成功 JSON を出す。
- `SMBCLIAtomicReplaceTests` は進捗有無×照合一致／不一致で親作成・WRITE の bytes・照合順序と出力を確認し、転送後の rename 競合で進捗行が閉じることも確認する。
- 再帰転送、ライブラリの wire 実装、速度の改善はこの変更の対象外。
- PR #21 の反証レビュー (2026-12-17、Fable 1 体・Opus 1 体、読み取りだけ): P1・P2 なし。記録だけの P3: 完了条件の「取消」で進捗行を閉じるテストは足していない (rename の衝突の失敗だけ) /
  進捗が off のとき callback を nil で渡すことはテストで見ていない (常に callback を渡しても出力だけを見るテストは緑) / stdout と stderr が同じ (`--json 2>&1`) 形はこのテストに無い /
  失敗のテストは throw するので、helper の中の接続数の assert が走らない。
