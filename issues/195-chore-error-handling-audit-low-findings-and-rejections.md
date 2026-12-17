# 195 chore: error-handling 監査 (2026-12-05) の low の発見と、外した候補の記録

起票日: 2026-12-05
関連: [187](done/187-design-library-has-no-always-on-warn-sink-for-swallowed-failures.md), [188](done/188-bug-self-initiated-transport-close-cause-never-reaches-waiters.md), [189](done/189-bug-watch-auto-reconnect-has-no-backoff-and-retries-non-connection-errors.md), [190](done/190-bug-continue-on-error-records-cancellation-and-connection-loss-as-item-failures.md), [191](done/191-bug-connect-failures-retried-as-connection-loss-and-cause-discarded.md), [192](done/192-design-overwrite-upload-truncates-destination-before-transfer-succeeds.md), [193](done/193-docs-cleanup-failed-file-resource-documented-but-never-thrown.md), [194](done/194-bug-mput-recursive-local-walk-skips-unreadable-directories-silently.md), [125](done/125-refactor-operation-bodies-copied-across-three-entry-layers.md), [139](done/139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [146](146-chore-duplication-audit-low-findings-and-rejections.md), [173](done/173-bug-smbcli-transfers-leave-temp-files-on-ctrl-c.md), [174](done/174-chore-resource-leaks-audit-low-findings-and-rejections.md), [181](done/181-chore-broken-code-audit-low-findings-and-rejections.md)

## 概要

2026-12-05 の error-handling 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合。読んだ木は 3b0f42a。Sources・Tests・docs は b48b265 と同じ) の全数勘定と、個別の issue にしなかった
発見・外した候補を記録する。監査は done/123・124〜186 を読んだ上で回した。どの発見もコードを読んで導いたもので、build も実行もしていない。

監査の中心は 4 点だった: ライブラリに常に出る warn の出口が無い (187) / 失敗の原因が別の error に置き換わる経路が複数ある (188・190・191) /
watch の再接続に待ちが無い (189) / 上書きの upload が途中の失敗で元の内容を失う (192)。
相互の反証では、warn の出力先・接続の断の分類 (139) を先に決める順・公開の enum の形の変更、の 3 点が共通の論点になった。

## 全数勘定

統合の出力: high 0 / medium 12 / low 12 / 外した候補 2 / 評価が割れた点 2 (統合の要約文は medium を 10 件と書いたが、見出しは 12)。

| 統合の項 | 行き先 |
|---|---|
| medium-1: 常に出る warn の出口が無い / medium-12: 握り潰しの形を止める lint が無い | 187 |
| medium-2: `terminateTransportWithoutJoin` の原因が届かない | 188 |
| medium-3: watch の再接続に待ちが無い / medium-4: reconnect 自身の失敗も再試行する | 189 |
| medium-5: continueOnError が取り消しと接続の断を記録する / medium-6: `SMBRecursiveFailure.error` が型を落とす | 190 |
| medium-7: 接続前の失敗を再試行して原因を落とす / medium-8: `connectBlocking` が理由を捨てる | 191 |
| medium-9: 上書きの upload が元の内容を失う | 192 |
| medium-10: `cleanupFailed(.file)` を作るコードが無い | 193 (193 で解消: `.file` は 209 から投げる。`.session` を deprecated にし、文書を投げる所に合わせた) |
| medium-11: `mput -r` の走査が読めない directory を飛ばす | 194 |
| low-6・10・12 (warn に出すだけのもの) | 187 の一覧 |
| low-1〜5・7〜9・11 | 下の記録 1〜9 |

評価が割れた点 2: warn の出力先 (187 の対応方針)・親 directory の作成の `nameCollision` を今直すか (記録 7)。

189・190 で解消 (2026-12-11 に done)。medium-6 は `SMBRecursiveFailure.underlying` を足して閉じた。

## 記録 (個別の issue にしなかった発見)

「監査の報告」と書いたものは、起票のときに数え直していない。

