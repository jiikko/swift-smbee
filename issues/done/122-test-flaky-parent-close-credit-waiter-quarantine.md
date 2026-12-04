# 122 (test): testPublicParentCloseQuarantinesChildBeforeWaitingForItsCreditWaiter が macOS の CI で時々落ちる

起票日: 2026-12-04

## 概要

対象は `SMBClientCloseReconnectRaceTests.testPublicParentCloseQuarantinesChildBeforeWaitingForItsCreditWaiter`。
817d5d9 の Test（macOS の `build-test`）で 1 回落ちた。
同じ commit の再実行では通った（run 47261477891 の 1 回目と 2 回目）。落ちた assert は次のとおり。

```
SMBClientCloseReconnectRaceTests.swift:1419: XCTAssertEqual failed: ("1") is not equal to ("0") - the child's queued CREATE is retired before parent close waits
```

同じ run の Linux・TSan・ASan・coverage では通っていた。

## 原因

本番の挙動は正しく、テストの数え方が誤っていた。テストは「子の quarantine を準備した」という合図を待つ（`setTreeCleanupIntentPreparedHookForTesting`）。
その後で、credit の待ち手の**総数**が 0 であることを見ていた（`creditWaiterCountForTesting`）。

- 合図は `SMBSession.prepareTreeCleanupIntent` の最後で出る。その前の `creditWindow.cancelWaiters` で、子の CREATE の待ち手は外れている
- 合図の後、子の TREE_DISCONNECT の後片付けが credit を待ち始めうる。テストの session の credit は 0 で、テストは後で `grantCreditsForTesting(2)` を渡して、この TREE_DISCONNECT が送られるのを待つ
- 合図からテストが数えるまでの間に、この待ち手が入ると、総数が 1 になる

## 確かめたこと（2026-12-04、Linux の container、aarch64）

- 元のテストを単独で 300 回回した: 0 回失敗（CI で落ちたのは macOS。手元の macOS には XCTest が無く回せない。
  macOS の CI で同じ待ち手が入ったかは、Linux で再現した経路からの推測）
- 合図から数えるまでの時間を人工的に延ばした: テストの複製に、合図の後に 50ms 待つ行と、待ち手ごとに「tree の後片付けの持ち主か」を出す観測の関数を足した。結果は次の表のとおり

| テスト | 結果 | 数えた時点の待ち手 |
|---|---|---|
| 待たない | 20 回とも通過 | なし |
| 50ms 待つ | 20 回とも 1419 行目で失敗 | 1 つで、tree の後片付け（TREE_DISCONNECT）の持ち主 |

子の CREATE の待ち手は、どちらのテストでも残っていなかった。

## 対応

- `SMBSession.creditWaiterCountExcludingTreeCleanupForTesting()` を足した。tree の後片付けの持ち主（`treeCleanupIntents` の `owner`）の待ち手を除いて数える。
  request の identity を持たない待ち手は除かない
- `SMB2CreditWindow.pendingWaiterRequestIdentitiesForTesting` を足した（待ち手ごとの request の identity）
- 待ち手を先に読み、持ち主を後から読む。間の await で準備された後片付けの持ち主も除外に入る（反証レビューの P3 を採った）
- テストはこの関数で数える。「子の CREATE の待ち手が外れた」というテストの主張は変えていない

直した後に確かめたこと（Linux の container）:

| 確かめたこと | 結果 |
|---|---|
| 直したテストを 20 回 | 20 回とも通過 |
| 合図の後に 50ms 待つテストを 20 回 | 20 回とも通過（直す前は 20 回とも失敗した条件） |
| 本番の `prepareTreeCleanupIntent` で `cancelWaiters` を呼ばない（子の CREATE の待ち手が残る） | 3 回とも、直した assert で失敗 |

## 同じ数え方をする他のテスト

同じファイルの次の 2 本も、合図の後に待ち手の総数を数える。どちらもこの問題には当たらないと判断した。

- `the CLOSE is already admitted before quarantine` を含むテスト: TREE_DISCONNECT の送信と CLOSE の結果の後に数える。
  その時点で新しい待ち手は入らない
- `Tree A quarantine completes its request scan` を含むテスト: hook の中で close を止めたまま数える（`releaseQuarantine.suspend()`）

ほかに、hook の中で後片付けを止めたまま数えるテストが 3 本ある（`resumeCleanup.wait()` が 2 本、`releaseCleanup.suspend()` が 1 本）。止めている間は後片付けが始まらないので、この問題には当たらない。
他のファイルで `creditWaiterCountForTesting` を使うテストは、tree の後片付けの hook も tree の close も使わない（反証レビューの数え）

## 関連

- 121（この失敗を見つけた commit 5 の CI）
- `issues/waiting/013-linux-ci-intermittent-hang.md`（別の形の不安定さ。こちらは止まりで、この issue は assert の失敗）

## 進捗

- [x] テストの修正と、待ち手を分けて数える関数（commit「test: 親の close のテストが、子の TREE_DISCONNECT の credit の待ち手を数えて時々落ちるのを直す」）。Linux unit 934 件 0 failures
- [x] CI（`verify-agent-push`）: 9a69568 の Test / E2E / Performance / Issues の 4 本とも 1 回で通った。Performance の regression gate は PASS
