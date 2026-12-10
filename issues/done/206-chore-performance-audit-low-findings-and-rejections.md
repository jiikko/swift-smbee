# 206 (chore): performance 監査の low の発見と外した候補の記録

起票日: 2026-12-05

## 概要

performance 監査 (forge Minimum+。2026-12-05。調査 3 体 + 相互の反証 + 統合。対象は `Sources/` の 49 ファイル) の出力のうち、単独の issue にしなかった発見・見解が割れた項・外した候補を残す。
次の監査が同じ候補を出し直さないための記録。**この監査は build・test を回しておらず、効果は全部見積もり**。

統合の出力は high 0・medium 10・low 13・見解の割れ 4・外した候補 4。行き先:

| 統合の項 | 行き先 |
|---|---|
| medium: CREATE の応答を捨てて QUERY_INFO を打ち直す / fake の builder の重複、low: 一致を固定する E2E が無い・CLOSE の POSTQUERY_ATTRIB | [202](202-perf-create-response-attributes-discarded-then-requeried.md) |
| medium: --verify と --create-dirs の再接続 / mput の親の作成 / one-shot の差し込み口が static だけ、low: 空の catch | [203](203-perf-smbcli-verify-and-parent-creation-repeat-connections-and-creates.md) |
| medium: upload の再開の直列の READ / client 側の copy / callback を executor の上で走らせる扱い | [204](204-perf-resume-validation-and-client-side-copy-read-serially.md) |
| medium: SMBByteReader の配列の確保 (反証で重さを下げた)、low: decode の写し・受信の予約・readAll の予約 | [205](205-perf-decode-path-allocates-and-copies-per-field.md) |
| low: network の step の終了コード | 既にある [196](../196-bug-performance-network-step-swallows-swift-test-exit-status.md) (205 の方針 1 が前提として指す) |
| medium: directoryEntry の全件の保持と doc の食い違い | 下の記録 1 |
| low の残り | 下の記録 2〜7 |

## 記録 (単独の issue にしなかった発見)

### 記録 1: directoryEntry の doc が実装と食い違う / 全件を保持する (docs は直す。保持の件は low)

該当: `Sources/SMBee/SMBClientSession.swift` の `directoryEntry(matching:)` と doc コメント、`SMBDirectoryEntryCollector`・`SMBDirectoryEntrySelection`

- doc の冒頭は、親へ leaf の名前を QUERY_DIRECTORY の検索の pattern として問い合わせる、と書き、続けて「cheap (single round-trip, no full listing) way to recover the canonical name」と書いている。同じ doc の後ろの段落は、サーバの検索の pattern を信用できないので client 側で列挙した名前と比べる、と書いている (どちらも読み直した)。
  実装は親を全件列挙するので、冒頭の 2 つの文 (pattern で問い合わせる・single round-trip, no full listing) が実装と合わない。**doc は直す** (利用者が安い呼び出しだと読んで、件数の多いディレクトリで繰り返し呼ぶ)
- 全件を列挙すること自体は doc が決めた設計 (2026-08-19 の実サーバの計測つき。macOS の share が pattern に、保存された綴りでなく要求の綴りを返した)。発見ではない。
  [done/115](115-bug-directory-entry-match-picks-normalization-sibling.md) が決めたのは、列挙した中から選ぶ規則 (正規化の形の区別) の方
- 残るのは、列挙した entry を全部保持してから選ぶ点。4 段の優先度ごとに最初の候補だけを持てば、メモリは件数に依らなくなる。選ぶ規則の正本は 1 つのままにする (1 件ずつ受けて候補を更新する形に寄せ、配列を受ける関数はそれを畳み込む)
- 往復は減らない。往復を減らすには、利用者の側の名前のキャッシュか、まとめて返す API が要る (API の設計の判断)。保持の件だけを直して閉じたと読まない
- 重さは調査の中で割れた (medium / low)。「N 回呼ばれて全体が N の 2 乗になる」呼び出し元は示されていないので low にした。再提起の条件: 繰り返し呼ぶ利用者の経路と、件数の多いディレクトリでの所要の実測

### 記録 2: 列挙のページの指紋の集合が、名前の byte 列を最後まで持つ (low。見解が割れた)

該当: `Sources/SMBee/SMBClient.swift` の `queryDirectory`、`SMBDirectoryPageFingerprint.make`