1. **upload の失敗の経路で `progress.finish()` を呼ばず、throw の後に `onProgress` が届きうる** (3 か所: `SMBSession.write(data:)` (`upload(data:)` と one-shot の `upload(data:)` が通る)・`SMBClientSession.upload(path:overwrite:totalBytes:nextChunk:)`・`upload(fileURL:)`。
   download の側は呼んでいる)。174 の記録 3 が挙げた 2 つは後ろの 2 つで、`SMBSession.write(data:)` が 3 つ目。条件: 170 か 192 で upload の失敗の経路を触るときに、
   3 か所の catch で throw の前に `finish()` を待ち、「error の後に `onProgress` を呼ばない」を DocC の Callbacks に書く。テストは throw の後に callback が来ないことを回数で見る
2. **`smbcli getacl` の `lookupUnknownSIDs` が `try?` で失敗の理由と取り消しを捨てる** (`SMBCLI.swift`。181 の記録 10 が error-handling に回した点)。
   SID の名前が引けないと、理由を出さずに SID のまま表示する。Ctrl-C と操作の期限切れも捨てて先へ進む。条件: 138・146 の DCE/RPC の作業か 167 (出力の整形) と同じ変更で、
   取り消しと期限切れは投げ直し、それ以外は stderr に 1 行の warning を出して続ける (`--json` の stdout は壊さない)
3. **[未確認] `smbcli watch` が `CancellationError` を全部 Ctrl-C とみなして終了コード 0 にする**。サーバが CHANGE_NOTIFY を `STATUS_CANCELLED` で終わらせる場面
   (見ている directory の削除・tree の切断・別の接続からの LOGOFF) があると、異常の終了が正常に見える。`STATUS_CANCELLED` を `CancellationError` に写すこと自体は
   `docs/api-stability.md` と done/102 で決めた仕様なので変えない。条件: container の Samba で上の 3 つの場面の status を採る。来るなら、SIGINT が来たかの flag (173 の SIGINT の扱いと同じ場所。
   handler と main の Task で共有するので排他つきの値にする) を見て、立っていなければ error として返す。来なければ「来なかった」と書いて閉じる
   → 2026-12-12 (codex のレビューで判明): 173 (7999c65「Ctrl-C で転送を取り消して一時ファイルを片付け、SIGINT で終わる」) が、ここに書いた直し方を既に入れていた。
   `SMBCLIMain.main` は `SMBCLIInterruption.wasInterrupted` (排他つきの SIGINT の記録) が立っているときだけ `stopsOnInterrupt` の command (watch) を 0 で終える。
   SIGINT が無い `CancellationError` は `SMBFailureKind.cancellation` → 終了コード `other` で失敗として終わる。サーバが `STATUS_CANCELLED` を返すかに関わらず正常に見えることは無いので、status の実測は要らない。解消
