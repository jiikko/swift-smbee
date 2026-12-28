# 151 chore: leaky-abstraction 監査 (2026-12-05) の low の発見と、外した候補の記録

起票日: 2026-12-05
関連: [148](148-bug-nwconnection-transport-errors-bypass-connection-loss-classification.md), [149](149-bug-linux-replace-item-backup-name-is-fixed-literal.md), [150](../waiting/150-bug-dfs-fallback-treats-any-unmapped-status-as-non-dfs.md), [127](127-refactor-default-transport-factory-copied-28-places.md), [136](136-chore-responsibility-audit-low-findings-and-rejections.md), [139](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [146](146-chore-duplication-audit-low-findings-and-rejections.md), [147](147-chore-polymorphism-audit-findings-and-rejections.md)

## 概要

2026-12-05 の leaky-abstraction 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の全数勘定と、個別の issue にしなかった発見・外した候補を記録する。
監査は 123〜147 を読んだ上で回した。次の監査が同じ指摘を出し直さないための記録を兼ねる。

## 全数勘定

統合の結果は high 0・medium 6・low 7・除外 2・評価の対立 6。

| 発見 | 型 | 行き先 |
|---|---|---|
| medium: `NWConnectionTransport` が `NWError` をそのまま投げる | L5 | 148 の 1 |
| medium: `connect` と `close()` の競合が `CancellationError` になる | L5 | 148 の 2 |
| medium: `connect` が `.waiting` を捨てる (未実測) | L5 | 148 の 3 |
| medium: `InMemoryTransport` は cancel で閉じない | L5 | 148 の 5 |
| medium: `smbReplaceItem` の Linux の枝の backup の名前 | (タイプの外) | 149 |
| medium: DFS の fallback が `.unsupported` を合図に使う | L5 | 150 |
| low: `receive` の「空配列 = EOF」の doc と実装 | L5 | 148 の 4 |
| low: conformer を横断する契約テストが無い | L5 | 148 の対応方針 3 |
| low 5 件 | | 下の「記録だけ」 |

L4 (capability の嘘)・L7 (投機的な抽象) の発見は 0 件。L1 (依存の向き) は low 1 件 (下の `pipeTransceive`)。
`Sources` の `import Network` は `#if canImport(Network)` の中だけ (反証レビューが確かめた)。

同日の反証レビュー (opus) が 148〜151 を実コードと突き合わせ、148 の範囲 (FIN と後続の request は分類される)・148 の 2 の発火条件 (ライブラリの中に経路が無い)・`timeout:` の扱いの出典・150 の `bufferOverflow` (確定)・149 の lint の案を直した。

## 記録だけ (今は動かさない。着手する条件を書く)

- **`makeTransport` の factory が毎回新しい instance を返す前提が、引数の doc に無い** (L5)。条件 (127 は done で、この doc を足さずに閉じた。2026-12-12 に「公開の入口の doc を次に直すとき」に改める): `makeTransport` を受ける公開の入口の doc に「接続と再接続のたびに呼ぶ。毎回新しい instance を返す」と書く
- **`InMemoryTransport` が「send 1 回 = 1 frame」を前提にする** (L5)。条件: 136 の条件 (130 の判断で移すか公開をやめるとき) に、型の doc に前提を書き、frame の長さの読みを `DirectTCPFraming` に寄せる
  → 2026-12-12 (codex のレビューで訂正): 130 は CLI 用の 4 型だけを決めて done になり、`InMemoryTransport` は対象に入っていない。条件を「`InMemoryTransport` を移すか公開をやめるかを決めるとき (136 の記録)」に改める。130 の判断をこの型の決定と数えない
- **`SMBSession` (`SMBClient.swift`) の `pipeTransceive` が DCE/RPC の fragment の判定を知っている** (L1)。条件: 146 の「3 つ目の RPC を足すとき」 (高位のメソッドで数える。今は `listShares`・`lookupSIDs` の 2 つ)
- **MessageId・Flags・Signature の offset を codec の外 (`SMBSessionCrypto.swift`・`SMBSession` (`SMBClient.swift`) の `patchMessageId`) が数字で持つ** (L6)。条件: header を組み直す経路を足すとき。そのとき `SMB2Header` に offset の定数と `patchMessageId(into:)` を置く (挙動を変えない単独の commit。署名に触るので smoke 1 回)。
  `patchMessageId` が短い packet を何もせずに通す点は、そのときに warn にする。wire の形は固定で、書き間違いは見つかっていない (反証の担当が「今動かすのは早い」と判定)
  → 2026-12-28: issue 067 の B (複数の要求を 1 つの frame で送る) がこの条件に当たるので、その前の単独の commit で済ませた。offset は `SMB2Header.FieldOffset`、
  書き込みは `SMB2Header.patchMessageId(_:into:)`。短い packet は warn でなく送信の失敗にした (符号化した時の仮の MessageId のまま送ると、応答を照合できない)
- **`SMBTransport` の `throws` に型が無い** (L5)。typed throws (`throws(SMBTransportError)`) は公開 API の変更。条件: 139 の案 B を採るとき。採らないと決めたら、理由を `TransportRequirements.md` に書く

## 外した候補 (再提起するなら、ここに書いた条件を満たすこと)

- **「`NWConnectionTransportTests` は Linux の CI で走らないので検証されない」**: 言い過ぎ。macOS の CI (test.yml の `swift test --skip SMBeeE2ETests`) で走る。Linux で走らないのは Network.framework の制約どおり
- **既に issue・決めた仕様がある項目**: 124 (one-shot の `requestTimeout`)、127、130、131、134、136、139、146、147、provisional な低レベル API、`timedOut` の 2 つの意味、`treeUnavailable` の公開。3 体とも出し直さず、重なる番号だけを報告した

## 評価が割れた点

- NW の error の写しの置き場所 (transport の中 / 境界の decorator / typed throws): 148 は transport の中を採った (理由は 148 の「採らなかった案」)
- `.cancelled` の写し先: `Task.isCancelled` を先に見て分ける、で一致 (無条件に `connectionClosed` へ写す案は退けた)
- `connect` と `close()` の競合の重さ (low / medium): ライブラリの中に発火する経路が無いので low (148 の 2)
- DFS の集合の絞り方 (すぐに名指し / warn を先に): 150 は warn を先にした
- `.waiting` (新しい発見 / 124 の範囲): 148 は未実測の項として書き、実測で決める
- offset の定数化の時期 (今 / 条件待ち): 条件待ち (上の記録)

## 攻めて見つからなかった範囲

監査のエージェントはファイルごとに「候補あり / なし / 未読」を返したが、未読の一覧は統合の出力に含まれていない (run の記録は tmp にあり、残らない)。
次の leaky-abstraction 監査は、crypto の抽象 (署名・暗号の protocol) と codec の本文を読んだかを最初に確かめること。

## 進捗

- [x] 着手する条件が来た項目から、それぞれの issue で扱う (この issue は記録)。2026-12-17 にユーザー指示「これらを対応して」で残りの 4 項を次のとおり決着して閉じた
  - `makeTransport` の doc: 41 か所の引数の doc に写さず、公開の入口をまとめて説明している `docs/api-stability.md` (transport の注入の節) に「最初の接続と再接続のたびに呼ばれ、毎回新しい instance を返す」と書き、`TransportRequirements.md` を指した
  - `pipeTransceive` (L1) と header の offset (L6): 着手する条件をコードの直近のコメントへ移した (`SMBSession.pipeTransceive` の直前・`patchMessageId` の直前。どちらも `SMBClient.swift`)
  - `InMemoryTransport` (L5): 136 の記録の項 (移すか公開をやめるかを決める) と同じ判断なので、136 で扱う (136 の本文に既にある)
- 139 で継続 (2026-12-06): 139 は案 A (分類を 1 つ置く) を採り、案 B は採らなかった。L5 の typed throws の条件 (139 の案 B を採るとき) は満たされていない
- 149 で解消 (2026-12-07): 全数勘定の medium (`smbReplaceItem` の Linux の枝の backup の名前) は `smbReplacementBackupURL(for:)` で呼ぶたびに一意になった (commit「fix(local): Linux の smbReplaceItem の backup の名前を呼び出しごとに一意にする (issue 149)」)

- 148 で解消 (2026-12-10): 148 の 1・2・3 は直し、4 (data も error も無い receive が `[]` を返す) は今のまま (契約どおり EOF として扱われる。148 の「結果」)。5 (InMemory の cancel の mode) と対応方針 3 (conformer を横断する 1 つの表のテスト) は採らなかった。理由は 148 の「結果」
- 2026-12-11: 記録の 2 項を片付けた。`TransportRequirements.md` に、`makeTransport` は接続と再接続のたびに呼ばれ毎回新しい instance を返すこと (127 を待たずに入れた。文書だけ) と、
  `SMBTransport` の `throws` に型を付けない理由 (取り消された呼び出しは `CancellationError` を投げる必要があり、`throws(SMBTransportError)` では運べない) を書いた。
  139 は案 B を採らずに done になったので、L5 の typed throws の項の条件 (採らないと決めたら理由を書く) が満たされた。残りの 3 項 (`InMemoryTransport` 136・`pipeTransceive` 146・header の offset) は条件待ち
- 2026-12-12 (codex のレビュー。luna-max・read-only・155 と 151 を 1 本): この issue の分は指摘 P2 1 件 (`InMemoryTransport` の条件。上で直した)。ほかは反証できなかった
  - 要確認のまま: `pipeTransceive` の「3 つ目の RPC」は、高位のメソッド (`listShares`・`lookupSIDs` の 2 つ) で数える。呼び出しの数 (4) では数えない。`patchMessageId` は前からある経路で、条件の「header を組み直す経路を足す」はまだ来ていない。 → 2026-12-28 に来た (上の L6 の項)
    `makeTransport` は共有の `TransportRequirements.md` に要件があり、`SMBClient.connect` の引数の doc には無い。引数の doc に足す条件は、上の記録の項で「公開の入口の doc を次に直すとき」に改めた (127 は done。36facaf は `TransportRequirements.md` を直しただけ)
- 2026-12-17: 147 は done になった (残りの着手する条件は各コードの直近のコメントへ、資格情報の件は 063 へ移した)