- 見積もり (調査の報告): 10 万件で約 6 MB (別の 1 体は 100 万件で約 45 MB。2 つの比は合わず、どちらも実測ではない)。指紋には名前のほかに大きさと種別も入る。`copyDirectory`・`deleteRecursively` では深さの分の集合が同時に生きる
- 固定長の digest (SHA-256) を集合に入れる案がある。Swift の `Hasher` の値は衝突すると「進んでいない」と誤って判定するので使えない
- 1 体は「症状が無く、衝突という新しい論点を持ち込むので、需要が出るまで見送る」とした。見送る側を採った
- 再提起の条件: 件数の多いディレクトリの列挙でメモリが問題になった報告か実測。直すなら [done/115](115-bug-directory-entry-match-picks-normalization-sibling.md) の不変条件 (正規化の形の区別) を変異で確かめる

### 記録 3: one-shot の download(resume: true) が接続を 2 本使う (未裁定)

該当: `Sources/SMBee/SMBClientAPI.swift` の one-shot の download の再開

- `downloadCore` は、先頭 64 KiB の比較 (one-shot の `read`) と本体 (`withReadStreamCore`) で 2 接続を使う。`SMBOperationDeadlineTests` が transport 2 本の並びでこの形を固定している (反証レビューが確かめた)
- 調査の 1 体は直す候補に挙げ、別の 1 体はテスト用の口 (`beforeResumeAppendConnection`) があるので意図した形と読んで外した。意図を書いたコメントは無い
- 直すかは決めていない。[125](../125-refactor-operation-bodies-copied-across-three-entry-layers.md)・[126](../126-perf-library-recursive-transfer-reconnects-per-file.md) で入口を寄せるときに、意図を確かめて決める

### 記録 4: DFS の referral のキャッシュが、DFS でない結果と前方一致を扱わない (low)

該当: `Sources/SMBee/SMBClientAPI.swift` の `cachedDFSReferral`、`SMBDfsReferralCache`

- DFS でない share でも毎回 referral を問い合わせる、という 1 体の指摘。キャッシュの鍵の設計は [131](../131-chore-design-audit-low-findings-and-rejections.md) の L8・[180](../180-bug-dfs-following-api-ignores-host-argument.md)・[134](../134-refactor-dfs-resolution-embedded-in-one-shot-client.md) と一緒に決める。単独では扱わない

### 記録 5: DCERPC の fragment の検査が、chunk ごとに全体をやり直す (low)

該当: `Sources/SMBee/DCERPC.swift` の `validateResponseFragments`・`decodeResponseStub`

- `validateResponseFragments` は fragment ごとに残りの全体を配列に写し、それを chunk が届くたびにやり直す。見積もり (1 体の報告): 上限 (256 fragment・16 MiB) まで送るサーバで、検査 1 回につき約 2 GiB の memcpy (通しではそれより多い見込み)。悪意のあるサーバか、巨大な share の一覧でだけ起きる
- [138](138-bug-dcerpc-bind-ack-traps-on-short-input-unchecked-le-readers.md) と同じファイルなので、138 を直すときに一緒に見る

### 記録 6: debugLine が文字列を先に組み立てる (low)

該当: `Sources/SMBee/SMBClient.swift` の `SMBSession.debugLine`、`Sources/SMBee/SMBDebug.swift` の `SMBSessionDebugLogger.line`

- 引数が `@autoclosure` でないので、debug が無効でも補間の文字列を作る。`SMBPerfLog.line` は `@autoclosure`
- 1 回 1 µs 未満の見積もりで、性能の関門では差が出ない見込み。価値は 2 つの logger の形を揃えることにある。前後の計測に手間をかけない

### 記録 7: done/017 が、対応していない方針を残したまま done にある (docs)

該当: [done/017](017-perf-query-directory-buffer-and-decode-copies.md)

- 本文の「状態」が open のまま (読み直した)
- 反証レビューが実物と照らした結果: 方針 1 は対応済み (バッファは 256 KiB の `SMB2QueryDirectory.outputBufferSize` になり、credit で上限が付く)。方針 2 は一部 (entry の領域は `ArraySlice` で読む。header の後ろの全体の写しと名前の配列は残る)。方針 3・4 は対応していない
- この内訳を 017 に書き足し、続きは [179](179-bug-query-directory-buffer-ignores-negotiated-max-transact-size.md) (同じ関数) と [205](205-perf-decode-path-allocates-and-copies-per-field.md) を指す。issue の整理 (`issue-sync`) の対象

