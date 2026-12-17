# 279 (bug): credit の付与を待つ経路で、WRITE の supplier が古い残高 0 を読んで 1 credit に縮める

起票日: 2026-12-17

## 概要

276 の修正は付与が待たない経路だけを塞いだ。付与を待つ経路 (`await creditWindow.grant`) で同じ窓が残る。
