# 127 refactor: makeTransport を渡さないときの transport を作る式が 28 か所に写され、timeout の渡し方が揃わない

起票日: 2026-12-04
関連: [124-bug-one-shot-api-has-no-request-timeout.md](done/124-bug-one-shot-api-has-no-request-timeout.md)

## 概要

利用者が `makeTransport` を渡さないときに使う transport を決める式が、`Sources/SMBee/SMBClientAPI.swift` に 2 つの形で 28 か所ある。`SMBProbe` を入れると 29 か所。中身が揃っていない。

2026-12-04 の design 監査 (forge Minimum+) の発見。

## 詳細

| 形 | 数 | timeout | テスト用の差し替え口 |
|---|---|---|---|
| `SMBClient.resolvedTransportFactory(_:timeout:)` | 1 | `POSIXSocketTransport(timeout:)` に渡す | 見る |
| default 引数の closure `{ SMBTransportTestOverride.factory?() ?? POSIXSocketTransport() }` | 27 (2026-12-04 に `grep -c` で数えた) | **渡さない** | 見る |
| `SMBProbe.swift` の default 引数 `{ POSIXSocketTransport() }` | 1 | 渡さない | **見ない** |

- 27 か所の closure は `credentialProvider:` を取る overload の default 引数。これらの overload は `timeout:` の引数を持たないので、socket の上限なしで作る
- 124 (one-shot の requestTimeout) と組み合わさる: `credentialProvider:` の one-shot には、socket の上限と request の上限の両方が無い。
  `requestTimeout` は request を送り終えてから計時を始めるので、124 を直しても、TCP の接続の段階で止まる経路が残るかを確かめる必要がある
- `SMBTransportTestOverride.factory` は `nonisolated(unsafe) static var` で lock が無い。テストが書き、本番の経路の closure が呼ばれた時点で読む

### 発火条件

- transport の方針を変えるとき (Apple の OS では NWConnection にする・keepalive を足す・socket の上限を入れる)。28 か所のどれかを直し忘れると、overload によって別の transport が使われる。compiler は止めない
- 差し替え口の競合は、今のテストでは起きない (XCTest は直列で、`--parallel` も Swift Testing も使っていない)。テストを並列にしたときに起きうる (未確認リスク)

## 対応方針

1. `SMBClient` に transport を作る関数を 1 つ置き (例: `defaultTransportFactory(timeout:)`)、default 引数の closure・`resolvedTransportFactory`・`SMBProbe` はそれを呼ぶ。引数の型は変えない (docs/api-stability.md の overload の契約に触れない)
2. 差し替え口を読むのは、その 1 か所だけにする
3. `SMBProbe` も差し替え口を通ることをテストで確かめる
4. 差し替え口の守り方 (`Mutex` か `@TaskLocal` か) は、テストを並列にするときに決める。`@TaskLocal` は `Task.detached` と、後から transport を作り直す経路に値が伝わらないので、今は変えない (監査の反証で過剰と判定)
5. `credentialProvider:` の overload に socket の上限をどう渡すか (渡さないままにするか) を、124 の修正のときに決める

### 何が良くなるか

- 探すコスト: transport の方針を変えるときに触る場所が 29 か所から 1 か所になる

## 関連ファイル

- `Sources/SMBee/SMBClientAPI.swift`、`SMBProbe.swift`、`SMBTransportTestOverride.swift`

## 進捗

- [x] 1 つの関数へ寄せる (2026-12-11、commit「refactor: makeTransport を渡さないときの transport を SMBClient.makeDefaultTransport の 1 か所で作る (issue 127)」)
  - `@usableFromInline static func makeDefaultTransport(timeout:)` を `SMBClientAPI.swift` に置き、default 引数の closure 28 か所
    (起票時の 27 から 1 つ増えていた)・`resolvedTransportFactory`・`SMBProbe.probe` がこれを呼ぶ。差し替え口 (`SMBTransportTestOverride.factory`) を読むのもここだけ。
    `resolvedTransportFactory` は差し替え口を transport を作る時点で読むようになった (前は factory を決める時点)。テストは差し替え口を呼び出しの前に入れて後で外すので、結果は同じ
  - 引数の型と default の有無は変えていない (docs/api-stability.md の overload の契約)
- [x] SMBProbe のテスト (`SMBConnectFailureTests.testProbeWithoutMakeTransportUsesTheSameDefaultTransportAsTheClient`)
  - 変異 (Linux で red): `makeDefaultTransport` が差し替え口を見ない → 90 本 / `probe` の default を `{ POSIXSocketTransport() }` に戻す → 1 本 /
    `resolvedTransportFactory` が timeout を渡さない → 2 本 (`testSMBeeListSharesPassesTimeoutToDefaultTransport` ほか)。Linux の全体は 1235 本・0 failures
- [x] 方針 5: `timeout:` を持たない `credentialProvider:` の overload に socket の上限を渡すか。2026-12-11 決定 (ユーザー許可 (2026-12-06) により opus の反証レビューの上で推奨を採った): **今は足さない**。
  - 根拠: docs/api-stability.md は credential と provider の overload の引数が揃うことを約束していない (同じ引数を受けると推測しないで、と書いている)。provider に引数を足すには、それを必須にした overload を別に足すことになり、overload がさらに増える
  - 抑えているもの (レビューで書き直した。最初の推奨の「`operationTimeout` が抑える」は 128 の対象の 9 操作でしか成り立たない): list・stat・readlink・listShares・echo・dfsReferral・volumeInfo・makeDirectory・rename・updateMetadata などの provider の overload は、
    `operationTimeout` も `timeout` も持たない。抑えるのは 1 request ごとの上限 (`SMBClient.defaultRequestTimeout`、124) と OS の TCP の時間切れで、DNS と TCP の connect・送信の詰まりは OS 任せ
  - 利用者の回避: `SMBClient` の provider の overload は `makeTransport` を受けるので `{ POSIXSocketTransport(timeout: x) }` を渡せる。`SMBOperationDeadline.run` は public なので、`SMBee` の facade を含むどの呼び出しも包める
    (取り消しは止まった socket に届く: POSIX は `interruptBlockingIO`、Network.framework は `connection.cancel()`)
  - 再提起の条件: provider の overload だけを使う利用者から、接続や DNS で止まった報告が来たとき。足すなら 128 と同じく `operationTimeout` を必須にした overload を足す方が、socket の上限より範囲が広い
- 2026-12-05 124 は done。124 は request の上限だけを扱い、`credentialProvider:` の one-shot に socket の上限をどう渡すか (方針 5) は決めていない。この issue は継続
