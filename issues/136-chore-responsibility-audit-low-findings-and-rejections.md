# 136 chore: responsibility 監査 (2026-12-04) の low の発見と、外した候補の記録

起票日: 2026-12-04
関連: [132](done/132-bug-client-session-operation-continues-on-new-connection-after-reconnect.md), [133](133-refactor-credit-window-and-lease-types-live-in-misnamed-files.md), [134](done/134-refactor-dfs-resolution-embedded-in-one-shot-client.md), [135](done/135-cleanup-unsent-request-record-actor-used-only-by-tests.md), [131](done/131-chore-design-audit-low-findings-and-rejections.md), [130](done/130-design-cli-only-types-in-library-public-api.md), [129](done/129-bug-smbcli-mget-recursive-bypasses-library-guards.md)

## 概要

2026-12-04 の responsibility 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の全数勘定と、個別の issue にしなかった発見・外した候補を記録する。
監査は design 監査の issue (123〜131) を読んだ上で回した。次の監査が同じ指摘を出し直さないための記録を兼ねる。

## 全数勘定

統合の結果は high 0・medium 3・low 8・除外 2・評価の対立 3。

| 発見 | 行き先 |
|---|---|
| medium: `SMBClientSession` の操作が await のたびに session を読み直す | 132 (正しさの問題として起票。構造の整理は 132 の対応方針 4) |
| medium: DFS の解決規則が `SMBClient` の static に埋まる | 134 (着手する条件つき) |
| medium: `SMB2Header.swift` に credit window が同居 | 133 (着手する条件つき) |
| low: `SMBCleanupPreparation.swift` に 3〜4 群が同居 | 133 |
| low: `SMBUnsentRequestRecord` をテストだけが使う | 135 (2026-12-11 に解消) |
| low: 再接続の後始末が 3 か所 | 132 の対応方針 4 |
| low 5 件 | 下の「記録だけ」 |

## 記録だけ (今は動かさない。着手する条件を書く)

どれもファイルの中の同居で、得るものは探すコストだけ。3 体のうち反証の担当が「今 issue にするのは早い」と判定したものを含む。所在は同日の反証レビュー (opus) が実物と突き合わせた (`InMemoryTransport` が public・`SMB2ReadCodecs.swift` の public のモデル 5 つ・`SMBLocalTransferHelpers.swift` の 4 群・`localFileSize` の写し)。

- **`SMBLocalTransferHelpers.swift` に変更理由の違う 4 群** (chunk の大きさ・進捗の配送・`SMBRecursiveActionReporter`・glob)。条件: 131 の L5 と 129 (glob を 1 つにする) を行うときに、それぞれの群を行き先へ移す。先に動かすと二度手間になる
  → 2026-12-12 (codex のレビュー): どちらの条件も来た (131 L5 の 87a5375 は chunk の上限の参照を、129 の 1c8b807 は glob の関数を、このファイルで変えた) が、群は移さなかった。条件を群ごとに改める: それぞれの群 (chunk・進捗の配送・reporter・glob) の責務を次に変えるときに、その群を行き先へ移す
- **`SMBTransport.swift` に `InMemoryTransport` (テスト用の fake。public) が同居**。条件: `InMemoryTransport` を移すか公開をやめるかを決めるとき (130 は CLI 用の 4 型だけを決めて done になり、この型は対象外だった。2026-12-12 に改めた)。そのときに、別のファイルへ移すか・公開をやめるかを決める。consumer が使っているかは未確認。同じときに 151 の L5 も扱う (この型が「send 1 回 = 1 frame」を前提にすることを型の doc に書き、frame の長さの読みを `DirectTCPFraming` に寄せる。151 は 2026-12-17 に閉じてここへ寄せた)
- **`SMBDebug.swift` に callback を実行する 2 関数 (`runSMBUserSyncCallbackOnPreferredExecutor`・`runSMBUserAsyncCallbackOnPreferredExecutor`) が同居**。呼び出し元は 2 か所 (どちらも `SMBClient.swift`。main が grep で確かめた) で、動かして得るものが小さい。条件: callback の実行の契約を次に変えるとき
- **`Sources/smbcli/SMBCLI.swift` に転送の検証・資格情報の取得が同居**。条件: 130 の判断の後 → 130 は done (2026-12-11。CLI 用の 4 型は `SMBee` に残し、互換を保証しないと書いた。型は動かしていない)。条件を分けて改める (2026-12-12): CLI の中の責務の整理は `SMBCLI.swift` の転送の検証か資格情報の取得を次に変えるとき。`localFileSize` はライブラリの `smbFileSizeValue` と同じ処理の写しなので、どちらかのサイズの変換を次に触るときに 1 つにする
- **`SMB2ReadCodecs.swift` に CHANGE_NOTIFY・sparse の public のモデル 5 つが残る**。条件: CHANGE_NOTIFY か sparse の公開 API を次に触るとき。ファイルの改名は coverage の床 (`SMB2ReadCodecs.swift=90`) と docs/coverage.md の書き換えを伴い、得るものが名前だけなので行わない

