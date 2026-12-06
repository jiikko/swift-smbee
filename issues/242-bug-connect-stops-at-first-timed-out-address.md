# 242 (bug): 接続で 1 つ目の宛先が時間切れになると、残りの宛先を試さない

起票日: 2026-12-05

## 概要

`POSIXSocketTransport.connectBlocking` は `getaddrinfo` が返した宛先を順に試す。接続の失敗 (拒否・到達不能) なら次の宛先へ進むが、時間切れ (`SMBTransportError.timedOut`) のときだけはその場で throw して、残りの宛先を試さない。
host 名が IPv6 と IPv4 の両方に解決され、先頭の宛先にだけ届かない環境では、届く宛先があるのに接続が時間切れで失敗する。

general の監査 (2026-12-05。forge Minimum+。3 体 + クロスレビュー) の発見。2 体が独立に同じ指摘を出した。

## 詳細

### 実装 (master の 2a677cb。`Sources/SMBee/POSIXSocketTransport.swift` の `connectBlocking`)

宛先を回す `while` の中の `catch` は次の 2 行で、それ以外の error は握って次の宛先へ進む。

```swift
if isConnectionTerminal() { throw SMBTransportError.connectionClosed }
if case SMBTransportError.timedOut = error { throw error }
```

全部の宛先が失敗すると、ループの後で `SMBTransportError.socketFailure("connect failed")` を throw する (宛先ごとの原因を捨てる点は [191](done/191-bug-connect-failures-retried-as-connection-loss-and-cause-discarded.md) が扱う)。

### 発火条件

- host 名が複数の宛先に解決される (典型は AAAA と A)。
- 先頭の宛先が、拒否でなく無応答になる (IPv6 の経路が無いのに AAAA が返る網・片方の系統だけ落とす firewall)。

このとき、2 つ目の宛先で接続できるのに `timedOut` で失敗する。timeout を指定していなくても同じ: `connectSocket` は connect の結果の SO_ERROR が `ETIMEDOUT` なら `SMBTransportError.timedOut` を throw するので、kernel の待ち時間 (数十秒〜2 分。未実測) の後に同じ `catch` の throw に当たり、2 つ目を試さない。

timeout を指定したときの上限は宛先ごとに掛かる (`connectSocket` の先頭で `timeout` から deadline を作り直す)。`connectBlocking` は接続全体の deadline を持たない。

### 未確認の点

- この throw の意図。入れた commit は b87495a「POSIXSocketTransport: socket timeout + close-on-cancel (task 3 / M2)」で、message に意図の記述は無い。宛先ごとに timeout を掛け直す作りなので、次へ進むと全体の待ちが「宛先の数 × timeout」に伸びる。それを避ける結果にはなっているが、意図して入れたかは分からない。
- 上の層の `operationTimeout` (`docs/api-stability.md`) が接続の待ち全体を切るかどうか。切るなら、transport の中の待ちが伸びても利用者から見える上限は変わらない。経路を追っていない。
- 実機での再現はしていない。コードを読んだ結果。

## 対応方針

1. 接続全体で deadline を 1 つ持ち、残り時間を宛先へ配る。ある宛先の時間切れは「その宛先の失敗」として次へ進み、全体の deadline を過ぎたら `timedOut` を返す。
2. 全部の宛先が失敗したときに返す error の規則を同じ変更で決める (例: 全体の deadline で止まったら `timedOut`、そうでなければ最後の宛先の原因つきの error)。次へ進むようにしただけだと、時間切れだった接続が `socketFailure("connect failed")` に変わり、呼び出し側の分類 (再試行・終了コード) が変わる。191 と同じ関数なので一緒に直す。
3. テストの入口: `getaddrinfo` は `POSIXSocketSyscalls` の差し替えの外にあり、複数の宛先の経路を unit で通せない。191 が名前解決の差し替え口を既に案に入れているので、口は 191 と一緒に 1 つだけ足す。宛先の解決を値の配列で返す関数として `POSIXSocketSyscalls` に足し、`connectBlocking` はその配列をたどる形にする。テストは「1 つ目が時間切れ、2 つ目が成功」を、呼び出しの回数と順序で確かめる (実時間を待たない)。IPv6 だけ届かない状態は container の E2E では作れないので、unit でしか守れない。
4. `NWConnectionTransport` は接続を Network.framework に任せている。2 つの transport で timeout の意味 (接続全体の上限か) が揃うように、契約を `SMBee.docc/TransportRequirements.md` か `SMBTransport` の DocC に 1 か所で書く。

宛先を並行に試す形 (RFC 8305 の簡易な形) は、blocking の connect を 1 本ずつ回す今の作りと合わないので、この issue では扱わない。

## 関連ファイル

- `Sources/SMBee/POSIXSocketTransport.swift` (`connectBlocking`・`connectInstalledCandidate`・`POSIXSocketSyscalls`)
- `Sources/SMBee/NWConnectionTransport.swift`、`Sources/SMBee/SMBee.docc/TransportRequirements.md`
- [191](done/191-bug-connect-failures-retried-as-connection-loss-and-cause-discarded.md)

## 進捗

- [x] timedOut の throw を入れた commit を読む (b87495a。意図の記述なし)
- [ ] 解決の差し替え口を足し、赤いテストを書く
- [ ] deadline と error の規則を決めて直す
- 191 で継続 (2026-12-06): 宛先ごとの失敗を集める形と、getaddrinfo の差し込み口 (`POSIXSocketSyscalls` の `getAddressInfo` / `freeAddressInfo`。テストは
  `SMBConnectFailureTests` の `FakeAddressList` で複数の宛先を作る) が入った。上の対応方針 3 の口はこれで足りる。時間切れで残りの宛先を試さない挙動は 191 では変えず、
  `connectError(failures, stoppedByTimeout: true)` で `connectFailed(.timedOut)` を返す (`testPOSIXConnectStopsAtTheFirstAddressThatTimesOut` がこの挙動を固定している)。
  ここで次の宛先へ進むようにするなら、そのテストを書き換え、全部の宛先が失敗したときの規則 (今は refused > unreachable > notPermitted > localResources > other、
  時間切れで止まったら timedOut) で、時間切れを含む組をどう要約するかを決め直す
