# 209 (bug): withFileLock の body の間に session が閉じても、lock を失ったことが分からず成功を返す

起票日: 2026-12-05

## 概要

`SMBClientSession.withFileLock` は、CREATE と LOCK の後に利用者の `body()` を待つ。この間 operation lease を取らないので、`close()` は body の終わりを待たずに進み、接続が閉じる。
`body()` が戻った後の unlock は `try?`、CLOSE は best-effort なので、失敗は捨てられ、`withFileLock` は body の結果をそのまま返す。
呼び出し側は「lock を持ったまま body が終わった」と読むが、body の後半は lock なしで走っていたことになる。

concurrency 監査 (2026-12-05。forge Minimum+) の発見 (型は K2: 排他の持ち主の寿命)。3 体がコードで確かめた。**実行での再現はしていない**。重さは low と medium に割れた。

[132](../132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md) は同じ帰結を再接続の入口で書いている。こちらは再接続なしで起きる入口 (明示の `close()`・request の timeout や keepalive の失敗で transport が閉じる) を扱う。

## 詳細

### 該当箇所

- `Sources/SMBee/SMBClientSession.swift` の `withFileLock`: `try ensureOpen()` → `session.create(… .byteRangeLock …)` → `session.lock(…)` → `try await body()` → `try? await session.lock(… .unlock …)` → `await session.bestEffortClose(…)` → `return result`
- operation lease を取るのは `SMBClientSession.withTree` と `SMBClientTreeSession` の操作だけ (`acquireOperationLease` の呼び出しは `Sources/SMBee` に 3 か所。`withFileLock` には無い)
- `close(onEvent:)` は `closeFacade` で lease の持ち主を待つが、lease の無い `withFileLock` の body は待つ対象に入らない

### 発火条件

1. Task 1 が `withFileLock(path:…) { 長い処理 }` を呼び、body に入る
2. body の間に、Task 2 が同じ session の `close()` を呼ぶ (または request の timeout・keepalive の ECHO の失敗で transport が閉じる)
3. サーバは lock を外す。明示の `close()` では `SMBSession.disconnect(treeId:)` が TREE_DISCONNECT → LOGOFF を送ってから transport を閉じるので、仕様の上では TREE_DISCONNECT の時点で open と一緒に lock が消える (MS-SMB2 3.3.5.7。条番号は反証レビューの報告で、自分では条文を引いていない)。transport が切れる入口では接続断の時点。**Samba でいつ外れるかは測っていない**
4. body は、自分の処理が SMB の要求を出さない限り、接続が閉じたことを知らずに最後まで走る
5. unlock と CLOSE は失敗するが捨てられ、`withFileLock` は body の結果を返す

body が同じ session で要求を出していれば、その要求が error になるので body の中で分かる。分からないのは、body が別の資源 (ローカルのファイル・別の session) を触っているとき。

例外: `withFileLock` を `withTree` の body の中から呼んだ場合は、外側の親の lease があるので、明示の `close()` は body を待つ (timeout・keepalive の失敗の入口は待たない)。

## 対応方針

API の契約の変更なので **ユーザー判断**。132 の対応方針 2 (body の間に接続が替わったことを呼び出し側へ返すか) と一緒に決める。

| 案 | 何が起きるか | 今の挙動から失われるもの・懸念 |
|---|---|---|
| 1. body の後で、lock を取った接続がまだ生きているかを確かめ、失っていたら専用の error (`lockLost` など) を投げる | 呼び出し側が、lock なしで走った可能性を知る | body の副作用は既に起きている。サーバが lock を外した時刻は分からない (SMB に fencing token は無い)。今は成功が返る呼び出しが error になる |
| 2. `withFileLock` を operation lease の中で走らせ、`close()` を body の終わりまで待たせる | 明示の `close()` では lock が保たれる | body が長いと barrier の上限 (`client_close_operation_barrier_timeout`) で transport が閉じられ、同じ問題が残る。timeout・keepalive の失敗の入口は防げない。監査の 1 体は非推奨 |
| 3. 実装は変えず、DocC に「接続が切れた時点で lock は失われ、`withFileLock` はそれを知らせない」と書く | 契約が実装と一致する | 呼び出し側が知る手段は無いまま |

推奨は 1 (3 体が支持)。1 を採っても 3 の DocC は書く。

