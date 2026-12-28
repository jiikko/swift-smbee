# 146 chore: duplication 監査 (2026-12-05) の low の発見と、外した候補の記録

起票日: 2026-12-05
関連: [137](137-bug-smbcli-mget-recursive-writes-smb-relative-path-as-one-local-filename.md), [138](138-bug-dcerpc-bind-ack-traps-on-short-input-unchecked-le-readers.md), [139](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [140](140-bug-smbcli-mput-no-overwrite-existence-check-diverges-from-library.md), [141](141-design-local-recursive-walk-differs-between-put-and-mput.md), [142](142-bug-timeout-range-validated-only-in-cli.md), [143](143-test-credit-payload-capacity-rule-copied-test-only-helper.md), [144](144-refactor-smb-name-component-validation-rules-diverge.md), [145](145-bug-range-and-filetime-boundary-values-trap.md), [131](131-chore-design-audit-low-findings-and-rejections.md), [136](136-chore-responsibility-audit-low-findings-and-rejections.md)

## 概要

2026-12-05 の duplication 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の全数勘定と、個別の issue にしなかった発見・評価が割れた点を記録する。
監査は 123〜136 を読んだ上で回した。次の監査が同じ指摘を出し直さないための記録を兼ねる。
どの発見もコードを読んで導いたもので、実行での再現はしていない。

## 全数勘定

統合の結果は high 2・medium 9・low 17・除外 0・評価の対立 6。

| 発見 | 行き先 |
|---|---|
| high: mget -r のローカルのパス | 137 |
| high: `decodeBindAck` の trap と LE 読みの写し (+ medium: prefix の表のテスト、low: `Array` と `ArraySlice` の寄せ先) | 138 |
| medium: 接続断の分類と終了コード (+ medium: 表のテスト、low: `extension Error` を増やさない) | 139 |
| medium: mput --no-overwrite の存在の判定 | 140 |
| medium: ローカルの再帰の走査 | 141 |
| medium: timeout の値域 | 142 |
| medium: credit から payload の上限 | 143 (2026-12-11 に解消) |
| medium: 名前 1 要素の規則 | 144 |
| medium: `--range` と `dateToFiletime` の端の値 | 145 (2026-12-11 に解消) |
| low 15 件 | 下の「記録だけ」 |

## 記録だけ (今は動かさない。着手する条件を書く)

所在は監査のエージェントの報告のまま (main は読んでいない)。反証レビューが実在を確かめたのは、転送の停止の優先度の 2 関数 (本体が完全に同じ)・NTLM の 3 関数・`SMBFileIdLedgerKey.init` の precondition・fault PDU の枝・text と JSON の書式の関数。`SMBProbe.probe` の受信の写し・FileId の guard の 13 か所・(Offset, Length) の検査の 7 か所・UNC の分解の 4 か所は数え直していない。

- **UTF-16LE の decode が 4〜5 通りで、奇数の長さの扱いが違う。encode も 3 か所** (監査の時点: `SMB2ReadCodecs.swift` の `decodeUTF16LE` / `utf16LEString`・`DCERPC.swift` の `String(decoding:as: UTF16.self)` 2 か所。encode は `NTLM.utf16le` を DFS referral も使う)。
  → 2026-12-12 (codex のレビュー): DFS は監査の時点 (7097b9b の木) から自前の decoder を持たず、`decodeReferralString` が共通の `decodeUTF16LE` を呼んでいた (前に「監査の時点の DFS の decoder」と書いたのは誤り)。
  ffbac71 は `SMB2ReadCodecs.swift` の中で、単位の取り出しを `decodeUTF16LE` と `decodeUTF16LEName` で共有した。
  奇数の長さで末尾の 1 byte を知らせずに捨てるのは readlink の `decodePathBuffer` (長さを検査せずに共通の decoder へ渡す)。DFS の `decodeReferralString` は 2 byte ずつ終端を探して切り、DCE/RPC は count × 2 byte で読み RPC_UNICODE_STRING の長さに偶数を求める。
  寄せるなら、encode をまとめる commit (挙動を変えない) と、奇数の長さの扱いを変える commit を分ける。扱いは名前だけ決まった (下の「評価が割れた点」2)。条件: 文字列の codec を次に触るとき (2026-12-12: ffbac71・38699a8 で来たが、この項は扱わなかった。今から着手できる)。QUERY_DIRECTORY は hot path なので Performance の gate を見る
- **`isReadTransferStopTerminalPriority` と `isTransferStopTerminalPriority` の本体が同じ** (`SMBClient.swift`)。片方だけ優先度を変える退行は compiler が止めない。`SMBTransferStopReason` の property 1 つにできる (挙動を変えない単独の commit)。read と write で分ける意図があるかを先に確かめる。条件: 転送の停止の理由を次に触るとき
- **NTLM の TargetInfo の AV_PAIR を歩く処理が 3 つあり、timestamp (AvId=7) の判定と範囲外の扱いが違う** (`NTLM.swift` の `targetInfoContainsTimestamp`・`serverTimestamp`・`makeMICCompatibleTargetInfo`)。壊れた入力でしか差が出ない見積もり。
  1 回だけ読む型に寄せる前に、壊れた TargetInfo を断るか timestamp なしとして扱うかを決める (決めずに寄せると、実機の macOS か Samba のどちらかで認証が落ちるおそれ)。条件: NTLM を次に触るとき。smoke E2E が要る (2026-12-12: 185 の 6e9d57a (2026-12-11) が NTLM.swift を変えて条件は来たが、AV_PAIR の 3 つの走査は扱わなかった。今から着手できる)
- **`SMBProbe.probe` が、`withSession` の「接続断は 1 回だけやり直す」と frame の受信の写しを持つ** (`SMBProbe.swift`)。条件は「127 と同じ commit」だったが、127 (d6e507a) は transport の factory の共有だけで done になり、retry と frame の受信の写しは残った (2026-12-12)。今から着手できる。frame の受信を寄せるなら、reader が frame ごとに actor をまたがない不変条件を守る形にする
- **READ の応答の受け入れの規則が、codec の 2 関数と `SMBSession` の 4 経路に写されている**。parser を 2 つに分けたのは done/102 の M2 で性能のために決めた。codec の 2 関数の統合は先にやってよい (Performance の gate)。engine の 4 経路は 121 の着手の条件まで待つ (2026-12-12: 121 の条件「送信の経路か transfer の engine に機能を足すとき」は、153 の bd75f07 (READ・WRITE の転送の状態に受け付けた tree の identity を持たせた) で来ていた。121 の候補 3・4 も engine のこの 4 経路も扱わなかった)
- **応答の (Offset, Length) が message に収まるかの検査が 7 か所に別々の書き方である** (SESSION_SETUP・QUERY_INFO・READ・IOCTL・QUERY_DIRECTORY・CHANGE_NOTIFY)。寄せて下限を足すのは受ける応答を狭める変更なので、先に smoke の 3 profile で実サーバの offset を確かめる。条件: 応答の codec に 8 つ目を足すとき → 2026-12-12 (codex のレビュー): 監査の前 (5f9fb32) から `SMB2ValidateNegotiateInfo.decodeResponse` にも同じ検査があり、もう 8 か所だった。条件は来ている (実サーバの offset を先に確かめる段は残る)
- **DCE/RPC の fragment を歩く関数が 2 つあり、fault PDU の枝に本番から届かない** (`DCERPC.swift` の `validateResponseFragments`・`decodeResponseStub`)。利用者は status の無い error を受ける (`validateResponseFragments` が response 以外を先に断る。反証レビューが確かめた)。fault PDU を `pipeTransceive` に通すテストで確かめる (条件の「138 の作業のとき」は、138 が done になり過ぎた。195 の 8e7c323 も `pipeTransceive` を変えたが扱わなかった。2026-12-12: 今から着手できる)
- **FileId が 16 byte であることの guard が 13 か所、`SMBFileIdLedgerKey.init` は precondition** 。今は食い違っていない。16 byte の値型は差分が大きいので、独立の作業として決めたときに行う (2026-12-12 に改めた。前は「121 の候補 3 か 125 のとき」だったが、121 の候補 3 は request と response の record の表で、125 の残りにも FileId は入っていない)
- **named pipe の RPC を始める手順が `listShares` と `lookupSIDs` に写されている** (`SMBSession+Operations.swift`)。条件: 3 つ目の RPC を足すとき (数える単位は高位のメソッド。今は `listShares`・`lookupSIDs` の 2 つで、`lookupSIDs` の中の OpenPolicy2・LookupSids・Close は 1 つと数える。151 と同じ数え方。`SMBSession+Operations.swift` の `withOpenedHandle` の形と揃える)
- **再帰の 1 entry ごとの判定の順 (名前の検査・exclude・reparse の skip・include・skipExisting) が download・upload・copy の 3 つで違う**。判定を返す関数 1 つにする (前は「126 で再帰を session の層へ移すとき」を条件にしていたが、126 は本体を移さずに閉じたので、条件は「この 3 つの判定のどれかを次に変えるとき」に替えた。2026-12-12)。exclude に当たる reparse point を skip として報告するかを先に決める
  - 126 は 2026-12-11 に done。再帰の本体は `SMBClientAPI.swift` に残したまま (session の公開 API から呼ぶ形) で閉じたので、この判定の順はまだ 3 つに分かれている (継続)
  - 2026-12-28: [0351](0351-bug-smbcli-put-creates-remote-directory-before-checking-local-source.md) で、upload のディレクトリの skipExisting を手元の一覧の後に動かした。条件は来たが、寄せるのは挙動を変えない単独の commit にするものなので扱わなかった (継続。今から着手できる)
- **`\\server\share[\path]` の分解が 4 か所、UNC の組み立てが 2 か所**。134 で DFS の解決を切り出すときに寄せる
  → 2026-12-12 (codex のレビュー): 分解は `dfsShare`・`dfsRelativePath`・`SMBDfsReferralTarget.parse`・`treeConnectPath`。組み立ては root (`\\host\share`) を作るのが 2 か所 (`SMBClient` の tree connect・`treeConnectPath` の作り直し)、
  DFS の resolver が referral の address に suffix を足すのを含めると 3 か所。134 は done (DFS の解決を `SMBDfsResolver` へ切り出した) で、この項は扱わなかった。今から着手できる (root だけ寄せるか、suffix の連結も含めるかを先に決める)
- **リモートの親ディレクトリを順に作って `nameCollision` を無視する処理が、CLI とライブラリにある** (監査の時点の記述)。5 行の loop で、寄せても複雑性は下がらないという評価もあった。125 で session の層に同じ操作を置くなら、CLI の側は消える
  → 2026-12-12 の今: CLI の 2 か所 (`mput`・`put --create-dirs`) は `RemoteParentDirectoryMaker` を共有し、`nameCollision` の後に stat して directory でなければ止める (203)。
  ライブラリは扱いが分かれる: `createDirectoryIfNeeded` は衝突を無条件に「既にある」と読み、`copyDirectory` は `overwrite` か `skipExisting` のときだけ読む。125 は未完で、session の層の共通の操作はまだ無い
  - 2026-12-12 の現状: CLI の 2 か所 (`mput` と `put --create-dirs`) は 203 (e39d252・6f9dabd) で `RemoteParentDirectoryMaker` (`BatchCommands.swift`) 1 つを呼ぶ形になった。
    ライブラリの側は `createDirectoryIfNeeded` (`SMBClientAPI.swift`) と `copyDirectory` (`SMBSession+Operations.swift`) の 2 つの経路が残る

## 外した候補 (再提起するなら、ここに書いた条件を満たすこと)

- **CLI の text の出力と JSON の出力が、同じ値の書式を別々に持つ** (`formatDate` と `dateString`・`formatHex` と `hex`・変更の種別の語)。
  → 2026-12-12: 再提起の条件を満たす入力があった (codex のレビュー)。変更通知の rename の種別が、text (`SMBCLI.swift`) では `renamed-old` / `renamed-new`、`--json` (`SMBCLIOutput.swift`) では `renamedOldName` / `renamedNewName` と出る。
  JSON の値は `SMBCLIOutputTests` が固定する契約なので、揃えるなら text の側を変える。揃えるか、出力ごとの表記として残して文書に書くかは判断が要る (未決)。日付と hex は食い違っていない (同じ ISO8601 の options と同じ format)。
  130 は done で、Swift の型 (`SMBCLIOutput` など) を `SMBee` に残し、その型の安定を `docs/api-stability.md` で「保証しない」と書いた。置き場は決まったので、表記の差はこの issue で独立に決められる。
  JSON と NDJSON の出力は別で、`docs/smbcli-json.md` が 0.x の CLI の契約と定める (既にある key は消さない・名前を変えない)。テストはその契約を守る検査の 1 つ。
  揃えるなら JSON を保って text の側を変える。残すなら表記の差を文書に書く (2026-12-12 に直した。前の直しで「公開の互換の約束ではない」と書いたのは誤り)
- **FILETIME の変換が 2 か所で、`NTLM.currentNTTime` は範囲の検査を持たない**。NTLM の側は今の時刻を変えるだけで、範囲の外にならない。throws にする副作用に見合わない。再提起の条件: NTLM が今の時刻以外を変換するようになったとき。
  2026-12-12 (codex のレビュー): ホストの時計が 1601 年より前を指すと、負の値を `UInt64` にして落ちる。macOS と Linux の時計がそこまで戻るとは考えにくいので、範囲の検査は足さない (未確認。時計をそこまで戻せる環境が示されたら再提起する)
- **SID の文字列の規則が encode と decode で違う** (authority が 2^32 以上の SID を読んで書き戻すと失敗する)。実際の Windows・Samba でその authority が出るかは未確認で、公開の値型を作るのは今の頻度に対して大きい。再提起の条件: 2^32 以上の authority を返すサーバの実例

## 評価が割れた点

1. **LE 読みの写しの重さ**: high (trap がある) / low (写しは食い違わない。全部の置き換えは大きい)。138 は trap の 1 件を必須、置き換えは prefix の表のテストで落ちた decoder だけにした
2. **UTF-16LE の奇数の長さ**: throw に揃える (MS-SMB2 の FileNameLength は偶数。名前が欠けたまま再帰の削除などに渡るより安全) / entry を飛ばして warn を出す (古い NAS が奇数を返すかは未確認。throw にすると、今読める列挙が失敗する)。未決
   → 2026-12-11 (195 記録 9): QUERY_DIRECTORY と CHANGE_NOTIFY の名前 (`decodeUTF16LEName`) は、奇数の長さの entry を codec が外して名前を報告する。呼び出し側の結果は分かれる: QUERY_DIRECTORY は一覧から外して warn を出し (再帰では呼び出し側が directory の失敗として記録する)、
   CHANGE_NOTIFY は一部の変更だけを返さず、warn を出して `.overflow` を返す (`SMBClient.changeNotify`)。readlink の target は今までどおり最後の byte を落とす。DFS と DCE/RPC は 2 byte の単位で読むので落とす byte は無い (上の記録だけの UTF-16LE の項。2026-12-12 に直した。前は 3 つとも落とすと書いていた)
3. **接続断の分類**: 分類を 1 つ置く / 境界で `SMBError` に揃える。139 に 2 案として書いた
4. **隠しファイル**: ライブラリに揃える / CLI に揃える / 差を残して文書に書く。→ 決着: 141 のユーザー決定 (2026-12-06) で `mput -r` も隠しファイルを送る (84eb860)
5. **text と JSON の書式・FILETIME・SID を数えるか**: 外した (上の節)
6. **LE 読みの寄せ先**: `SMBByteReader` に位置指定の読みを足す (機械的に置き換えやすい) / カーソルで書き直す (規則が 1 つの型に閉じる)。138 の対応方針 3 で決める

## 攻めて見つからなかった範囲

監査のエージェントは、担当したファイルごとに「候補あり / なし / 未読」を返した。統合の出力には未読の一覧が含まれていない (run の記録は tmp にあり、残らない)。
次の duplication 監査は、crypto (CMAC・GMAC・CCM・GCM) と署名・暗号の経路の写しを読んだかを最初に確かめること (今回の発見に 1 件も無い。読んで無かったのか、読んでいないのかを区別できない)。

## 進捗

- [x] 着手する条件が来た項目から、それぞれの issue で扱う (この issue は記録)。2026-12-17 にユーザー指示「これらを対応して」で残りを次のとおり決着して閉じた
  - READ の codec の 2 関数: `SMB2Read.payloadRange(_:)` 1 つに寄せた (commit「refactor: READ の応答の 2 つの decode を 1 つの範囲の計算に寄せる」)。読む field・順・投げる error は同じ。`decodeResponse` は frame 全体を写さなくなった。engine の 4 経路は 121 のまま
  - UTF-16LE の奇数の長さ (readlink): `decodePathBuffer` は奇数の長さを `SMBCodecError.invalidValue` で断る。`uploadDirectory(skipExisting:)` の同名のディレクトリ: skip にした (140 の mput と同じ)。判定は `SMBError.isTakenNameOnFileCreate` 1 つで、smbcli の `uploadUnlessNameIsTaken` も呼ぶ
    (commit「fix: readlink は奇数の長さの名前を断り、uploadDirectory(skipExisting:) は同名のディレクトリを skip にする」)。どちらも推奨を opus の read-only の反証レビューに通し、壊せなかった (ユーザー許可 (2026-12-06) によりレビューの上で推奨を採った)。
    レビューの指摘「copyDirectory にも同じ穴がある」は採らなかった: `copyFile` は先に source を開くので、`fileIsADirectory` が source のもの (一覧の後にディレクトリへ変わった) か宛先のものか決められない。宛先の stat で見分ける案と、採る条件 (copy の同名のディレクトリの報告) を `copyDirectory` の catch のコメントに書いた。
    readlink を断ると `rawData` も返らない点は `SMBReparsePoint` の doc に書いた。変異 3 本はどれも赤
  - NTLM の AV_PAIR・FileId の guard (13 か所。`git grep 'fileId.count == 16'` で数え直した)・(Offset, Length) の検査と `SMBByteReader` の開始位置・named pipe の手順・再帰の判定の順・ライブラリの `nameCollision`: 着手する条件をコードの直近のコメントへ移した
    (`NTLM.targetInfoContainsTimestamp` の直前・`SMBFileIdLedgerKey` の直前・`SMBByteReader` の直前・`SMBSession.listShares` の直前・`recursiveEntryIsIncluded` の直前・`SMBClient.createDirectoryIfNeeded` の直前)
  - CLI の text と JSON の rename の表記 (`renamed-old` と `renamedOldName`): 利用者に見える文言の判断なので、ユーザーに聞く項として [229](../229-chore-ux-audit-low-findings-and-rejections.md) に移した
  - 138 から継続の decoder の表 (まだ入れていない decoder): 足すときは同じ関数を呼ぶ、という記録のまま。表に入れる作業の条件は無く、decoder を次に変えるときに足す
- 139 で解消 (2026-12-06): medium の接続断の分類と終了コードは `SMBFailureKind` 1 つに寄せた (案 A)。表のテストは `SMBFailureKindTests`
- 138 から継続 (2026-12-09): prefix と 1 byte の書き換えを通す表のテスト (`assertDecoderSurvivesPrefixesAndOneByteChanges`) に、まだ入れていない decoder がある: SMB3 の transform header・LSARPC の LookupSids・security descriptor・reparse point・copychunk・allocated ranges・validate negotiate・session setup の flags。足すときは同じ関数を呼ぶ。`DCERPC.decodeBindAck` は本体を frag_length でなく `bytes.count` まで読む。`SMBByteReader.readBytes` の `offset + count` は count が Int.max 近くだと加算で trap しうる (表のテストでは届かなかった)
- 140 から継続 (2026-12-09): ライブラリの `uploadDirectory(skipExisting:)` は upload の衝突 (`nameCollision`) だけを skip にする。Samba 4.19 はディレクトリがある名前への FILE_CREATE に `STATUS_FILE_IS_A_DIRECTORY` を返すので、同名のディレクトリでは skip にならず失敗する (mput は 140 で skip にした)。揃えるかは、ライブラリの挙動の変更として決める
- 141 から継続 (2026-12-09): `mget -r --exclude` がディレクトリを刈らない差 → 解消済み (2026-12-12 に確かめた)。129 で mget も -r と同じ走査を通すようにし (1c8b807・4c6fea2)、
  `appendRemoteBatchGlobEntries` (`BatchCommands.swift`) は再帰の判定より前に各 entry へ `recursiveEntryIsExcluded` を当てる
- 205 から移した (2026-12-10): `SMBByteReader` に開始位置を渡し (init は足さなくてよい。`offset` は既定の値つきの stored property なので、合成の init に `offset:` を渡せる。2026-12-12 に `private(set)` の形を別のファイルから呼んで確かめた)、decode の頭の `Array(bytes.dropFirst(SMB2Header.encodedSize))` (`SMB2Read`・`SMB2QueryDirectory`・change notify など) を写さずに読む形へ置き換える案。
  205 の B の実測 (read_stream で 10% に届かない) で性能の理由は外したので、評価が割れた点 6 (LE 読みの寄せ先) と一緒に、decode の読み方を 1 通りにする目的で決める

- 2026-12-11: 131 は done (L1〜L9 は決着。L8 の残り (DFS の cache のリセットと注入の口・鍵に transport と password を含まない (NT hash の値も含まない: 同じ domain と username で違う NT hash も同じ鍵になる。影響は未確認)・向き先の allowlist) は利用者の需要が出たときに新しい issue で扱う)。この issue への影響は無い
- 2026-12-12: codex のレビュー (1 周目) の指摘で、text と JSON の rename の表記の差・mget の exclude の解消・CLI の親ディレクトリの処理・UTF-16LE の decoder ごとの扱い・隠しファイルの決着・126 の条件・古い名前 (`withOpenedFile`・`appendRemoteRecursiveBatchGlobEntries`・DFS の `decodeUTF16LE`) を直した

- 2026-12-17 (ユーザー指示「これらを対応して」で、条件の来ている項目から片付けた):
  - 転送の停止の優先度: `isReadTransferStopTerminalPriority` と `isTransferStopTerminalPriority` を消し、`SMBTransferStopReason.outranksOffsetFailures` (`SMBTransferWindow.swift`) 1 つにした。
    read と write で分ける意図は無かった (write の関数は M3 の fa229e8 で M2 の e5e5534 を写したもの。分ける理由はどちらの commit にも本文にも無い)。区分は `selectedStopReason` が offset の失敗より先に選ぶ理由と同じ
  - UTF-16LE の encode: 写し 2 か所 (reparse point の `littleEndianBytes`・QUERY_DIRECTORY の search pattern) を `NTLM.utf16le` の呼び出しにした (出す byte は同じ)。
    decode の奇数の長さの扱い (readlink の `decodePathBuffer`) は変えていない
  - UNC の分解: DFS の 3 か所 (`dfsShare`・`dfsRelativePath`・`SMBDfsReferralTarget.parse`) は同じ形 (`/` と `\` の両方を区切りにし、空の部分を捨てる) なので `SMBDfsUNCPath` (`SMB2DfsReferral.swift`) に寄せた。
    error の文は呼び出しごとのまま。TREE_CONNECT の `treeConnectPath` は wire に出す前の厳しい検査 (`\` だけ・空の部分を許さない・ちょうど 4 つ) なので寄せない (`SMBDfsUNCPath` の doc に書いた)。
    root (`\\host\share`) の組み立て 2 か所は、片方が検査の後の作り直しで形が違うので寄せていない
  - `SMBProbe.probe` の retry と frame の受信: 寄せない。理由を `SMBProbe` の doc に書いた (session の reader は actor の上で 1 frame ずつ読むので、共有の関数にすると frame ごとに actor をまたぐ。probe の retry には閉じる session も出す警告も無い)
  - DCE/RPC の fault PDU: `validateResponseFragments` が最初の fragment の fault (call id が合うもの) を先に見て、status つきの error (`DCE/RPC fault status 0x…`) を投げる。
    直す途中で、`decodeResponseStub` の fault の枝が status を offset 20 から読んでいたことが分かった。C706 §12.6.4.7 では status は offset 24 (alloc_hint 4・p_cont_id 2・cancel_count 1・reserved 1 の後)。両方を `DCERPC.faultError` 1 つにして 24 から読む。
    テスト `SMBRPCCodecTests.testPipeTransceiveReportsTheStatusOfAFaultPDU` (IOCTL の応答に fault PDU を返し、status と、pipe をそれ以上読まないことを見る)。変異: status の位置を 20 に戻す → 赤、`validateResponseFragments` の fault の枝を外す → 赤 (`invalid DCE/RPC response fragment correlation`)
  - 停止の優先度の続き (domain-review-on-session で見つけた写し): `SMBTransferWindow.selectedStopReason` の offset の候補と `hasHigherPriorityStopThanReadBoundary` が同じ分類を switch で書いていたので、`outranksOffsetFailures` を使う形にした (挙動は変えない。転送のテスト 171 本・0 failures)
- 2026-12-17: 136 は done になった (残りの条件は各コードの直近のコメントへ移した。SMB2ReadCodecs.swift は分けないと決めた)
