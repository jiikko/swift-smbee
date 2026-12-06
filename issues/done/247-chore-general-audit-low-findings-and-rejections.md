# 247 (chore): general の監査の low の発見と、起票しなかった指摘の記録

起票日: 2026-12-05

## 概要

general の監査 (2026-12-05。forge Minimum+。swift-language-expert・architecture-reviewer・swiftui-test-expert の 3 体 + クロスレビュー。読んだ木は master の 2a677cb) のうち、単独の issue にしなかったものの記録。次の監査が同じ候補を出し直さないために残す。

全数: 統合の出力は high 0・medium 5・low 13・外した候補 3・意見が割れた点 4。

| 統合の出力 | 行き先 |
|---|---|
| medium-1、low-10・11・12 | [242](../242-bug-connect-stops-at-first-timed-out-address.md) |
| medium-2、low-9 | [243](../243-bug-overwrite-download-metadata-differs-between-darwin-and-linux.md) |
| medium-3・5、low-13、意見が割れた点 1・4 | [244](244-docs-release-process-and-tags-missing-while-docs-assume-them.md) |
| medium-4、意見が割れた点 2 | [245](../245-test-declared-minimum-macos-15-never-exercised.md) |
| low-1・2・7・8、外した候補 2 | [246](246-docs-agent-instructions-and-reference-docs-drift.md) (外した候補 2 は記録 5) |
| low-3 | 記録 1 |
| low-4、外した候補 3、意見が割れた点 3 | 記録 2 |
| low-5 | 記録 3 |
| low-6 | 記録 4 |
| 外した候補 1 | 記録 5 |

## 記録

### 1. NWConnectionTransport を実サーバで確かめる自動の検査が無い

- 該当: `Sources/SMBee/NWConnectionTransport.swift`、`Tests/SMBeeTests/NWConnectionTransportTests.swift` (loopback が使えないと `XCTSkip`)、`.github/workflows/e2e.yml` (Linux だけ。Linux に Network.framework は無い)。
- 起票しない。[148](../148-bug-nwconnection-transport-errors-bypass-connection-loss-classification.md) を直すときに、container の Samba に対する E2E (接続 → 一覧 → 読み取り) を 1 本足すかを決める。CI で上の skip が実際に起きているかは未確認。

### 2. pre-push の検査が Package.swift / Package.resolved の変更を見ない

- 該当: `bin/hooks/pre-push`、`bin/e2e/smoke-all` (印は `Sources/SMBee` の subtree の hash に結び付く)。依存 (swift-crypto) を上げても、手元の smoke の印は古いまま有効。
- 意見が割れた。2 体は印の鍵に `Package.resolved` の hash を入れる案、1 体は「手元の smoke は macOS で走り、Linux の暗号の実装 (BoringSSL) の退行は捕まえない。それは CI の Linux の E2E が見る」として外した。
- 起票しない。残る価値: macOS の側の暗号の経路は手元の smoke でしか実サーバと照合されないので、CLAUDE.md の「smoke が要る変更」に「依存の更新」を足す。[230](../230-security-swift-crypto-pin-in-advisory-range-and-upper-bound-blocks-fixes.md)・[231](../231-chore-swift-dependencies-have-no-update-path.md) で依存を上げるときに、この 1 行を一緒に入れる。

### 3. glob の照合が、大小・正規化・OS の差を決めていない

- 該当: `Sources/smbcli/BatchCommands.swift` の `globMatches` と `Sources/SMBee/SMBLocalTransferHelpers.swift` の `smbGlobMatches`。どちらも `fnmatch(pattern, name, 0)`。
- 大文字と小文字を区別し、NFC / NFD の違う名前は一致しない。`fnmatch` の多バイトの扱いは Darwin と glibc で違いうる。SMB の名前はふつう大小を区別しないので、利用者の期待と食い違いうる。実行して確かめてはいない。
- 起票しない。同じ照合が 2 か所にあることは [129](../129-bug-smbcli-mget-recursive-bypasses-library-guards.md) が扱う。129 で 1 つに寄せるときに、大小と正規化の扱いを決めて文書に書き、非 ASCII の名前の表のテストを先に書く。`FNM_CASEFOLD` を足すだけでは OS の差と正規化の差が残る。

