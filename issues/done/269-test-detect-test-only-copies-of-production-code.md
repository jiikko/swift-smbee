# 269 (test): 本番が使わず、テストだけが検査する写しを機械で見つける

起票日: 2026-12-17

## 概要

186 (dead-code 監査) の記録 11 を、186 を閉じるために移した。本文は 186 の記録のまま。

「本番が使わない写しをテストが検査する」形が 135・143・182・185 で出ている。

## 対応方針

- 案 (a): Sources の private / internal の宣言のうち、参照元が全部 `*ForTesting` の関数の中にあるものを挙げて落とす検査 (意図した差し込み口は理由つきの許可の一覧で持つ)
- 案 (b): テストの target を除いた build のログでもう 1 本 analyze を回す。`dispatchReceivedPacket` のように ForTesting から呼ばれる private を未使用と数えない見込みが高いので、(a) の方が合う
- 採る前に、誤検出の量と CI の時間を測る ([done/083](083-ci-swiftlint-analyzer-unused-declaration.md) と同じ手順)。新しい検査なので、入れるときは敵対的レビューを通す

## 関連

- [186](186-chore-dead-code-audit-low-findings-and-rejections.md)

## 進捗

- [x] 案 (a) の近似を手で測った (2026-12-17)。Sources の公開でない func 1015 個 (`git grep` で宣言を拾い、`ForTesting` と public / open を除いた) について、
  `dupscan refs -format json <名前> Sources` の参照 (テストのファイルを除く) を、囲む関数の名前で分けた。1 個 0.3 秒ほどで、全部で 5 分 45 秒
  - 参照が全部 `*ForTesting` の中: 7 個。`cancelTestingCountWaiter`・`resumeRequestSentWaiterRegistrationCountWaiters`・`waitForPendingWaiterCount`・
    `setAcquisitionHookInstalled`・`setGrantHookInstalled` はテストの差し込み口の部品で、意図したもの。`setSymbolicLinkReparsePoint` と `SMB2CreateRequest.setReparsePoint` は
    FSCTL_SET_REPARSE_POINT を送る本番の形の関数で、テストの準備 (`installSymbolicLinkReparsePointForTesting`) だけが使う
  - Sources の中に参照が無い (テストだけが呼ぶ): 6 個。`enqueue` は executor の要件で runtime が呼ぶ (誤検出)。残りの 5 個は本番が使わない:
    `SMBSession.bestEffortTreeDisconnect` (テストが tree の片付けを起こす口)・`SMB2Create.decodeFileId`・`AESCCM.sealFallback` / `openFallback`・`AESCMAC.pureSwiftAuthenticationCode`
    (暗号の pure Swift の実装。`AESCCMBackendTests` は `AESCCM.seal` の結果と `sealFallback` の結果を並べて比べる。本番の `seal` がこの 2 つを通らずに同じ計算を別に持つのかは未確認)
  - 測っていないもの: func 以外 (型・プロパティ・init)、名前の重なり (同名の別の関数の参照を足して数える)、`ForTesting` で終わらない差し込み口から呼ぶもの
  - 268 では `bestEffortTreeDisconnect` を本番の経路と取り違えてテストを足し、revert した。この形の取り違えを止めるのが 269 の検査の役目になる
- [x] 上の 5 個と 2 個の扱いを決めた (2026-12-17。どれも非公開の宣言で、外の挙動は変わらない)
  - `SMB2Create.decodeFileId`: 消す。テストは本番が使う `decodeOpenedFile` の `fileId` を見る形にする
  - `SMBSession.bestEffortTreeDisconnect`: `bestEffortTreeDisconnectForTesting` に名前を変える (268 の取り違えを名前で止める)
  - `setSymbolicLinkReparsePoint`・`SMB2CreateRequest.setReparsePoint`: そのまま。doc が既に「`installSymbolicLinkReparsePointForTesting` だけが通る」と書いている
  - `AESCCM.sealFallback` / `openFallback`・`AESCMAC.pureSwiftAuthenticationCode`: そのまま。doc が既にテストの oracle だと書いている
- [x] 検査にするか: 足さない (ユーザー決定 2026-12-17: 「足さない (手順を残して閉じる)」。CI の時間を増やさない)
  - 案 (a) の近似は dupscan (dotfiles の道具) を使い、CI には無い。CI で回すなら Swift の構文木を読む道具を repo に足すことになる
  - 案 (b) (製品の target だけの build のログで `unused_declaration` の analyze) は CI の道具だけで回せる。ただし 2026-12-09 の手元の計測で、
    テストからだけ使う宣言が 190 件出た (大半は `*ForTesting` の差し込み口)。`ForTesting` で終わる名前と許す一覧を除いて残りを落とす形になり、
    macOS の build と analyze で 3 分ほど増える (製品の target だけで 56 files・約 3 分)。(a) が拾う「`ForTesting` の中だけから呼ばれる」7 個は拾えない
  - 検査を入れないなら、今回の手順 (dupscan refs で参照を囲む関数の名前で分ける) を監査の手順として残して閉じる
- 次の dead-code の監査で同じ形を探す手順 (上の測り方。2026-12-17 に 5 分 45 秒):
  1. Sources の公開でない func の名前を `git grep` で拾い、`ForTesting` で終わるものと public / open を除く
  2. 名前ごとに `dupscan refs -format json <名前> Sources` を打ち、参照を囲む関数の名前で分ける
  3. 参照が無いもの (テストだけが呼ぶ) と、参照が全部 `*ForTesting` の中にあるものを候補にし、executor の要件 (`enqueue`) のように runtime が呼ぶものを外す
  - この手順は名前の重なり (同名の別の関数)・func 以外の宣言・`ForTesting` で終わらない差し込み口を見ない (上の「測っていないもの」)
