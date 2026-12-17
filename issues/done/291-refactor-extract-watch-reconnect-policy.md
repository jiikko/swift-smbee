# 291 refactor: watch の再接続判定をセッションの状態管理から分ける

起票日: 2026-12-17

対象: `c0022a2e85d5682931ad76b588cc4cea9cb4c88e` の `SMBClientSession.withChangeNotifications`、`SMBFailureKind`。

## 背景と根拠

持続セッションの actor に、wire の世代と close の所有、CHANGE_NOTIFY の購読ループ、エラー分類と再試行の間隔が同居する。189 (`a9bdec5`) は再接続失敗時の間隔と打ち切りを、265 (`c83a1e7`) は利用側 callback のエラー provenance を、267 (`6d3919b`) は credential provider のエラーの打ち切りを、275 (`63d6a46`) は overflow と再購読の順序を扱った。元の購読を失ったエラーの判定と、再接続を試みて失敗したエラーの判定では `invalidAddress` の結論が異なる。この違いを close/再購読から独立して確認できる境界にする。

## 修正案と維持する契約

- `SMBWatchReconnectPolicy` に、購読の失敗からの再接続可否、再接続そのものの失敗からの再試行可否と待ち時間の計算だけを移す。どの失敗段階を指すかは呼び出し名で分かるようにする。共有分類 `SMBFailureKind` と一回きりの再試行ルールは変更しない。
- actor 側の close/取消、generation・接続・waiting Task の所有、最大試行数との比較・カウンタ更新、warning、利用側 callback の unwrap、再購読と overflow を送る順序を維持する。277 の「再購読で繰り返し落ちる場合」の仕様変更とは混ぜない。

## 完了条件と次のアクション

- `SMBFailureKindTests`／`SMBWatchReconnectBackoffTests` の同じ期待値を移動前後で確認する。watch の close・callback・再接続競合の既存テストは実 API のまま行い、発火順と最終エラーが同じであることを確認する。
- `make lint`、`make lint-analyze`、`make test` と clean な最終ソースの Mac の `make smoke`を実行する。push 後の規定検証と Draft PR に結果を記録する。新しい再接続方式、性能、#277 の解決を主張しない。

## 検証記録

- 同一ソースの Mac `make test`: 1,332成功、34 skip、失敗0。failure分類／watch backoff／close-reconnect競合は68成功、skip・失敗0。`make lint`: 189ファイルで指摘0。
- 3つの判定本体は移動前後で一致し、公開入口の差分は呼び出す名前の3か所だけと確認した。analyzer、MacのSamba 3プロファイル、push後の状況は個別PRの検証欄で追跡する。

## PR #26 の反証レビュー (2026-12-17、Fable 1 体、読み取りだけ)

P1・P2 なし。移した 3 つの関数の本体は、機械で比べて 1 字も違わない。呼び出し元 3 か所は名前を変えただけ。docs/api-stability.md の 189・262・267 の行は挙動を書いていて、今も成り立つ。記録だけの P3:
- `Sources/SMBee/SMBFailureKind.swift` の冒頭のコメントが、もう無い `SMBClientSession.isReconnectable` を指している (`SMBWatchReconnectPolicy.isSubscriptionFailureReconnectable` が正しい)。issue 277 も古い名前 (`reconnectBackoff`・`isReconnectFailureRetryable`) で書かれている。
- テストは名前を変えただけ。呼び出し元で 2 つの判定を取り違える退行は、既存の watch の挙動のテストだけが捕まえる (前と同じ)。
- 完了条件の `make lint-analyze` と Mac の `make smoke` は、この Mac では動かないので未実施。PR の CI は merge の時点で走り切っていない (ユーザー指示 2026-12-17: refactor の PR はレビューで問題が無ければ CI を待たずに merge してよい)。

## 完了 (2026-12-18)

- push した最終の先頭 75abe5b (master) の `bin/ci/verify-agent-push` が rc=0: Test run 50167964725・E2E run 50167964679・Performance run 50167964715 が success、
  性能の regression gate は PASS (監査のセッションが回した。run の結論は gh で確かめた)。この commit はこの issue の変更を含む
- Mac の `make smoke` とテストを含む `make lint-analyze` は、この Mac では動かないので回していない。同じ verify の CI の E2E と SwiftLint analyzer rules の job で代えた
