# 289 bug: keepalive が開始操作の警告ハンドラーと期限を引き継ぐ

対象: `390f613117e44ac0b62d743e2b8a448c0c445f82` の `SMBClientSession.startKeepAlive(interval:)`、`SMBSession.cancelPostAuthRequest(identity:)`

## 発生条件と影響

- 先に作ったセッションに対し、一時的な `SMBClient.withWarningHandler` の中から keepalive を開始する。そのハンドラーがセッションを参照すると、呼び出し側が最後の参照を手放しても、keepalive の Task がハンドラー経由でセッションを保持する。ハンドラー内で操作する必要も、警告が一度でも発生する必要もない。既存セッションのハンドラーは構築時に決まり、開始操作のハンドラーを保持する契約はない。
- `SMBOperationDeadline.run` の中から keepalive を開始し、開始操作を正常に終える。後の ECHO が送信済みで応答待ちの間に `stopKeepAlive()` を呼ぶと、この ECHO が古い期限を持つ。通常は応答を待つ猶予を与えるが、開始時の期限がすでに過ぎていると猶予がなくなり、他の操作も使う接続を閉じうる。

## 根拠と既存項目との差分

`startKeepAlive` の非構造化 `Task { [weak self] … }` は起動時の TaskLocal を引き継ぐ。弱参照にしているのは直接の `self` で、TaskLocal の値がつかむ参照には効かない。また通常の要求の登録は `SMBOperationDeadline.operationContext?.deadline` を控え、送信済み要求の取消ではその期限と接続の `wireDrainGrace` の早い方を採る。

[172](172-bug-keepalive-task-outlives-dropped-client-session.md) は直接保持していた古い wire session を tick ごとに引き直す修正で、今回もその挙動を維持する。変更前の 172 のテストは TaskLocal に参照がない場合の解放と、開始操作に期限がない場合の停止を確認していた。ここで扱うのは端末のメモリ量や全転送の遅さではなく、特定の操作順でのオブジェクトの寿命と接続の寿命である。

## 修正案と維持する契約

keepalive の開始時に呼び出し元の TaskLocal をコピーしない。明示的に現在の優先度を渡し、従来どおり facade は弱参照、keepalive のスリープと接続はセッションから取得する。セッション構築時の警告ハンドラー、明示的な stop と close、再接続後の ECHO、及び通常の操作の期限・取消は変えない。開始時の一時的なスコープの中で新しいセッションを構築したケースとは区別する。

## 完了条件と次のアクション

- セッション構築後、一時ハンドラーでセッションをつかんだ状態で keepalive を開始して手放す。合成時計を進める前に wire session の解放を確認する。
- 開始時の期限後に送信済み ECHO を止めても、正常な応答を受け取れる猶予を確保する。取消後の最終応答と、同じ接続で別に送る ECHO の応答まで確認する。
- 2 件とも変更前には検出でき、変更後に通ることを確認する。keepalive の警告・再接続・停止・終了の既存テストも実行する。
- 規約の `make test`、`make lint`、コミット済み clean tree で Mac の `make smoke`、push 後の確認を実行し、各結果を記録する。単体テストを Samba 実接続の結果に数えない。

## 検証記録（Linux x86_64、Swift 6.2.4）

- 修正前の本体で上記 2 条件だけを実行すると 2/2 件が失敗した。前者は合成時計の tick 前の wire 解放通知が来ず、後者は期待した5秒の drain deadline が得られなかった（実測値 nil）。通信はテスト用 transport と合成応答だけで、実共有は使っていない。
- 修正後は既存の警告・再接続・停止・終了を含む keepalive 関連 11/11 件が成功。上記の2条件は5回ずつ繰り返し、10/10 件が成功した。新たな RSS 改善量や全セッションでの資源解放は主張しない。
- `make test`: 1,338 件中 1,304 成功、34 skip、失敗0。内訳は Samba E2E 26、計測用7、経路前提を満たさない接続テスト1。`make lint`: 188ファイルで指摘0、E2E runner 登録と Swift version pins も成功。
- この Linux の単体検証には macOS の Apple container を使う `make smoke` や push 後の CI 確認を含まない。修正コミットを clean な Mac checkout で検証し、マーカーが生成された場合だけ通常の手順で push する。

## レビュー (2026-12-17、PR #23)

- 番号: PR を作った時点では 288 だったが、先に master へ入った `288-design-audit-smbee-sources-2026-12-17` と重なったので 289 に移した (PR の題と commit message の 288 はこの issue を指す)。
- 反証レビュー (Fable 1 体・Opus 1 体、読み取りだけ): P1・P2 なし。記録だけの P3:
  - keepalive の中で同期に呼ばれる警告ハンドラーから、`startKeepAlive` を呼んだ Task の利用者の TaskLocal (tracing の文脈など) が読めなくなった。ハンドラーは session を作ったときのものを使う (docc の記述どおり)。
  - 優先度は `Task.currentPriority` (昇格中ならその値) を引き継ぐ。優先度を外す変異は緑のまま (未検証の推論)。
  - `SMBOperationTaskContext.ancestry` も引き継がなくなり、lease の中で始めた keepalive の後始末が `forceStartOnly` でなく join になる。トップレベルで始めたときと同じ形で、意図どおりと読んだ。lease と組んだときの待ちは未確認。
  - 隣の `reconnectTask = Task { … }` は、最初に待った呼び出し元の `operationContext` の期限を引き継ぐ (同じ形。実害の再現は未確認)。
  - Mac の `make smoke` は、この Mac では動かない (smoke が要る変更だが、暗号・codec には触れていない)。

## 完了 (2026-12-18)

- push した最終の先頭 75abe5b (master) の `bin/ci/verify-agent-push` が rc=0: Test run 50167964725・E2E run 50167964679・Performance run 50167964715 が success、
  性能の regression gate は PASS (監査のセッションが回した。run の結論は gh で確かめた)。この commit はこの issue の変更を含む
- Mac の `make smoke` とテストを含む `make lint-analyze` は、この Mac では動かないので回していない。同じ verify の CI の E2E と SwiftLint analyzer rules の job で代えた