## 外した候補 (再提起するなら、ここに書いた条件を満たすこと)

- **`SMBTransferWindow.swift`・`POSIXSocketTransport.swift`・`SMBee.swift`・`SMB2ReadCodecs.swift` の本体・`SMBClientSession` の lifecycle 全体の分割**: 3 体とも、行数が大きいだけと判定した。
  1 つの状態機械・同じ `connectionLock`・薄い委譲の facade に閉じていて、分けると排他の境界を割るか、複雑性が移るだけになる。
  再提起の条件: 変更理由の違う 2 つの群を、commit の履歴 (どの行が一緒に変わったか) で示せたとき。`SMBClientSession` の lifecycle は、125 で操作が抜けた後に見直す
  → 2026-12-12 (codex のレビュー): `SMB2ReadCodecs.swift` は再提起の条件を満たしたと見える。別の理由の commit が別の領域を変えている (90d58b9 allocated range の結合・383d85a FILETIME の境界・2fe9678 QUERY_INFO と CHANGE_NOTIFY の出力の長さ)。分けるかは、領域ごとの境界と分けた効果 (探す範囲・参照の範囲が局所に閉じるか) を見てから決める (未判断)
- **既に issue がある項目**: `SMBSession` の状態の分割 (121・done/119)、`SMBClient.swift` の分割 (done/102)、125〜131。重なる分は出し直さず、差分だけを 133 (L7)・134 (L8)・上の記録 (130) に取り込んだ

## 評価が割れた点

- `SMB2Header.swift` の同居: medium (ファイル単位では codec から session の型への依存がある。131 の記述と食い違う) / low (型は分かれていて、探すコストしか変わらない)。133 は low の扱いにして、着手する条件を付けた。131 の記述は直す (133 の進捗)
- `SMBClientSession`: 構造の整理 / 正しさの問題。132 は正しさの問題として起票し、回帰テストで赤を見てから直す順にした
- low の分割を今 issue にするか: 記録だけにした (上の節)

## 攻めて見つからなかった範囲

監査のエージェントは、担当したファイルごとに「候補あり / なし / 未読」を返した。統合の結果に残ったのは上の一覧で、未読の一覧は統合の出力に含まれていない (run の記録は tmp にあり、残らない)。
次の responsibility 監査は、`SMBClient.swift` の本体 (121 の範囲) と codec・crypto の本文を読んだかを最初に確かめること。

## 進捗

- [x] 着手する条件が来た項目から、それぞれの issue で扱う (この issue は記録)。2026-12-17 にユーザー指示「これらを対応して」で残りを次のとおり決着して閉じた
  - `InMemoryTransport`: frame の長さの読み 2 か所 (`unframe`・`requestDescriptor`) を `DirectTCPFraming.length(from:)` の呼び出しにし、`InMemoryTransportMode` の doc に「`sendGatedWaitUntilClosed` では send 1 回が 1 frame」を書いた (151 の L5)。
    移すか公開をやめるかは、利用者の使い方が分かるか transport の契約を次に変えるときに決める (条件を型の直前のコメントに書いた)
  - `SMBLocalTransferHelpers.swift` の 4 群・`SMBDebug.swift` の callback の 2 関数・`SMBCLI.swift` の資格情報と検証: 着手する条件を各ファイルの該当箇所のコメントへ移した (`SMBDownloadTestSeams` の直前・`runSMBUserSyncCallbackOnPreferredExecutor` の直前・`makeCredential` の直前)
  - `SMB2ReadCodecs.swift` の分割 (2026-12-12 の「未判断」): 分けない。2026-10 以降の 20 commit はどれも 1 つの command の領域を変えており、2 つの領域を一緒に変えた commit は無い。codec は状態を持たない enum で型の名前で見つかるので、分けても読む範囲は短くならず、coverage の床と docs/coverage.md の書き換えが増える。
    public のモデルは CHANGE_NOTIFY か sparse の公開 API を次に変えるときに移し、1 つの変更が 2 つの command の領域を一緒に変えたら、その command を外へ出す (ファイルの冒頭のコメントに書いた)
- 2026-12-11: 131 は done (L1〜L9 は決着。L8 の残り (DFS の cache のリセットと注入の口・向き先の allowlist) は利用者の需要が出たときに新しい issue で扱う)。この issue への影響: `SMBLocalTransferHelpers.swift` の条件の 131 L5 は来たが群は移さなかった (上の記録の項。2026-12-12 に「影響は無い」から直した)
- 2026-12-17: `SMBCLI.swift` の `localFileSize` の写しを、ライブラリの `smbFileSizeValue` の呼び出しにした (`smbFileSizeValue` を `package` にした。error の文と型は CLI のまま)