4. **[未確認] `POSIXSocketTransport.receiveBlocking` が `EINTR` を再試行しない** (send の側は再試行する、と監査は報告した)。`socketError` は `EINTR` を `EBADF` と並べて意図して `connectionClosed` に写している
   (close による割り込みの扱い) ので、直す前にその理由を読む。Linux で `SO_RCVTIMEO` つきの socket の `recv` が
   signal で `EINTR` を返すと、session が切れる。再現していない。条件: Linux の container で signal を送って `EINTR` が実際に届くかを測る。届くなら、接続が終わっていないときの `EINTR` は読み直す。
   `shutdown` の後、終わりの印が立つ前に `EINTR` が来る順があるかも同時に確かめる
   → 2026-12-12: 測って直した。C の probe (socketpair の recv を別の thread で待たせ、`pthread_kill` で SIGUSR1 を送る) の結果:
   Linux 6.18 (CI と同じ swift の image) は `SO_RCVTIMEO` つきなら handler が `SA_RESTART` でも `EINTR` を返す (signal(7) のとおり)。`SO_RCVTIMEO` 無しの `SA_RESTART` は自動で読み直す。
   macOS 27.0.1 は `SA_RESTART` なら読み直し、`SA_RESTART` 無しなら Linux と同じく `EINTR`。つまり、ライブラリを使うプログラムが `sigaction` で handler を入れると、受信の thread に当たった signal で session が切れていた。
   smbcli は SIGINT を `SIG_IGN` + `DispatchSource` で受けるので、smbcli 自身では起きない。
   close は signal ではなく `shutdown(SHUT_RDWR)` で受信を起こし、終わりへの遷移が同じ lock の中で descriptor を retired にしてから shutdown する (`transitionToTerminal` → `retireAndInterruptDescriptors`)。
   なので `EINTR` を「close による割り込み」と読む理由は無かった (`socketError` の先頭の `isConnectionTerminal()` が close を先に拾う)。
   直し方: `receiveBlocking` は `EINTR` のとき、ループの頭で descriptor がまだ使えるかを見てから読み直す。send の側の読み直しと合わせて、socket の timeout が設定されていれば、
   呼び出しの始まりから timeout が過ぎた後の `EINTR` は `timedOut` にする (`checkInterruptedCallWithinTimeout`。来続ける signal が読み直しのたびに timeout を最初から数え直させ、上限を越えて待たせるのを止める。
   send は前から読み直していたが、この上限が無かった)。`socketError` の `EINTR` → `connectionClosed` の分岐は届かなくなったので消した
   検証: 変異で赤を確認 (受信の読み直しを外す / ループの頭の descriptor の確認を外す / timeout の判定を外す / 境界の `>=` を `>` にする)。Linux の container で単体 1320 本・failure 0、
   E2E (Linux の container から Apple container の Samba) が smb302-encrypted-required 58 本 (skip 20)・smb311-signing-required 58 本 (skip 28) で failure 0 (この Mac では `make smoke` が動かないので代わりに回した)。
   反証レビュー (opus の read-only 1 体): hang・空回り・errno の読み違い・呼び出し元への影響は壊せなかった。採った指摘: signal で割り込まれた呼び出しは、読み直しのたびに socket の timeout が最初から数え直されるので、
   timeout のおよそ 2 倍まで待ちうる (`init(timeout:)` の doc と `docs/api-stability.md` に書いた。残り時間で待ち直す形 (SO_RCVTIMEO を縮める・poll してから recv) は、2 倍で困る利用者が出てから考える)。
   timeout が無いときは時計を読まない形にし、境界 (`>=`)・timeout が無いとき・send は timeout で接続を終え recv は終えないこと、をテストに足した。
   記録だけ: writer が 0 か範囲外の値を返したときの `socketError(operation: "send")` は直前の errno を読む。それが EINTR なら前は `connectionClosed`、今は `socketFailure`。live の send がこの組を返す条件は見つかっていない
5. **`SMBSessionSecurityContext.init` の `try? prepareSigningContext()` は本番では到達しない** (3 体一致。本番は connect の中で `try` つきで呼ぶ)。
   条件: 121 でこの型を触るときに、init では用意せず呼ぶ側に任せるか、引数つきの init を `ForTesting` の名前に寄せる
   → 2026-12-12 (codex のレビューで訂正): 「到達しない」は言い過ぎ。本番の factory (`SMBSessionFactory`) も `SMBSession` の init からこの init を通り `try?` を実行するが、鍵は nil なので用意するものが無く、握り潰す失敗が無い。
   鍵つきで init を通るのはテスト (`SMBSession(signingKey:)`) だけで、本番の鍵は認証の後の `connect` が `try prepareSigningContext()` で用意する。
   121 の候補 1 (d91ca6e・817d5d9) はこの型を触ったが、この項は扱わなかった。条件を「`SMBSession` の鍵つきの init (テストが使う) を次に変えるとき」に改める
6. **`SMBDfsReferralTarget.init?` の `try? SMBShareName` が、不正な share 名の理由を落とす**。使えない target を捨てるのは正しい。残る target が 0 件のとき、
   error が別の原因 (referral が空) を言う。条件: 134 で DFS の解決を切り出すときに、捨てた理由を「使える target が無い」の error に入れる