テスト: fake の transport で、body の中で `close()` と request の timeout を起こし、`withFileLock` が成功を返さないこと (案 1)、または `close()` が body を待つこと (案 2) を assert する。直しを外す変異で赤を見る。

## 関連

- [132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md](../132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md): 再接続の入口。対応方針 2 と一緒に決める
- [208-bug-concurrent-session-close-returns-before-cleanup-finishes.md](208-bug-concurrent-session-close-returns-before-cleanup-finishes.md): `close()` の合流の窓
- [187-design-library-has-no-always-on-warn-sink-for-swallowed-failures.md](187-design-library-has-no-always-on-warn-sink-for-swallowed-failures.md): `withFileLock` の UNLOCK の失敗 2 か所を、捨てる失敗として挙げている。案 1・3 と範囲が重なる
- [174-chore-resource-leaks-audit-low-findings-and-rejections.md](../174-chore-resource-leaks-audit-low-findings-and-rejections.md): `bestEffortClose` が CLOSE の失敗を残さない件の記録

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

崩せなかった主張: lease を取らないこと、`close()` が body を待たないこと、失敗を捨てる流れ、`acquireOperationLease` の 3 か所、132 との分担。直した記述: lock が消える時点 (明示の close では TREE_DISCONNECT)、`withTree` の中から呼んだときの例外、187・174 との重なり。

## 進捗

- [x] 方針の決定 (2026-12-09、opus の反証を経た判断を任された): 案 1 を、「生きているか」を UNLOCK の結果で決める形で採る。`isWireLive` や session の世代で見る形は、明示の `close()` が wire の生きている間に TREE_DISCONNECT を送るので、body の後の確認が「生きている」と読んでもサーバは lock を外している (競合する)。同じ FileId への UNLOCK の成功は、open と lock が body の間残ったことを示し、TREE_DISCONNECT・LOGOFF・transport の断はどれも UNLOCK を失敗させる
  - body が error を投げたら、その error を返す (`lockLost` で上書きしない)。body の取り消しも上書きしない
  - 既知の誤り: UNLOCK 自体の timeout・取り消しは、lock が body の間保たれていても `lockLost` と報告する。132 が (session, treeId) を最初に控えるまで、再接続の後の新しい接続へ送った UNLOCK が別の handle の FileId と重なると成功と読む (重なりは起きにくい)
  - `SMBError` に case を足すのは 0.x では許される (`docs/api-stability.md` の「New cases may be added during 0.x」、利用者は `@unknown default`)。成功が error に変わるので、同じ文書の変更の表に行を足す
  - 132 は 209 を決めていない (132 の方針 2 は `withFileLock` が接続の替わりを知らせるかを開けたまま)。案 1 は 132 の (session, treeId) を最初に控える直しと噛み合う
- 実装で決定から変えた 2 点 (2026-12-09):
  - error は新しい case `lockLost` を足さず、既にある `SMBError.cleanupFailed(resource: .file(treeId:fileId:), underlying: "UNLOCK: …")` にした。`withTree` が body の成功の後に後片付けの失敗を `cleanupFailed` で投げるのと同じ形で、case を足さないので利用者の switch も変わらない。成功が error に変わるので、`docs/api-stability.md` の変更の表には行を足した
  - UNLOCK が取り消されたときは `CancellationError` を投げる (結果を返さない)。lock が保たれたかは分からないので、決定の「成功を返さない」に合わせた。UNLOCK の timeout も同じく `cleanupFailed` になる (決定に書いた既知の誤り)
- [x] 回帰テスト (2026-12-09、SMBWarningTests): body が成功して UNLOCK が失敗 → `cleanupFailed(.file)` で warn なし (`testFailedUnlockAfterASuccessfulLockBodyThrowsCleanupFailed`。前の `testFailedUnlockAfterTheLockBodyIsReported` を置き換えた)、body の中で session を `close()` → `cleanupFailed` (`testSessionClosedDuringTheLockBodyThrowsCleanupFailed`)、body が throw → body の error と `unlock_failed` の warn (`testFailedUnlockAfterAThrowingLockBodyKeepsTheBodyErrorAndIsReported`)、body の中で取り消し → `CancellationError` (`testCancellationAfterTheLockBodyDoesNotReturnTheResult`)。3 回続けて緑
  - 変異: UNLOCK の失敗を捨てる (前の形) → 前の 2 本が赤。取り消しで結果を返す → 取り消しのテストが赤
