# 0341 (bug): 接続が終わるのと同時に出した要求が、いつまでも戻らないことがある

起票日: 2026-12-24

関連: [121](121-refactor-smbsession-state-collaborators.md)、[106](done/106-feat-unsent-request-retirement-primitive.md)、[077](done/077-bug-late-operation-after-closetransport-pends-forever.md)、[210](done/210-bug-second-tree-close-fails-during-cleanup-intent-preparation.md)、[013](013-linux-ci-intermittent-hang.md)

## 概要

- 要求を送信の列へ入れるのと同時に接続が終わると、呼び出し元は戻らない。error も受け取らない
- まだ送っていない要求なので、応答の期限 (`requestTimeout`) は始まっていない。task を取り消しても、操作に `timeout:` を付けても戻らない
- 同じ tree を 2 か所から同時に閉じたときの、2 本目の close にも同じ形があった
- 送信の列と session ごとの executor を入れた d085790f (2026-10-10) からある。2 本目の close は、925c0618 (2026-12-09) から

## 起きる条件

- 要求を出した task が、session の executor を優先していない。利用者がふつうに呼ぶ stat・一覧・CREATE・FLUSH と、1 つずつ送る READ / WRITE (先頭だけの読み込み・サーバ側コピーを断られたときのコピーなど) が当たる
- 転送 (書き込みと、ファイル全体の読み込み) の READ / WRITE では起きない。転送は executor を優先する task で動き、応答を待つ continuation も使わない。その前の CREATE と、書き込みの後の FLUSH では起きる
- CLOSE のほとんどと、TREE_DISCONNECT・LOGOFF も、ふつうは executor を優先する task で送るので、起きない。CLOSE を呼び出し元の task で送るのは、mkdir と削除だけ
- 接続の終わり (サーバの切断・受信の失敗・こちらからの切断) が、列に入れる所の 1 周に重なる

| 測り方 (Linux、Swift 6.2.4) | 戻らなかった回数 |
|---|---|
| 切断とほぼ同時に ECHO を出す。release build、executor を優先しない task | 24,000 回のうち 13 回 |
| 同じ。debug build | 24,000 回のうち 7 回 |
| 同じ。executor を優先する task (debug と release) | それぞれ 24,000 回のうち 0 回 |
| `testWatchAutoReconnectResubscribesAfterTransportDisconnect` を debug build で繰り返す | 6,000 回のうち 4 回 (直す前の master)、1 回 (2026-12-19 の commit) |

割り込まれるのは、自前の executor を task の executor としても使う actor を、それを優先しない task から呼んだとき。その場合に割り込まれるかは、標準ライブラリの宣言で決まる。
`SMBSession` と同じ作りの actor の小さなプログラムで、`withCheckedContinuation` を 20,000 回ずつ呼んで測った。executor を優先する task と、ふつうの actor では、どれも 0 回だった。

| build に使ったもの | 割り込まれた回数 |
|---|---|
| Linux、Swift 6.2.4 | 20,000 回 |
| macOS 27、Swift 6.4、SDK 26.5 | 20,000 回 |
| macOS 27、Swift 6.4、SDK 27.0 | 0 回 |

Swift 6.2.4 と SDK 26.5 の `withCheckedContinuation` は、actor を引数に取る async の関数で、表の場合は、呼ぶと session の列に入り直す。`withCheckedThrowingContinuation` の宣言も同じ形で、こちらは測っていない。SDK 27.0 では `nonisolated(nonsending)` に変わり、呼び出し元の上でそのまま走る。
SDK 26.5 で build した macOS のアプリでも起きる、と読める。iOS の SDK は見ていない。`SMBSession` そのものを macOS で動かしても確かめていない。直しは、割り込まれるかどうかに頼らない。

## 原因

`SMBSession.enqueueRequest` は、接続の終わり・tree の後片付け・期限・取り消しを確かめてから、`withCheckedThrowingContinuation` で呼び出し元の continuation を受け取っていた。
この間には何も挟まらないと読んでいて、コメントには、間に待ちを足さないことだけを書いていた。Swift 6.2.4 と macOS の SDK 26.5 では、executor を優先しない task は `withCheckedThrowingContinuation` に入る所で session の列を 1 周譲る。
その 1 周で接続を終わらせる処理が走ると、呼び出し元に答える処理が残らない。

要求を列に足す所は途中で変わったが、どちらの形でも起きる。

- d085790f から (この時の名前は `enqueuePostAuthRequest`。確かめるのは接続の終わりと取り消しだけ): continuation を受け取った後で列に足す。接続を終わらせる処理は、譲った 1 周で列を空にしている。後から足した要求は、送信の loop が送らずに抜けるので、列に残る
- 121 の S4 (2026-12-24) から: 列に足した後で continuation を記録する。接続を終わらせる処理は、譲った 1 周で列の要求に error を返そうとするが、continuation がまだ無いので捨てる

どちらの形でも、落ちた回の記録はこの順に並んでいた。

121 の S1 では、同じ指摘を実験で退けていた。割り込みを積む時点が 1 周遅かった。割り込みの task も actor に入るまでに 1 周かかるので、要求の方が先に continuation を記録していた。
1 周早く積むと、必ず戻らなくなる。

