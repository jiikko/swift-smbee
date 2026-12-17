# 269 (test): 本番が使わず、テストだけが検査する写しを機械で見つける

起票日: 2026-12-17

## 概要

186 (dead-code 監査) の記録 11 を、186 を閉じるために移した。本文は 186 の記録のまま。

「本番が使わない写しをテストが検査する」形が 135・143・182・185 で出ている。

## 対応方針

- 案 (a): Sources の private / internal の宣言のうち、参照元が全部 `*ForTesting` の関数の中にあるものを挙げて落とす検査 (意図した差し込み口は理由つきの許可の一覧で持つ)
- 案 (b): テストの target を除いた build のログでもう 1 本 analyze を回す。`dispatchReceivedPacket` のように ForTesting から呼ばれる private を未使用と数えない見込みが高いので、(a) の方が合う
- 採る前に、誤検出の量と CI の時間を測る ([done/083](done/083-ci-swiftlint-analyzer-unused-declaration.md) と同じ手順)。新しい検査なので、入れるときは敵対的レビューを通す

## 関連

- [186](done/186-chore-dead-code-audit-low-findings-and-rejections.md)

## 進捗

- [ ] 誤検出の量と CI の時間を測る
