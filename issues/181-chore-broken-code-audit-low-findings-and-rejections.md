# 181 chore: broken-code 監査 (2026-12-05) の low の発見と、外した候補の記録

起票日: 2026-12-05
関連: [175](done/175-bug-smbcli-setacl-places-allow-aces-before-deny.md), [176](done/176-bug-allocated-ranges-silently-truncated-on-buffer-overflow.md), [177](done/177-bug-allocated-ranges-query-opens-file-with-write-access.md), [178](done/178-bug-server-side-copy-retries-chunk-limits-without-progress-check.md), [179](done/179-bug-query-directory-buffer-ignores-negotiated-max-transact-size.md), [180](done/180-bug-dfs-following-api-ignores-host-argument.md), [134](done/134-refactor-dfs-resolution-embedded-in-one-shot-client.md), [138](done/138-bug-dcerpc-bind-ack-traps-on-short-input-unchecked-le-readers.md), [139](done/139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [146](146-chore-duplication-audit-low-findings-and-rejections.md), [147](147-chore-polymorphism-audit-findings-and-rejections.md), [168](done/168-security-negotiate-preauth-salt-is-all-zero.md)

## 概要

2026-12-05 の broken-code 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合。読んだ木は 598b435) の全数勘定と、個別の issue にしなかった
発見・外した候補を記録する。監査は done/123・124〜174 を読んだ上で回した。どの発見もコードを読んで導いたもので、実行でも実サーバでも再現していない。
仕様 (MS-SMB2・MS-NLMP・MS-DTYP・C706) の条文はどの体も照合していない。下の記録の多くは「そう応答するサーバがあるか」が未確認で、
**推測で防御を足さず、該当の応答を wire trace か fixture で確かめてから直す**。

## 全数勘定

統合の出力: high 1 / medium 6 / low 13 / 外した候補 3 / 評価が割れた点 4 (統合の要約文は low を 14 件と書いたが、見出しは 13)。

| 統合の項 | 行き先 |
|---|---|
| high: `setacl` の ACE の並び | 175 |
| medium: `allocatedRanges` が `BUFFER_OVERFLOW` で切れる | 176 |
| medium: `allocatedRanges` が書き込み権限で開く | 177 |
| medium: server-side copy の上限の再試行 | 178 |
| medium: QUERY_DIRECTORY と MaxTransactSize | 179 |
| medium: DFS の `host` 引数 | 180 |
| medium: [未確認] `changeNotifyOnce` と空の `STATUS_SUCCESS` | 下の記録 1 |
| low 13 件 | low-1〜12 は下の記録 2〜13。low-13 は発見ではなくテストの方針 (「medium の 3 件は E2E の前提に合わせて見えなくなっていた。unit の台本だけだと自己往復になる」) で、177・180 のテストの節に入れた |

評価が割れた点 4: `setacl` を直す層 (175)・179 の重要度 (179)・DFS の `host` の意味 (180)・`allocatedRanges` の方式 (176)。

## 記録 (個別の issue にしなかった発見)

1. **[未確認] `changeNotifyOnce` が、変更が buffer に収まらなかったときの空の `STATUS_SUCCESS` を overflow として扱わない可能性** (`SMBClient.swift`)。
   `STATUS_NOTIFY_ENUM_DIR` は扱っている。Samba が空の SUCCESS を返す枝があるというのは挙げた体の記憶で、他の体は見ていない。
   条件: Samba の E2E で、CHANGE_NOTIFY の間に 64 KiB に収まらない数の変更 (数千ファイルの作成) を起こし、応答の status と長さを採る。
   今のコードでは、空の SUCCESS の OutputBufferOffset が 0 なら `SMB2ChangeNotify.decodeResponse` が `SMBCodecError.truncated` を投げ、72 なら `.changes([])` になる (どちらも再走査の合図にならない)。
   空の SUCCESS が来るなら `requiresRescan` として扱う。来ないなら、ここに「来なかった」と書いて閉じる
2. **ServerGuid / ClientGuid の wire のバイト順が MS-DTYP の GUID と違う** (`UUID.smbWireBytes` / `init(smbWireBytes:)`。`SMBNegotiate.swift`)。
   Data1〜Data3 を little-endian にしていない。照合は両辺が同じ関数を通るので通信は壊れず、違うのは `smbcli probe` の `serverGuid` の表示と、公開の `SMBProbeResult.serverGuid` を読む利用者に返る値
   (Windows の表記と並びが違う)。既存のテストは自己往復で、逆でも緑。直すなら固定の bytes を期待値にする。表示だけ直すか codec まで直すかを先に決める
3. **`SMB2CreateRequest.setSecurity` は owner / group だけを変えるときも WRITE_DAC を求める**。WRITE_OWNER だけを持つ利用者の `setacl --owner` が
   `ACCESS_DENIED` になり、help の「Requires WRITE_OWNER access」と食い違う。直すなら、書く対象 (owner / group / DACL) から desiredAccess を導く。条件: 175 と同じ作業で