## 外した候補 (発見に数えなかったもの)

1. **署名の検証・送信の packet の写し** (`SMBSessionSigning.signature`・`sendSigned`・`SMBSessionSecurityContext.sign`・復号の前の `dropFirst`) — [done/061](061-perf-create-measurement-driven-follow-up-issues.md) が「097 の分解の結果が出るまで起票しない」と決め、
   [done/097](097-perf-samba-real-transfer-measurement.md) が 10% 以上と判定した単独の候補は、frame の header の分割の送信 (TCP_NODELAY の A/B で見つけた) と CCM だけ。再提起には所要の 10% 以上の実測が要る。
   061 が名指ししているのは packet の正規化の写しと write の packet の組み立てで、署名の検証の写しは名指ししていない (同じ決定の範囲と読んで外した)。
   `sign` を inout にする案も、呼び出し元が参照を持ったままなら写しは消えない
2. **SHA256Accumulator を単独の候補にする・actor を lock つきの class に替える** — SHA-256 の計算に比べて小さい。`Data(chunk)` の写しを外すだけを [203](203-perf-smbcli-verify-and-parent-creation-repeat-connections-and-creates.md) に付けた。
   actor の置き換えは、Linux の toolchain での `Mutex` の対応が未確認
3. **既に決めた・扱っている項**: `createForMetadata`・`deleteNonRecursive` のディレクトリでの 2 往復 / `directoryEntry` の全件の列挙そのもの (doc の実測) / prefix の read の直列のループ / QUERY_DIRECTORY の 64 KiB のバッファ (done/017・179) /
   credit の待ちの先頭詰まり / 再帰の転送の再接続 (126) / `mput -r` のファイルごとの stat (140) / CREATE + READ + CLOSE の compound ([067](../067-perf-partial-read-api-for-thumbnails.md)) /
   upload の再開で比べる範囲 ([done/036](036-data-integrity-upload-resume-does-not-verify-remote-prefix.md) は prefix か overlap の比較を求め、実装は全 byte を選んだ。204 は範囲を変えない) / DFS のキャッシュの鍵 (131 の L8)
4. **copy がコピー元の QUERY_INFO を省き、列挙の大きさを使う** — 列挙から open までに変わると古い値になる。202 の「採らなかった案」に書いた

## 攻めたが見つからなかった範囲

統合の出力には、3 体の「ファイルごとの候補の件数」と「攻めて見つからなかった範囲」が残らなかった。対象は `Sources/SMBee` と `Sources/smbcli` の 49 ファイルで、上の発見と外した候補のほかに挙がった項は無い、までが言えること。
無制限に伸びるデータとして挙がったのは、記録 2 の指紋の集合と 205 の D だけ。

## 進捗

- 2026-12-06: [179](179-bug-query-directory-buffer-ignores-negotiated-max-transact-size.md) で解消 (QUERY_DIRECTORY の出力の長さを交渉した MaxTransactSize で絞る。64 KiB のバッファの大きさそのものは変えていない)。この issue は継続
- [x] 記録 1 の doc を直す (2026-12-10): `SMBClientSession.directoryEntry(matching:)` の doc コメントと DocC の `SessionsAndTrees.md` が「pattern で 1 回問い合わせ、全件の列挙は要らない」と書いていたので、親を全件列挙して client 側で比べること・件数に比例して重いことに直した。DocC の「`*`・`?` はサーバが解釈する」も、列挙の pattern は `*` 固定で名前どうしを比べるので、普通の字として比べると直した。全件を保持する件 (low) は直していない
- [x] 記録 7 を 017 に書き足す (2026-12-10): 方針ごとの今の実装を読み直して 017 の「done にしたときの内訳」に書いた
- [x] 記録 3 は [125](../125-refactor-operation-bodies-copied-across-three-entry-layers.md) の進捗に移した (2026-12-10。入口を寄せるときに決める)
- 205 で解消 (2026-12-10): C (受信の予約) は同じ binary の A/B で差が揺れに埋もれたので採らず、205 を閉じた