- [x] 実装・DocC・smoke (2026-12-09): `SMBSession.unlockAfterLockedBody` が失敗を返し、`bestEffortUnlock` と UNLOCK の送信を `unlockFailure` で共有する。`withFileLock` の doc・DocC の ErrorsAndCancellation・`docs/api-stability.md` の表を書いた。全体 1196 本 (skip 31) 失敗 0 (Linux container)、E2E smb302-encrypted-required・smb311-signing-required 失敗 0 (取り消しの扱いを直す前)、make lint rc=0、macOS の swift build rc=0
- 実装の反証レビュー (2026-12-09、opus の read-only 1 体が 2e3cd83 を読んだ):
  - P2 (採った): `withFileLock` は body の後に `session` と `treeId` を読み直していた。body の間の再接続で新しい接続へ古い FileId の UNLOCK が出て、新しい接続で同じ FileId が別の open を指せばその lock を外して成功し、lock なしの body を成功と返す (Samba は FileId がランダムで起きにくいが、macOS SMBX・Windows は測っていない)。lock を取る前に控えた組へ UNLOCK と CLOSE を送るよう直し、body の中で `reconnectForTesting` を呼ぶ `testReconnectDuringTheLockBodyThrowsCleanupFailed` を足した。控えを外す変異で赤 (結果が返り、UNLOCK と CLOSE が新しい接続へ出る)
  - P3 (記録): `testSessionClosedDuringTheLockBodyThrowsCleanupFailed` は、close の後に何も送られず (`readerLifecycle.activeGeneration == nil`) 手元で失敗する経路を見る。wire が生きている間に TREE_DISCONNECT が通り、サーバが UNLOCK を断る経路は、UNLOCK を `accessDenied` で断るテストが代わりに見る
  - P3 (記録): 取り消しのテストでは UNLOCK は送られず (送る前の取り消しの確認で止まる)、CLOSE が出ることは確かめていない。`bestEffortClose` は取り消しから切り離されているので CLOSE は出る
  - P3 (記録・決定の既知の誤りの範囲): body が戻った後、UNLOCK の前に `close()`・request の timeout・keepalive の失敗が来ると、body の間は lock が保たれていても `cleanupFailed` になる
  - P3 (記録): UNLOCK の transport の断・timeout は `underlying` の文にしか残らず、`cleanupFailed` は接続の断として分類されない。`withTree` の後片付けの失敗と同じ扱いで、「lock を失ったかもしれない」は DocC と api-stability の表に書いた
  - 崩せなかった: `SMB2Lock.decodeResponse` は署名・暗号の経路でも status を見る。`.byteRangeLock` は durable handle を求めない。`cleanupFailed(.tree)` だけを前提にした分岐は無い (`SMBErrorDescription`・`SMBFailureKind`・`isReconnectable`)。`smbcli lock` は exit code 5。E2E の `withFileLock` は body の間 open が残るので UNLOCK は通る
  - 未確認: 長さ 0 の lock の UNLOCK を Samba が受けるか (ライブラリは長さ 0 を許し、CLI は断る)
- 直した後: 全体 1197 本 (skip 31) 失敗 0 (Linux container)、E2E smb302-encrypted-required・smb311-signing-required 失敗 0、make lint rc=0、macOS の swift build rc=0
- [x] CI (2026-12-09): `bin/ci/verify-agent-push` が f251df2 (この issue の commit を含む tip) で rc=0
- [x] サーバが接続断で lock を外す時点を Samba で測る (2026-12-09): E2E `testLockIsReleasedWhenTheHolderSessionGoesAwayInsideTheBody` を足した。body の中で holder の session を `close()` した後と、`reconnectForTesting` で古い transport を TREE_DISCONNECT なしで閉じた後に、別の session が同じ範囲を取れるまでを 100 ms 刻み・100 回まで試す。Samba (smb302-encrypted-required) ではどちらも 1 回目の試行で取れた (close の後 5 ms、接続断の後 7 ms)。どちらの場合も `withFileLock` は `cleanupFailed` を投げる。macOS SMBX・Windows は測っていない
- 187 で継続 (2026-12-06): `withFileLock` の UNLOCK の失敗は `unlock_failed` の警告に出るようになった (wire が先に切れていれば出さない)