### 4. `SMBError.cancelled` が実質届かず、exit code の文書と食い違う

- 該当: `Sources/SMBee/SMBError.swift` の `SMBError.cancelled(status:operation:)`。サーバの `STATUS_CANCELLED` は `CancellationError` に変換される (`docs/api-stability.md` の Error contract にもそう書いてある) ので、この case が利用者へ届く経路は LSA RPC の status だけ、というのが監査の報告。ただし `SMBError.swift` には、汎用の status の変換で `SMB2Status.cancelled` を `.cancelled(status:operation:)` にする枝がある。どの呼び出しがこの枝を通るかは追っていないので、「届かない」は未確認。
- 起票しない。[139](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md) が error の分類と exit code の表を直すので、そのときに、この case へ届く経路を数えてから、deprecated にするか届く経路を文書に書くかを決める。

### 5. 外した候補

- Static Linux SDK (musl) で `Glibc` の import が通らない: 計画も需要も無い配布の形への推測。再提起の条件は、musl での配布を実際に始めるとき。
- swift-docc-plugin を依存に足し、CI で DocC の警告を error にする: リンク 2 本の直しに対して重く、利用者の依存の解決に載る。plugin・依存が利用者の build に載る実害は [233](../233-chore-dependency-audit-low-findings-and-rejections.md) の記録 1 にある。直しは [246](246-docs-agent-instructions-and-reference-docs-drift.md) の 2。
- pre-push の印の鍵に `Package.resolved` の hash を入れる: 記録 2。

## 攻めたが見つからなかった範囲

監査の 3 体の報告は、先に回した 22 タイプの issue (124 以降) と重なる候補を出し直していない。high は 0 件。

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

242〜247 の本文を「誤りだという前提」で読ませた。P1 3・P2 8・P3 11。P1 と P2 は実物 (master の 2a677cb) で確かめてから反映した。

- P1 (242): 「timeout を指定していなければ次の宛先へ進む」は誤り。SO_ERROR が `ETIMEDOUT` なら `timedOut` を throw するので、指定が無くても 2 つ目を試さない。発火条件から timeout の指定を外した。
- P1 (245): iOS の利用者がいる前提の記録 (done/071) と、macOS 13 → 15 への引き上げの承認 (done/106) が既にある。「未決」の書き方を、宣言と記録の食い違いに直した。
- P1 (247): 記録 5 の「依存を増やさない方針 (231・233)」は、どちらの issue にも書かれていない。根拠を 233 の記録 1 に直した。
- P2: 242 の上限は宛先ごと・throw を入れた commit に意図の記述が無い・名前解決の差し替え口は 191 が既に案に入れている。243 の 0o666 は意図して選んだ値・README の data fork only との関係。244 の配布は `todo2.md` と `api-stability.md` が対象外と決めている・値の enum への案内は既にある。246 の「CLAUDE.md に無いもの」は強すぎた (統計の中身はリンク先から届く)・`AGENTS.md` に無いものに smoke の条件が抜けていた。
- P3: 242〜246 に読んだ木の SHA が無かった。243 の `smbReplaceItem` は directory の置き換えにも使う・`replaceItemAt` を避ける理由の出典は doc コメント。244 は 063・168 も release note を前提にしている。245 は `TaskExecutor` を使うファイルが 3 つ。246 は coverage.md の別の行の internal の名前。247 は記録 4 の「届かない」が未確認。
- 崩せなかった主張: 242 の `catch` の 2 行と、全部の宛先が失敗したときの `socketFailure("connect failed")`。243 の Linux の枝に mode・所有者を写す処理が無いこと。244 の tag 0 件 (手元の ref)・`SMBee.version` が `"0.0.1"`・CHANGELOG が無いこと。245 の workflow に `macos-15` が 0 件。246 の DocC のリンク 2 本と SIGPIPE の語が 0 件。行番号での pin とリンク切れは 0 件。

## 進捗