4. **[未確認] NTLM の AUTHENTICATE が KEY_EXCH を、CHALLENGE に無くても立てる** (`NTLM.makeType3`。匿名の `makeAnonymousType3` は落としている)。
   Samba・Windows・macOS は KEY_EXCH を返すので今の profile では起きない。条件: KEY_EXCH を返さないサーバの報告があったとき、または 147 の「D1: 資格情報の種別」を触るとき
5. **[未確認] `SPNEGO.unwrapNTLMToken` が DER の長さを読まず、NTLMSSP の token の後ろの要素まで切り出す**。1 往復目の応答に mechListMIC を付けるサーバがあると、
   MIC の入力に余分な bytes が入る。そういうサーバの実例は未確認。直すなら OCTET STRING の長さで切る
6. **[未確認] `LSARPC.decodeLookupSidsResponse` が、Sid が NULL の domain の entry を読むと位置がずれる** (名前の buffer の方は NULL を扱っている)。
   NULL を返すサーバの実例は未確認 (1 体は実例を示せないとして外した)。直すなら referent が 0 でないときだけ SID を読む
7. **[未確認] `DCERPC.decodeResponseStub` が alloc_hint = 0 の応答で stub を 0 byte と読む**。C706 は alloc_hint を目安とし 0 を許す (条文は未照合)。
   直すなら stub の長さを frag_length と auth_length から決める。条件: 138・146 の DCE/RPC の作業と同じ変更で
8. **[未確認] `queryDirectory` が、"." と ".." を除いた後のページが空だと列挙を終える**。1 ページ目に "." と ".." だけを返すサーバがあると、中身が空に見える。
   直すなら終わりの合図を `STATUS_NO_MORE_FILES` だけにする。そう応答する実サーバは未確認
9. **[未確認] `dfsPathSuffix` が、Samba で測った PathConsumed の扱いを Windows にも当てている** (`SMBClientAPI.swift`)。Windows の DFS namespace で未実測。
   条件: [134](done/134-refactor-dfs-resolution-embedded-in-one-shot-client.md) で DFS の解決を切り出すとき、または Windows での確認ができるとき
   → 134 (2026-12-10) は `dfsPathSuffix` を変えずに `SMBDfsResolver` から呼ぶ形にした。Windows で未実測のまま (継続)
10. **`lookupSIDs` が SID を 1 つの PDU に全部詰める**。未解決の SID がおよそ 115 個 (28 byte の domain SID で 4280 byte の PDU に入る数。見積もり) を超える ACL で、bind で申し出た fragment の上限 4280 を超える
    (`decodeBindAck` は max_xmit / max_recv を読み飛ばすので、サーバが返した上限は控えていない。サーバの応答は未実測)。
    直すなら 100 件ずつに分けて呼ぶ。`smbcli` の `lookupUnknownSIDs` の `try?` は失敗の理由を捨てている (error-handling の監査で扱う)
11. **`STATUS_USER_SESSION_DELETED` / `STATUS_NETWORK_SESSION_EXPIRED` が `SMBErrorMapper` の表に無く `.unsupported` になる**。再接続の対象にならず、
    `smbcli` の終了コードも接続の失敗にならない。条件: [139](done/139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md) (接続の断の分類を 1 つにする) と同じ作業で
12. **SRVSVC の NetrShareEnum の WERROR を、NTSTATUS 用の `SMBError.unsupported` に入れている** (`SRVSVC.decodeNetrShareEnumResponse`)。
    WERROR 5 (access denied) が「未対応」に見える。条件: 139 と同じ作業で、WERROR からの対応を 1 か所に作る
13. **公開の `SMBNegotiateCodec.encodeRequest` が、0x0311 を含まない `offeredDialects` でも 3.1.1 の negotiate context を付ける**。ライブラリの中の呼び出しは必ず
    0x0311 を含めるので、届くのは codec を直接使う利用者だけ。1 体は correctness ではなく公開の面が広いことの問題とした。条件: [168](done/168-security-negotiate-preauth-salt-is-all-zero.md) で
    同じ関数の引数を変えるとき (入力を断るか、可視性を狭める)
    → 2026-12-10 に 168 と同じ batch で直した (`fix: 0x0311 を含まない NEGOTIATE に negotiate context を付けない (issue 181 の 13)`)。
    MS-SMB2 2.2.3 に従い、0x0311 が無いときは context を付けず、ClientStartTime の 8 byte を 0 にする。
    connect は 0x0311 を必ず含むので、ライブラリが送る bytes は変わらない

## 外した候補 (再提起の条件つき)

- **`encodeRequest` が 0x0311 の無い入力で context を付ける点を correctness の発見として扱う**: ライブラリの中の呼び出しは必ず 0x0311 を含めるので、公開の面の広さの問題として記録 13 に残した
- **GUID の修正で smoke の 3 profile を前提に手順を組む**: 変わるのは表示だけになりうるので、直す範囲を先に決める (記録 2)
- **既にある issue と重なるもの**: 145・146・138・139・150・155・164・165・166・168・171・124・127 と done/102 の項 8。各体が重なりを確かめて発見から外した。
  再提起の条件を満たす新しい証拠は無かった

## 進捗

