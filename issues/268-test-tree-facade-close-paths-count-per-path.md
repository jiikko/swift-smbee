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

- [x] `bestEffortTreeDisconnect` の 2 つの分岐 (片付けが終わった / 接続が終わった後で用意できない) に件数のテストを置いた
  (commit `test: bestEffortTreeDisconnect の後に、その経路の facade の記録が残らないことを件数で確かめる (issue 268)`)。
  分岐ごとに `retireFacade` を外す変異で、その分岐のテストだけが赤になった
- [x] tree の close の後始末が 2 か所で重なっていることを実測した (2026-12-17、Linux の container の全体のテスト 1346 本)
  - `SMBClientTreeSession.closeReporting` の片付けが終わった分岐の `retireFacade` を外しても緑、`SMBClientSession.withTree` の `closeChild` の `retireFacade` を外しても緑
  - `withTree` で作った tree は、どの経路でも最後に `closeChild` を通るので、片方を外してももう片方が同じ owner を retire する
  - `closeReporting` の側が単独で効くのは、session の close が期限切れになり (`closeBarrierTimeout`)、`withTree` の body がまだ走っている間だけ。
    この間は `performClose` の `closeForParentClose` が child を閉じ、body が終わるまで `closeChild` は走らない
- [ ] 残り: 上の間 (session の close の期限切れの後、body がまだ走っている) に child の facade の記録が残らないことを確かめるテスト。
  `closeReporting` の `retireFacade` を外す変異で赤になるはず (未実測)。どちらかの後始末を外す変更はしない (重なりは 2 経路の守りとして残す)