7. **親 directory の作成が `nameCollision` を「既にある」と読み、同じ名前の普通のファイルがあっても先へ進む** (親の作成は `MPut.makeRemoteParentDirectories` と `SMBCLI.swift` の同名の関数の 2 か所。`SMBClientAPI.swift` の `createDirectoryIfNeeded` と `copyDirectory` の catch (監査の時点の所在。2026-12-12 は `copyDirectory` の分岐が 2a2508a で `SMBSession+Operations.swift` へ移っている) は、
   親ではなく宛先の directory そのものの作成で同じ読み方をする)。後の子の操作が、別の path の error で失敗する。データは壊れない。評価が割れた (今直す価値があるか)。
   条件: 125 でこの 4 か所を 1 つに寄せるときに、`nameCollision` の後に directory かを確かめる (往復が 1 つ増える)
   - 203 で一部解消 (2026-12-09): smbcli の 2 か所 (`mput`・`put --create-dirs`) は `RemoteParentDirectoryMaker` に寄せ、`nameCollision` の後に stat で種別を確かめ、ファイルなら止める。library の `createDirectoryIfNeeded`・`copyDirectory` の 2 か所は 125 のまま
8. **起きないはずの分岐を何も出さずに通す箇所**: `pipeTransceive` の `try? DCERPC.callId(input)` (取れないと call id の照合を飛ばす)、smbcli の JSON の encode の fallback
   (`recursiveActionLine` の fallback は path を落とす)。条件: 138 の作業で `callId` を `try` にする。JSON の方は、fallback が path を落とす点だけを 167 と同じ変更で直す