- 2026-12-05: [177](done/177-bug-allocated-ranges-query-opens-file-with-write-access.md) で解消 (allocatedRanges は読み取りだけの CREATE で開くようになった (読み取り専用の share の E2E つき))。この issue は継続
- 2026-12-05: [178](done/178-bug-server-side-copy-retries-chunk-limits-without-progress-check.md) で解消 (COPYCHUNK の上限の応答は、最後に進んだ後の回数だけを数え、進まなければ止まる)。この issue は継続
- 2026-12-06: [179](done/179-bug-query-directory-buffer-ignores-negotiated-max-transact-size.md) で解消 (QUERY_DIRECTORY・QUERY_INFO・CHANGE_NOTIFY の出力の長さを交渉した MaxTransactSize で絞る。32 KiB の profile の E2E つき)。この issue は継続
- 2026-12-06: [176](done/176-bug-allocated-ranges-silently-truncated-on-buffer-overflow.md) で解消 (allocatedRanges は BUFFER_OVERFLOW の続きを問い直して一覧を全部取り切る。4096 を超える範囲の E2E つき)。この issue は継続

- [x] `setacl` の ACE の並びは 175 で解消 (2026-12-05)。記録 3 (owner / group だけを変えるときも WRITE_DAC を求める) は 175 では触っていない (継続)
- 139 で継続 (2026-12-06): 139 は `SMBErrorMapper` の status の表と WERROR の対応を変えていない。11・12 は未着手のまま (分類を足すなら `SMBFailureKind` の写しに入る)

## 結果 (2026-12-11)

| 記録 | 結果 |
|---|---|
| 1 | Samba で測った: 受け取り側の callback を止めている間に 100 字の名前のファイルを 400 個作ると (64 KiB に収まらない)、次の CHANGE_NOTIFY は STATUS_NOTIFY_ENUM_DIR で答え、`.overflow` になる (smb302・smb311 の両 profile)。空の SUCCESS は来なかった。E2E `testChangeNotifyOverflowingTheBufferReportsOverflow` で固定 (overflow を `.changes([])` と読む変異で赤)。Samba 以外のサーバが空の SUCCESS を返す報告があれば再提起 |
| 2 | 直した: `UUID.smbWireBytes` / `init(smbWireBytes:)` を MS-DTYP 2.3.4.2 の並びに (表示と codec の両方。codec 1 か所で直るので分けなかった)。`DCERPC.encodeSyntax` が同じ並びを手で組んでいたので寄せた (bind は Samba で通っていた = 新しい並びの裏付け)。期待値は Python の `uuid.UUID(bytes_le=)` で作った固定値。VALIDATE_NEGOTIATE の照合は同じ関数の両辺なので変わらない。docs/api-stability.md に行 |
| 3 | 直した: CREATE の desiredAccess を書く対象から導く (`SMB2SetInfo.securityAdditionalInformation` に寄せた)。owner / group だけなら WRITE_OWNER だけ。unit で固定 (WRITE_DAC を常に付ける変異で赤)。**未確認**: Samba で WRITE_OWNER だけの open が通るかは E2E で見ていない (既存の E2E は owner の書き込みの `accessDenied` を握っている)。求める権限が減るだけなので、前より断られることは無い |
| 4〜9 | 記録のまま (サーバの実例が無い。各項の条件で再提起) |
| 10 | Samba で測った: 301 件の SID を 1 つの request で送ると `invalid DCE/RPC response fragment correlation` で失敗した (直す前の E2E)。50 件ずつ分けて呼ぶ (`LSARPC.lookupSidsPerRequest`。sub-authority 15 個の SID 50 件で 4280 以下を unit で固定、100 件の変異で 7672 byte で赤)。分けた後は E2E で 301 件が返り、`S-1-1-0` は Everyone。なお、fault の PDU も「correlation」の誤りとして投げるので (`DCERPC.validateResponseFragments` が type を先に見る)、Samba が返した PDU の種類はこの message から読めない |
| 11 | 直した: `SMBFailureKind` で `.unsupported` の 0xC0000203 / 0xC000035C を `.connectionLost` に (issue 223 と同じ形。`SMBError` は変えない)。watch の再接続・再接続の再試行・smbcli の終了コード 5・shared session の再帰の操作が変わる。one-shot の再試行と後片付けの warn は変わらない。署名した session では、署名の無いこの status は先に codec の誤りで接続を閉じるので、`.unsupported` で届くのは署名しない session だけ (反証レビューの指摘) |
| 12 | 直さない: issue 223 (fc60c5d) が「NetrShareEnum は WERROR を `status` に入れる」と `SMBError.unsupported` の DocC に書いた。WERROR を返すサーバの実例が出たら、WERROR の対応を 1 か所に作る |

検証: Linux 全体 1274 本 0 failures、E2E smb302・smb311 (28 本) 失敗 0、`make lint` 0 件、macOS の `swift build` rc=0。

反証レビュー (opus): P1 無し。P2 GUID の変更が api-stability に無い → 行を足した。P3 再接続の再試行の記述・301 と 300 の食い違い → 直した。P3 owner だけの E2E が無い → 上の 3 に記録。

