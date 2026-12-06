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
- [x] 解決の差し替え口を足し、赤いテストを書く (口は 191 が足した `getAddressInfo` / `freeAddressInfo` をそのまま使った)
- [x] deadline と error の規則を決めて直す (下の「決めたこと」)
- 191 で継続 (2026-12-06): 宛先ごとの失敗を集める形と、getaddrinfo の差し込み口 (`POSIXSocketSyscalls` の `getAddressInfo` / `freeAddressInfo`。テストは
  `SMBConnectFailureTests` の `FakeAddressList` で複数の宛先を作る) が入った。上の対応方針 3 の口はこれで足りる。時間切れで残りの宛先を試さない挙動は 191 では変えず、
  `connectError(failures, stoppedByTimeout: true)` で `connectFailed(.timedOut)` を返す (`testPOSIXConnectStopsAtTheFirstAddressThatTimesOut` がこの挙動を固定している)。
  ここで次の宛先へ進むようにするなら、そのテストを書き換え、全部の宛先が失敗したときの規則 (今は refused > unreachable > notPermitted > localResources > other、
  時間切れで止まったら timedOut) で、時間切れを含む組をどう要約するかを決め直す

### 決めたこと (2026-12-07)

ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。

- `POSIXSocketTransport` の `timeout` は接続全体の上限にする。`connectBlocking` が最初に deadline を 1 つ作り、宛先ごとに「残り時間 ÷ 未試行の宛先の数」を配る (`candidateDeadline(within:sharedBy:)`)。宛先が 1 つなら全部を使う。
  全部を 1 つ目に渡すと、応答しない 1 つ目が全体を使い切り、2 つ目を試す時間が残らない。等分にしたので、遅いが届く 1 つ目 (配分より長くかかる) は失敗し、次の宛先へ進む。
- 宛先の時間切れ (配分の deadline、timeout が無いときの kernel の ETIMEDOUT) は、拒否と同じく「その宛先の失敗」として次へ進む。全体の deadline を過ぎたら、次の宛先へ進む前に `connectFailed(.timedOut)` を投げる。
- 全部の宛先が失敗したとき: 最後の宛先が全体の deadline で時間切れなら `timedOut` (前の宛先の拒否より、待ち切ったことを伝える。191 の規則のまま)。それ以外は要約の規則 `refused > timedOut > unreachable > notPermitted > localResources > other` (`SMBConnectFailure.Reason(summarizing:stoppedByTimeout:)`) で決める。
  timedOut を unreachable の前に置いたのは、典型の「IPv6 の経路が無い網で AAAA が先に返る」では IPv6 が unreachable になり、配分で切られた IPv4 の方が利用者の手がかりになるため (2 周目のレビュー)。timeout が無く全部の宛先を kernel が諦めたときは `timedOut` になる (以前の規則には timedOut が無く `other` になった)。
- 契約は `TransportRequirements.md` に 1 か所で書いた (timeout を持つ transport は接続全体を区切る。応答しない宛先は失敗として次へ進む)。`NWConnectionTransport` は接続の timeout を持たず、宛先は Network.framework に任せる。`POSIXSocketTransport.init(timeout:)` の DocC にも配分を書いた。
- 宛先を並行に試す形 (RFC 8305) は今回も扱わない。配分で切った宛先を、後ろの宛先が早く失敗して余った時間でもう一度試す案も採らない
  (socket を作り直すと途中まで進んだ handshake を捨てるので、試し直しは並行の connect と同じ規模の作り直しになる)。性質として DocC に書いた。
- 名前の解決 (`getaddrinfo`) は上限の外。timeout を渡さないときは、宛先ごとに kernel の待ちを順に待つ (宛先の数だけ伸びる)。どちらも `init(timeout:)` の DocC と TransportRequirements に書いた。
- 呼び出し側の分類は変わらない (2 周目のレビューで確かめた): `SMBFailureKind` は reason を読まない、smbcli の終了コードは 5 のまま、`connectFailed` は再試行しない。
  上の層の `operationTimeout` は接続の待ちを切る (名前の解決は切らない)。

### 確かめたこと (2026-12-07)

- 2 周目の反証レビュー (opus) で採ったもの: 要約の順の入れ替え・ループの頭でも close を先に判定する (全体の deadline の判定より前)・DocC の言い過ぎを直す・古いテストの doc の行を消す・宛先 3 つのテスト 3 本。
- テスト (`SMBConnectFailureTests`): 1 つ目が配分の 50 ms で応答せず 2 つ目で繋がる (poll の待ちが `[50, 50]`)・timeout 無しで 1 つ目が ETIMEDOUT でも 2 つ目へ進む・全部が ETIMEDOUT なら `timedOut`・全体の timeout が 1 つ目で尽きたら 2 つ目を試さない・1 つ目が拒否で 2 つ目が全体の deadline に当たったら `timedOut`。要約の規則に timedOut の位置の assert を足した。2 周目で足した 3 本: 3 つの宛先の 1 つ目が即座に拒否なら残りの 2 つが 50 ms ずつ (`[50, 50]`)・1 つ目の `socket()` が失敗しても同じ・最後の宛先を kernel が全体の deadline より前に諦めたら、宛先全体の要約 (`refused`)。
- 変異で赤を確かめた: ①時間切れで打ち切る元の throw を戻す ②配分をやめる (宛先が何個でも全体の deadline を渡す) ③要約の規則から timedOut を外す。3 本とも `SMBConnectFailureTests` が赤。
- Linux container の unit 1143 本 (skip 30) が通った。macOS の `swift build` (CommandLineTools) が通った。
- E2E は、この Mac で `make smoke` が動かないので、Linux container の SMBeeE2ETests を Samba の smb302-encrypted-required (20 本が走った) と smb311-signing-required (14 本) で回して代えた。どちらも失敗 0。宛先が 1 つの経路しか通らず、複数の宛先と応答しない宛先は unit でしか確かめていない。