9. **[未確認] `decodeUTF16LE` が対の無い surrogate を U+FFFD に置き換える。`decodeLxSymlink` は不正な UTF-8 を空文字にする** (`SMB2ReadCodecs.swift`)。
   NTFS は対の無い surrogate を名前に許すので、別の名前の 2 つの entry が同じ名前に見えうる。throw にすると、そういう名前を 1 つ含む directory の一覧の全体が失敗する。
   条件: 146 の「奇数の長さの UTF-16」の判断と一緒に、entry を飛ばして warn にするか・生の bytes を持つ型にするかを決める (公開の API の判断。ユーザーに伺う)
   → 2026-12-11: ユーザー指示「おすすめの方を選択して」で、推奨の「entry を飛ばして warn」を採った。生の bytes を持つ型は、path を受け取る全部の API に生の名前を渡す口が要り、公開の API の変更が大きいので採らない。
   QUERY_DIRECTORY は対の無い surrogate を含む名前の entry を一覧から外し、CHANGE_NOTIFY はそういう名前を含む応答を `.overflow` (watcher に読み直させる) にする。どちらも warning `entry_name_undecodable` (件数だけ。名前は remote の path なので出さない) を出す。
   名前だけが外された page で列挙を終えない (外した名前も page の指紋に入れる)。`decodeUTF16LEName` (`SMB2ReadCodecs.swift`) が判定する。奇数の長さの扱いは、この後の指摘 2 で同じく外す形にした。
   変えていないもの: readlink の target (`decodePathBuffer`)・DFS の referral の path・`decodeLxSymlink` の不正な UTF-8 は今までどおり。
   opus の敵対的レビュー (2026-12-11、read-only 1 本。指摘 5 件・未確認 1 件) の結果:
   - 指摘 1 (直した): 再帰の削除・コピー・ダウンロードが外した entry を知らず、削除の dry run は完了を約束し、本番は directory が空にならずに理由なく失敗した。コピー・ダウンロードは完了として終わった。
     `queryDirectory` に `onUndecodableNames` (省略できない) を足し、一覧は外すだけ (`SMBUndecodableNames.leaveOut`)、再帰の 3 つは directory の失敗として記録する (`recordFailure`。`continueOnError` に従い、dry run も同じ)
   - 指摘 2 (直した): 奇数の長さの名前は最後の byte を落として別の entry の名前になりうる (同じ「別の entry に当たる」形)。`decodeUTF16LEName` は奇数の長さも拒む。146 の「評価が割れた点 2」の 2 案のうち「飛ばして warn」を採った
     (ユーザー許可 (2026-12-06) によりレビューの上で推奨を採った)。throw に揃える案は、そういう名前を 1 つ含む directory の一覧の全体が失敗するので採らない
   - 指摘 3 (直した): page の指紋に外した名前を入れた変更にテストが無かった → 外した名前だけの page が 2 つ続くテストを足した
   - 指摘 4 (直した): 指紋の区切りの byte が名前の中身と衝突しうる (悪意のある server だけ。前からある曖昧さ) → 欄ごとに長さを前に付けた
   - 指摘 5 (記録だけ): 名前の壊れた file が変わり続けると、CHANGE_NOTIFY の応答ごとに overflow と warning が出て、warning は間引かない。読み直しは読むだけなので loop にはならない。間引くなら warn-log の規範の「繰り返し起きうる経路」として後で行う
   - 未確認: share 名 (`DCERPC.readConformantVaryingString`)・DFS の target (`SMB2DfsReferral.swift`) は今も U+FFFD に置き換える。対の無い surrogate を返す server を示せていない。示せたら同じ判定を当てる
   - 別件 (この変更の外): `watch_reconnect_failed` の message が `path=` を含み、docs/api-stability.md の「warning は remote の path を含めない」と食い違う
   opus の敵対的レビュー 2 周目 (2026-12-11、直した差分に read-only 1 本。指摘 4 件):
   - 指摘 1 (直した): smbcli `mget -r` は公開の `withDirectoryStream` で歩き、外した entry を知らずに rc 0 で終わっていた。`SMBClientSession.list(path:onUndecodableNames:)` を `package` にし、mget は directory を名指しした失敗 (`SMBCLIFileFailure`) で、何も転送する前に止まる
   - 指摘 2 (記録だけ): 削除の dry run は、外した entry を持つ directory と祖先の `.delete` を計画に出す。本番はそれらが `directoryNotEmpty` で失敗する。ほかの子の失敗 (権限など) でも同じ形で、前からある dry run の限界。docc に書いた。揃えるなら、子の失敗を祖先へ伝えて削除を計画しない形にする (別 issue の候補)
   - 指摘 3 (文書を直した): `continueOnError` を付けないと `SMBCodecError` がそのまま出て directory を名指ししない。api-stability と docc はそう書き直した。message は件数を末尾に置く形 (`entries left out because their names cannot be decoded as UTF-16: N`) にして、warning と記録で同じ文を共有する
   - 指摘 4 (一部直した): コピーの配線にテストを足した (`testSessionCopyDirectoryRecordsAChildWhoseNameCannotBeDecoded`)。ダウンロードの配線と、`continueOnError` なしの throw の経路にはテストが無い
   残る弱点: 再帰の結果の失敗は directory の単位で、どの entry かは名前を出せないので示せない。ライブラリの利用者が公開の `list` / `withDirectoryStream` で自分で歩くと、知らせは warning だけ (設計どおり。件数を返す公開の口は無い)

## 外した候補 (再提起の条件つき)

- **`lookupSIDs` が、応答の名前の数が合わないときに nil で埋める・切り捨てることを独立の発見にする**: 181 の記録 6 (decode の位置のずれ) を直せば起きない分岐。warn を足すのはその後でよい
- **smbcli の JSON の encode の fallback を `preconditionFailure` にする**: String と Int だけの構造では encode は失敗しないので、CLI が落ちる経路を新しく作るだけになる
- **`diagnosticError` をそのまま `failWire` に渡す** (188 の中で外した): 接続の断の分類から外れ、watch の再接続と smbcli の終了コードが変わる
- **CLOSE の失敗を `cleanupFailed(.file)` として投げる** (193 の中で外した): `bestEffortClose` の意味を変え、done/069 の方針と合わない

## 攻めたが見つからなかった範囲