- [x] 記録を残す
- [x] 反証レビューの指摘を反映する
- 139 で継続 (2026-12-06): error の分類と終了コードの表は `SMBFailureKind` と docs/smbcli-exit-codes.md に入った。この case に届く経路を数えて決める作業は残る
- [x] 記録 4 を決めた (2026-12-07。commit「LsarLookupSids の結果の STATUS_CANCELLED も CancellationError にし…」)
- [x] 記録 1〜3 の続きを、行き先の issue (148・231・129) に「247 から継続」の行として写した。記録 5 は却下のまま残す

### 記録 4 の決着 (2026-12-07)

ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。

`SMBError.cancelled(status:operation:)` を作るのは `SMBErrorMapper.map` だけで、map を直接呼ぶのは 4 か所。
本番で STATUS_CANCELLED を `.cancelled` にしていたのは、そのうち 1 か所だけだった。LsarLookupSids の RPC の結果を読む `LSARPC.decodeLookupSidsResponse`。

- SESSION_SETUP#1 は前段で `throwIfFailure` を通す。
- IOCTL の pipe transceive は、`SMB2Ioctl.decodeResponseWithStatus` が許可外の status を `throwIfFailure` に通す。
- 残る 1 か所は固定の `bufferTooSmall` を渡す。

私の最初の推奨は「case を残し、LsarLookupSids からだけ来ると doc に書く」だった。レビューはこれを反証した。
同じ `lookupSIDs` の中で、LsarOpenPolicy2 の結果は `throwIfFailure` を通る (`CancellationError`)。この非対称を契約にしてしまう。
私はここで「smbcli の exit code が 1 と 5 に分かれる」とも書いたが、誤りだった (commit message にも同じ誤りがある)。
smbcli が `lookupSIDs` を呼ぶのは `acl --resolve-sids` の 1 か所だけ。その catch は、`Task.isCancelled` でなければ warning を出して名前なしで続ける。exit code は前後で変わらない。`docs/api-stability.md` の「サーバの STATUS_CANCELLED は CancellationError」とも食い違う。

採った形:

- LsarLookupSids の結果も `throwIfFailure` を通すようにした。STATUS_SOME_NOT_MAPPED と STATUS_NONE_MAPPED は今までどおり受ける。これで本番に `.cancelled` を作る経路は無い。
- case は利用者の switch を壊さないために残し (deprecated にもしない)、doc に「SMBee は作らない」と書いた。`SMBFailureKind.cancelledStatus` の doc も合わせた。
- `docs/api-stability.md` の「Breaking changes」に 1 行足した (244)。
- テスト: `SMBRPCCodecTests.testLSARPCStatusCancelledInEitherReplyIsCancellationError`。実装を旧い `map` に戻すと、このテストだけが落ちることを確かめた (mutate-verify rc=0)。

### push の前の敵対的レビュー (2026-12-07、opus 1 体。247・246・244・245 の 4 commit)

P1 0・P2 1・P3 6。全部を実物で確かめて直した (commit「敵対的レビューの指摘を直す…」)。

- P2: 「Breaking changes」の 249 の行が、再帰の delete の変化を落としていた (途中で空でなくなった directory が失敗として出る)。行を書き足した。
- P3: 上の exit code の誤り。DocC の `catch is CancellationError` の例のコメント (サーバの STATUS_CANCELLED も来る。`Task.isCancelled` で分ける)。
  `SMBConnectFailure.Reason` の doc の「fallback branch」。一覧の「every other server STATUS_CANCELLED」は言い過ぎだった (NetrShareEnum の WERROR は `unsupported` になる)。
  CLAUDE.md へ移した性能の報告の要件が、codec のバグ修正すべてに掛かる読み方になっていた (旧 AGENTS.md どおり 2 文に分けた)。
  macOS 15 の probe は beta の Xcode を選びうるので、245 に結果を書くときに選ばれた Xcode の行を添える。
- あわせて `SMBErrorMapper.map` の doc に、サーバの status には先に `throwIfFailure` を通すことを書いた (この誤りが再び入りうる唯一の場所)。
- 壊せなかった点: 条件の書き換えの同値性 (status 0・許可された status・他の失敗)。「SMBee は `.cancelled` を作らない」(`allowedStatuses` に STATUS_CANCELLED を入れる呼び出しも 0 件)。
  probe が push の run と verify-agent-push の判定に干渉しないこと。旧 AGENTS.md の項目の行き先。SIGPIPE の記述と実装の一致。
