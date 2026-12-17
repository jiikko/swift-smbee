# 268 (test): tree の facade と lease の後始末を、本番の close の経路ごとに件数で確かめる

起票日: 2026-12-17

## 概要

155 (encapsulation 監査) の記録だけの項を、155 を閉じるために移した。本文は 155 の記録 (2026-12-12 の codex のレビューで直したもの) のまま。

「close の後に facade と lease が 0 件」の assert は総数を見るだけなので、session ごと捨てる経路では壊しても落ちない可能性がある。
152 で足した順序のテスト (`SMBTreeFacadeRegistrationTests`。155 の記録は 180 と書いていたが、足した commit は 152 の 199e03d) は `SMBOperationLifecycle` のイベントのモデルを検査するもので、本番の close の経路ごとのテストではない。
152 も、本番の 3 つの登録箇所のうちテストが捕まえるのは 1 か所と記録している。

## 対応方針

- 本番の close の経路 (tree の close・親の session の close・session ごと捨てる経路) ごとに、facade と lease の期待の件数を書き分けたテストを置く
- 各経路の後始末を外す変異を当て、その経路のテストだけが赤になることを確かめる

## 関連

- [155](done/155-chore-encapsulation-audit-low-findings-and-rejections.md)・[152](done/152-refactor-facade-lease-procedure-assembled-by-callers.md)

## 進捗

- [ ] 経路ごとのテストを置く