- 取り消しとキャッシュの miss のように正常に起きる分岐を warn にしていないことは、発見に数えていない
- 合否を返す経路 (検査・gate・CI・終了コードの判定) は false-green の監査 (この後に回す) の担当として外した
- 2026-12-06: 173 は done (smbcli の Ctrl-C で転送を取り消し、一時ファイルを片付けて SIGINT で終わる)。この issue の残りは継続
- 2026-12-06: 192 で解消 (medium-9: 上書きの upload が元の内容を失う → `atomicReplace` と、失敗した upload が作った宛先・一時ファイルの後片付け)。記録 1 (失敗の経路で `progress.finish()` を呼ばない) は 192 では直していない (`SMBSession.write(data:)` の `finish()` は成功の後だけ)。この issue の残りは継続
- 187 で解消 (2026-12-06、medium-1・medium-12): warn の出口 (`SMBWarning`) と、握り潰しの形を止める SwiftLint の規則 (`unused_try_optional`・`empty_catch_all`) が入った。low-6・10・12 のうち警告に届かないもの (ローカルの後片付け・transport の層・tree の後片付け) は 253
- 139 で継続 (2026-12-06): 接続の断の分類は `SMBFailureKind` (`Sources/SMBee/SMBFailureKind.swift`) に決まった。`isExpectedDuringCleanup` もこれで判定する
- 188 で解消 (2026-12-06、medium-2): session が自分で wire を閉じた原因を `session_closed_on_fault` の警告に出す。待ちには今までどおり `connectionClosed` を渡す
- 191 で解消 (2026-12-06、medium-7・medium-8): 接続を確立できなかった失敗は `SMBTransportError.connectFailed(SMBConnectFailure)` で返し、one-shot は再試行も `connectionLost` への包みもしない。`connectBlocking` は宛先ごとの失敗 (errno) を `attempts` に残す

- 2026-12-11: 181 は done (記録 1・2・3・10・11 を直した。4〜9・12 は条件つきの記録のまま)

- 174 で解消 (2026-12-11): 記録 1 の 3 か所 (`SMBSession.write(data:)`・`SMBClientSession` の 2 つの upload) は失敗の経路で `finish()` を待ち、DocC の `Callbacks` に書いた。この issue は継続

- 2026-12-11 (記録 2・6・8): 条件にしていた 134・138・167 が先に done になり、直さずに残っていたものを片付けた
  - 記録 2: 今のコードで解消済みと判断。`lookupUnknownSIDs` は取り消しを投げ直し (173)、それ以外の失敗は stderr に `Warning: could not resolve SID names, showing SIDs: <理由>` を出して SID のまま続ける (`--json` の stdout は壊さない)。
    名前の引き当ては best-effort の追加の情報で、その呼び出しだけの期限切れで ACL の表示まで止める理由は無いので、期限切れは warning のまま
    (記録 2 の条件の「期限切れも投げ直す」から変えた。条件の文は起票のときの案)
  - 記録 6: `SMBDfsReferralTarget.parse(networkAddress:)` が捨てる理由を投げる (2 か所の同じ分解を 1 つにした)。`SMBClient.dfsTarget(from:)` はその error を通す。`init?` は `try?` で理由を捨てるので、
    resolver は使える target が無いときに最初の referral の address を parse し直して理由を作る。使える target が残らないとき、resolver は
    最初の target を捨てた理由を `DFS referral did not include a usable share target (<address>: <理由>)` で返す。テスト `SMBDfsResolverTests.testAReferralWhoseOnlyTargetHasAnUnusableShareNameSaysWhy`。変異: 前の文に戻す → 赤
  - 記録 8: `pipeTransceive` は `DCERPC.callId(input)` を `try` で、IOCTL を送る前に取る (DCE/RPC の header が無い入力は呼び出し側の誤り)。テストが渡していた 1 byte の入力は `DCERPC.encodeRequest` にした。
    テスト `SMBRPCCodecTests.testPipeTransceiveRejectsAnInputWithoutADCERPCHeaderBeforeSending` (`truncated` で、何も送らない)。変異: `try?` に戻す → 赤 (`connectionClosed`)。
    smbcli の `recursiveActionLine` の JSON の fallback は path を落とした action の形をやめ、`batchActionLine` と同じ `{"ok":false,"error":…}` にした (到達しない分岐なのでテストは無い)
  - smoke の代わり (この Mac では make smoke が動かない): Linux の container の Samba で E2E を smb302-encrypted-required (57 本・skip 19・failure 0) と smb311-signing-required (57 本・skip 27・failure 0) で回した。`TOOLCHAIN_DIR=/Library/Developer/CommandLineTools swift build` も通った
  - 残り: 記録 3・4 (実測が要る)、5 (121)、7 (125)、9 (公開の API の判断。ユーザーに伺う) は条件のまま