2 本目の close (`prepareTreeCleanupIntent`) は、1 本目の準備中かを確かめてから、待つ人の一覧に自分を足す。その間に 1 本目の準備が終わると、一覧を起こす処理は済んでいる。

## 直し方

- 確かめる・列に足す・呼び出し元を記録する、の 3 つを `admitToQueue` にまとめ、`withCheckedThrowingContinuation` のクロージャの中で呼ぶ。クロージャは同期なので、途中で session の別の処理は走らない
- 断られた要求の後始末は `settleRefusal` に分けた。中身は前と同じで、credit を返してから呼び出し元の error を決める
- 断る条件を 1 つ広げた。前は、期限切れか取り消しのときに断っていた。今は、呼び出し元がもう答えを待っていなければ断る
- 2 本目の close も、クロージャの中で準備中かを確かめ直す
- 製品のコードで、状態を確かめてから continuation を登録する所を全部数えた。上の 2 つのほかに 12 か所ある。10 か所はクロージャの中で確かめ直していて、2 か所はしていなかった。その 2 か所も、別の commit でクロージャの中で確かめる
  - `SMBClientSession.waitForTreeSetupsOrCloseDeadline`: 起こし損ねると、close が期限の 5 秒まで待つ
  - `NWConnectionTransport` の `NWConnectionSendGate.acquire`: 起こし損ねると、送信が次の送信まで待つ。`SMBSession` は 1 つずつ送るので、順番待ちは起きない
  - どちらもふつうの actor で、上の小さなプログラムでは、3 つのどれで build しても割り込まれなかった。今は起きないので、直す前に落ちるテストは無い

採らなかった案:

- 答えを先に受け取ったら取っておき、continuation を記録するときに返す: 要求の状態が 1 つ増える。列にある要求には呼び出し元がいる、と言えなくなる
- 公開の操作を全部、executor を優先する task で動かす: 割り込みは減るが、優先を付け忘れた呼び出しで同じことが起きる。Swift は `await` での割り込みを禁じていない

## 確かめたこと

| 検査 (「macOS」と書いた行のほかは、Linux の Swift 6.2.4) | 結果 |
|---|---|
| 「起きる条件」の表の ECHO を、直した形で同じだけ繰り返す (debug・release、executor を優先する・しない) | 4 通りとも、24,000 回のうち 0 回 |
| `testWatchAutoReconnectResubscribesAfterTransportDisconnect` を 6,000 回 | 0 回 |
| 足したテスト 2 本 (`SMBRequestAdmissionRaceTests`) | 割り込みを 1 周ずつずらして入れる。直す前のコードでは 20 回とも落ち、直した形では 50 回とも通る |
| 全部のテスト | どちらの commit も 1,646 本が通った (skip 66 本) |
| container Samba の E2E (`smb302-encrypted-required`・`smb311-signing-required`) | 2 つとも通った |
| macOS の lint・規則の自己テスト・debug と release の build | 通った |
| macOS の smbcli で、同じ 2 つの Samba と 32 MiB を読み書きする | 2 つとも通った |
| `unused_declaration` | 0 件 |
| 命令の数 (直す前との差、READ / WRITE) | Linux +0.02% / +0.03%、macOS +0.06% / −0.15% |

直したコードを、わざと 9 通りに壊した。落ちなかったのは 1 通り。

- tree の後片付けの確認を、列へ足すときは行わない: 列に入った後でも、断る所が 2 つある。後片付けは始まるときに列を見て、送信の loop は送る直前に確かめ直す。error も、呼び出し元へ返す前に要求の名前に直すので、同じになる (記録が先に片付く順がありうるかは、確かめていない)。この確認は前からあり、残した

足したテストが割り込みを当てられるかも、上の宣言で決まる。SDK 27 で build すると、直す前のコードでも通るはず (確かめていない)。
`.swift-version` を上げたら、確認をクロージャの外へ出した形に壊して、まだ落ちるかを見る。

## 反証の結果

opus の反証を 2 周通した (読み取りだけ)。直しは、2 周とも壊れなかった。

| 周 | 見せたもの | P1 | P2 | P3 |
|---|---|---|---|---|
| 1 | 直しの commit と、この issue | 0 | 1 | 6 |
| 2 | 1 周目の後で書き直した文 | 0 | 1 | 7 |

- 1 周目の P2 は「原因」の誤り。S4 からの形だけを書いていた。2 つの形に分けて直した
- 2 周目の P2 は「起きる条件」の書きすぎ。ふつうの CLOSE でも起きると書いていた
- P3 も全部直した。起きる条件の範囲・測った範囲・直し方の書き漏らしが多い

## 受け入れ条件

- [x] 直す前に落ち、直した後に通るテストがある
- [x] 転送の要求の扱いは変わらない
- [x] 同じ形を SwiftLint の規則 `continuation_closure_without_resume` で止める。直す前のコードに当てると、直した 2 か所を指した。見ない形は、規則のコメントに書いた
- [ ] `verify-agent-push` の Test / E2E / Performance が成功する
