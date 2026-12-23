# 0325 (retro): 監査 0318 と修正 5 本をまとめて進めたセッションの振り返り

起票日: 2026-12-23

対象: 0318〜0323。

## 踏んだところ

1. **macOS の runner が割り当てられず、CI の確認に約 3 時間かかった**。3fc0e7c の Test は、job が step 0 のまま cancelled になり、6 回目の attempt で通った。`bin/ci/verify-agent-push` は、割り当てられなかった job とテストの失敗を同じ「failure」と出す。見分けと再実行の loop はその場で手で書いた
   - 一般形: CI の結果を待つ道具は、「job が始まらなかった」を「失敗した」と分けて出し、始まらなかったものだけを上限つきで再実行する
   - 切り出し先: `bin/ci/verify-agent-push` に入れる新規 issue の案。機械で止められるか: 道具
2. **unused_import が push の後の CI で初めて見つかり、1 往復した**。テスト込みの analyze はこの Mac で動かない。写しを共通の helper へ寄せて、元のファイルの import が要らなくなった形
   - 一般形: 手元で回せない検査があるなら、その検査が見る種類の変更 (宣言や使用を消した) をしたファイルだけ、push の前に目で見る
   - 切り出し先: memory `lint-analyze-unavailable-on-this-mac` への追記の案。機械で止められるか: 文
3. **container の中の `swift build` が libdispatch の中で落ちる (rc=139) ことが数回あった**。回し直すと通った。原因は調べていない。局所的な事情なので提案はしない

## 残課題

- [x] 1: [0330](../0330-ci-verify-agent-push-tell-unassigned-runner-from-failure.md) に起こした (2026-12-23 ユーザー承認)
- [x] 2: memory `lint-analyze-unavailable-on-this-mac` に足した (2026-12-23 ユーザー承認)