- 2026-12-12 (codex のレビュー。luna-max・read-only・195 と 186 を 1 本): 指摘 P1 2・P2 3 (この issue の分)。全部採った (コードと本文で確かめた)
  - 記録 3 は 173 で解消済みだった (上に書いた)。記録 5 の「到達しない」を訂正した。記録 2 の条件の文と決めた扱いの食い違いを注記した。記録 9 の「奇数の長さは捨てる」が後の指摘 2 と食い違っていたので直した
  - 記録 9 は決めて実装した (8bdfc3d・38699a8・588e753)。この記録に残るのは未確認の項 (share 名・DFS の target・readlink の target は今も U+FFFD に置き換える) と記録だけの項 (指摘 2 の dry run・指摘 5 の warning の間引き)
  - 別件の `watch_reconnect_failed` の message の `path=` は、codex も docs/api-stability.md の契約と食い違うと確かめた。message から `path=` を外した (`SMBClientSession.withChangeNotifications`)。
    テスト `SMBWatchReconnectBackoffTests.testRefusedReconnectsWaitLongerEachTimeUntilTheAttemptsRunOut` が、見ている path を warning の message が含まないことを見る。変異: `path=` を戻す → 赤 (Linux)
  - 残り: 記録 4 (Linux で `EINTR` を測る)、5 (条件を改めた)、7 (125)、9 の未確認の項
- 2026-12-12 (codex のコードレビュー。e48ec33・153277e が対象。luna-max・read-only): 差分の中の指摘は 0 件。差分の外の P2 2 件
  - 直した: DFS の referral が想定外の status で失敗したときの warning (`dfs_fallback_unexpected_status`。`SMBDfsResolver.reportFallback`) が `hop.path` を message に載せていた。
    docs/api-stability.md の契約に反するので、path を外して server・status・hop の数だけにした。テスト `SMBDfsResolverTests.testAFallbackOnAStatusOutsideTheNonDFSSetIsReported` が、解決した path が message に無いことを見る。変異: `hop.path` を戻す → 赤 (Linux)
  - 記録 10 (直していない): warning の `error=` は `String(describing: error)` をそのまま載せる (`SMBClient.diagnosticError`)。利用者が渡す `SMBTransport`・credential provider が path や資格情報を含む文の error を投げると、
    warning と debug のログにその文が出る。SMBee 自身の error の case には path を持つものが無い (`case .*(.*path: String` の grep で 0 件)。
    直すなら、`error=` を型と status などの決まった値だけにし、自由な文を載せない形にする (どの error の何を残すかの設計が要る)。
    条件: warning の formatter (`emitWarning`) を次に変えるとき、または利用者の error の文が warning に出て困るという報告が来たとき

- 2026-12-17 (ユーザー指示「これらを対応して」で残りを決着して閉じた):
  - 記録 4: 解消済みだった (commit「fix(transport): signal で割り込まれた recv を読み直し、socket の timeout を越えて読み直さない (issue 195 記録 4)」)。上の 2026-12-12 の「残り」の行は古い
  - 記録 5・記録 9 の未確認の項 (share 名・DFS の target)・記録 9 の指摘 5 (warning の間引き)・記録 10: 着手する条件をコードの直近のコメントへ移した (`SMBSessionSecurityContext.init`・`DCERPC.readConformantVaryingString`・`SMBSession.warnUndecodableNames`・`SMBClient.diagnosticError`)
  - 記録 7 (ライブラリの `nameCollision`): 146 と同じ項として `SMBClient.createDirectoryIfNeeded` の直前のコメントへ移した
  - 記録 9 の readlink の target: 奇数の長さは 146 で断るようにした。対の無い surrogate は今までどおり U+FFFD
  - 記録 9 の指摘 2 (削除の dry run の限界): docc に書いてある。揃えるなら別 issue を起こす
