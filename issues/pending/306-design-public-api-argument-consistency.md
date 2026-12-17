# 306 (design): 公開 API の引数の順・overload の欠けが入口ごとに揃っていない

起票日: 2026-12-18

> 保留 (2026-12-18): 欠けていた口 (session の lookupSIDs・provider の overload・onProgress) は足した。残りは引数の並び (G6B-05・G6B-12) で、公開の API の並びを変えるので
> 1.0 の前の breaking changes をまとめるときに再開する。それより前に、並びの違いで誤用したという報告が来たら、その形だけを先に見直す。

## 概要

288 の G6 (ux) の検出 (G6B-04・G6B-05・G6B-06・G6B-12)。どれも compile error で止まる (知らないうちに壊れはしない) が、入口を移るたびに書き直しが要る。
並びを変えるのは source の破壊的変更なので、1.0 の前にまとめて決める。

## 詳細

- G6B-04: `lookupSIDs` は `SMBClientSession` と `SMBClientTreeSession` に無く (`SMBClientSession` には `listShares`・`securityInfo`、`SMBClientTreeSession` には `listShares` がある)、credential provider の overload も無い。
  session で `securityInfo` を読んだ利用者は、SID を名前にするたびに新しい接続を張る。引数の順は `SMBee.lookupSIDs(credential, sids)` と `SMBClient.lookupSIDs(sids, credential)` で逆。
- G6B-05: `SMBee.*` はおおむね `host, port, credential, share, path, …`、`SMBClient.*` は `host, port, share, path, …, credential, timeout…`。
  ファサードの中でも `SMBee.setSecurityInfo` の `ownerSID:groupSID:` の overload は credential が後ろ (残り 2 つの overload は前)。
- G6B-06: provider の overload ごとに `onProgress`・`timeout` の有無がばらつく。`SMBClient.read` の provider と deadline の overload は `onProgress` を持たないが、
  同じ形のファサードの `SMBee.read(…credentialProvider:…operationTimeout:onProgress:)` は持つ。`SMBClient` を直に使い `makeTransport` を差す利用者は、provider を自分で呼んで `credential:` の overload に渡す必要がある (ファサードもそうしている)。
- G6B-12: `SMBClientSession.withReadStream` は `onProgress, operationTimeout` の順で、static の API (`timeout, operationTimeout, onProgress`) と逆。

## 対応方針

- 今すぐ互換を保って直せるもの: 欠けた overload を足す (G6B-04 の session の `lookupSIDs` と provider の overload、G6B-06 の `onProgress`)。足す overload の並びはファサードの形に揃える。
- 並びを変えるもの (G6B-05・G6B-12・lookupSIDs の順) は 1.0 の前にまとめる。その時期に、引数の並びの規約を api-stability に 1 行書き、古い並びを deprecated の overload で残すかを決める。
- 226・229 は引数の名前と上書きの向きだけを見た。並びの決定は無い。

## 関連

226・229・294 (one-shot の listShares・lookupSIDs の error)・128・288 (監査の記録。G6)

## 方針の反証 (opus, 2026-12-18)

- 欠けた overload だけを先に足し、並びの変更は 1.0 の前にまとめる方針は反証されなかった。
- 注意 (P3): `SMBClient.read(…credentialProvider:operationTimeout:…)` に `onProgress: … = nil` を持つ別の overload を足すと、今の overload (`SMBClientAPI.swift` の provider と deadline の 2 つ) と呼び出しがあいまいになる。
  足すなら今の signature に引数を入れ、末尾の `makeTransport` の closure より前に置く (末尾の closure の結び付きを変えない)。
- session の `lookupSIDs` は credential を取らないので、「ファサードの並び」が縛るのは `sids` だけ。

## 進捗

- [x] G6B-04 の session の口: commit「feat: SMBClientSession と SMBClientTreeSession に lookupSIDs を足す (issue 306)」。`SMBClientSession.lookupSIDs(sids:)` は listShares と同じく
  IPC$ の tree を一時に張って `SMBClientTreeSession.lookupSIDs(sids:)` を呼ぶ。空の `sids` は IPC$ に繋がずに返す (one-shot と同じ)。
  E2E `testSessionLookupSIDsResolvesOverIPCAndKeepsTheSessionUsable` を smb302-encrypted-required の required に足し、Linux の container で 1 回 passed を確かめた。
- [x] G6B-04 の credential provider の overload・G6B-06 の `onProgress` の欠け: commit「feat: lookupSIDs の credential provider の overload と、provider と deadline の read の onProgress を足す (issue 306)」。
  `SMBClient.lookupSIDs(…sids:credentialProvider:makeTransport:)` と `SMBee.lookupSIDs(…credentialProvider:sids:)` (空の sids は provider を呼ばない)、
  `SMBClient.read(…credentialProvider:operationTimeout:makeTransport:onProgress:)`。
  訂正: 上の P3 は `onProgress` を `makeTransport` の前に置く案だったが、Swift 6 の前方走査 (SE-0286) では、`{ transport }` の末尾の closure が先にある `onProgress` に結び付く。
  `credential:` の overload と同じく `makeTransport` の後に置き、今の末尾の closure の呼び方が `makeTransport` に結び付くことをテストで見る。
  変異で red を確認: `onProgress` を渡さない (120 秒の hang watchdog で red)・空の sids の guard を消す (provider が呼ばれて red)。
- 調べて足さなかったもの: provider の overload のうち deadline の無い形 (`read(…credentialProvider:makeTransport:)` など) に `onProgress` が無いのは G6B-06 と同じ形だが、
  deadline の形を使えば足りるので、ここでは足していない。並びの見直しと一緒に決める。
- [ ] 並びの変更 (G6B-05・G6B-12・lookupSIDs の順) は 1.0 の前にまとめる

## 決定 (2026-12-18。ユーザー指示で fable に判断を聞いて決めた)

- 引数の並びは今は変えない。1.0 の直前の breaking の束で、新しい並びを足し、古い並びを deprecated の転送として残して 1.0 で消す (063 のユーザー決定「1.0 の直前まで保留」と同じ扱い。0.1 source contract の best-effort source compatibility と Deprecated names の方針に合わせ、clean break は採らない)。
- 並びの規約はファサードの形: `host, port, credential, share, path, …, timeout, operationTimeout, onProgress`、末尾に `makeTransport`。前倒しの条件は、並びの違いで誤用した報告。
