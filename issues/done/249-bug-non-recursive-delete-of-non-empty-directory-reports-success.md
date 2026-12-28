# 249 bug: 空でない directory の再帰でない delete が、何も消さずに成功を返す

起票日: 2026-12-06
関連: [158](158-bug-recursive-delete-directory-detection-lives-in-cli.md)

## 概要

158 の E2E を書く途中で見つけた (2026-12-06、container の ubuntu:24.04 の distro Samba、smb302-encrypted-required)。

子 (`dir\sub\child.txt`) を持つ directory に、再帰でない `SMBClientSession.delete(path: "dir", directory: false)` を当てた。
呼び出しは error を返さずに戻った。
直後の `delete(path: "dir", recursive: true, dryRun: true)` は、`dir\sub\child.txt`・`dir\sub`・`dir` の 3 つを計画した。
`stat("dir\sub\child.txt")` はサイズ 6 を返した。
directory は消えていない。

観測したのは 158 の worktree の (まだ commit していない) コード。master の `deleteRecursively` は、`directory: false` の dry run で何も開かずに `dir` の 1 件だけを計画するので、
master で追試しても 3 件にはならない (158 の後なら同じ結果になる)。当時のテストは後で `session.read(path: dir)` に書き換えたので、ソースは残っていない。
書き換える前の呼び出しは `delete(path: dir, directory: false)` だった (本人の記憶と、e2e1 のコンパイル error の行の位置から)。

経路: `deleteNonRecursive` (`Sources/SMBee/SMBSession+Operations.swift`) は `SMB2CreateRequest.delete(path:directory:)` で開いて閉じるだけで、消えたかを確かめない。
この CREATE は DELETE access・FILE_OPEN・`FILE_DELETE_ON_CLOSE` (0x1000) を持つ。
`directory: false` で `FILE_IS_A_DIRECTORY` を受けると、`directory: true` で開き直す。
Samba の log (log level 3) には 1 回目の CREATE の `NT_STATUS_FILE_IS_A_DIRECTORY` があり、開き直しの CREATE と CLOSE には error が無い。

CLI では `smbcli rm smb://…/dir` と `smbcli rm --directory smb://…/dir` (再帰でない) が同じ経路を通る (`SMBee.delete` → `SMBClient.delete` → `deleteNonRecursive`)。
空でない directory に打つと、何も消さずに成功 (rc=0、`--json` なら success) を出すはず (未実測)。
`bin/e2e/smbcli-smoke.sh` の `rm --directory …/empty-dir` は rc だけを見ており、directory が消えたかは確かめていない。

## 再帰の delete への影響

master の `deleteRecursively` は、子の削除が `continueOnError` で記録された後も、親の `.delete` の CREATE と CLOSE を送り、`onAction(.delete, 親)` を呼ぶ。
親の削除は error を出さずに空振りするので、失敗した子の上にある祖先の directory が全部「消した」と出る (CLI の行も JSON も)。
最後は `recursiveOperationIncomplete` で終わるが、failures に載るのは子だけで、親が残ったことは error に現れない。

`continueOnError` が無くても、次のときに同じ空振りが起きる (どちらも未実測)。

- 子を消している間に、別のクライアントが子を作る
- サーバが列挙から隠すエントリを持つ directory (Samba の `veto files` を `delete veto files = no` で使う・`hide unreadable` など)

## 未確認のこと

- CLOSE の status: SMBee の `close` は non-success を throw するので、Samba は CLOSE を success で返したと読める。log level 3 では directory の open / close の行が出ない。
  ただし同じ log に error の応答ごとの `smbd_smb2_request_error_ex` が出ており、開き直しの CREATE と CLOSE の間には出ていない (間接の証拠)
- Samba の形: 反証レビュー (opus) の記憶では、Samba の `open_directory` (`source3/smbd/open.c`) は `FILE_DELETE_ON_CLOSE` の open を `NT_STATUS_DIRECTORY_NOT_EMPTY` のときだけ断らずに通し、
  delete-on-close を付けない。正しければ CREATE も CLOSE も success になる。Samba のクライアントの `cli_smb2_rmdir` は、delete-on-close で開いた後に SET_INFO の disposition を送り、
  `DIRECTORY_NOT_EMPTY` を受け取っている (同じく記憶。Samba のソースとは照合していない)
- 仕様 (どれも未照合): MS-FSA 2.1.5.14.3 FileDispositionInformation で、空でない directory に DeletePending = TRUE を当てると `STATUS_DIRECTORY_NOT_EMPTY` (方針 1 の根拠)。
  CREATE の時点 (MS-FSA 2.1.5.1.2) と close (2.1.5.4) の扱い、Windows・macOS SMBX の挙動は未確認

## 対応方針 (案)

**決定 (2026-12-07)**: E2E で測った結果 (下の「進捗」) から方針 1 を採った。SET_INFO は directory の削除だけに送る。
ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。

訂正: 起票時は「FileDispositionInformation の encoder が要る」と書いたが、192 で `SMB2SetInfo.encodeDeletePendingRequest` と
`SMBSession.setDeletePending` が既に入っていた (upload が作った宛先の片付けで使う)。これを使った。
`docs/smb-protocol.md` の「delete(SET_INFO FileDispositionInformation)」は今の実装 (CREATE の delete-on-close + CLOSE) と食い違っているので、どの方針でも直す。

1. delete-on-close で開いた後に SET_INFO の FileDispositionInformation (DeletePending = 1) を送る。空でない directory には `STATUS_DIRECTORY_NOT_EMPTY` が返るはずで、`SMBError.directoryNotEmpty` が既にある (未実測)。
   SET_INFO を directory の open (`directory: true` の CREATE と開き直し) に限れば、ファイルの削除の往復は変わらず、増えるのは directory 1 つにつき 1 本。
   SET_INFO が throw したときは handle を `bestEffortClose` で閉じる (今の `try create; try close` の間に挟むと、失敗で handle が残る)
2. 閉じた後に、消えたかを確かめる (CREATE で開いて `OBJECT_NAME_NOT_FOUND` を待つ)。往復が 1 本増える。別のクライアントが同じ名前で作ると誤る。
   別のクライアントが directory を開いたまま (CHANGE_NOTIFY など) だと削除は最後の close まで遅れ、確かめの CREATE が `STATUS_DELETE_PENDING` か成功を返すので、正しい削除待ちを失敗と判定する
3. `FILE_DELETE_ON_CLOSE` を外し、開いてから SET_INFO で消す。ファイル 1 つにつき CREATE・SET_INFO・CLOSE の 3 本 (今は 2 本) になる。SMBee は compound の要求を送らないので、
   ファイルの多い再帰の delete では往復が約 1.5 倍になる
   (2026-12-28: [067](../067-perf-partial-read-api-for-thumbnails.md) で、先頭の読み取りだけは CREATE と READ を 1 つのフレームで送るようになった。delete は今も 1 つずつ送る)

先に E2E で、CREATE / CLOSE / SET_INFO それぞれの status を採ってから選ぶ (CREATE と CLOSE が両方 success になると予想して読む)。

## テスト

- E2E: 子を持つ directory への再帰でない delete が `SMBError.directoryNotEmpty` (または選んだ error) で失敗し、directory と子が残ること
- E2E: `continueOnError` の再帰の delete で子が消せないとき、親の `.delete` の行が出ず、親が failures に載ること
- unit: 台本で SET_INFO に `STATUS_DIRECTORY_NOT_EMPTY` を返し、error が呼び出し元へ届くこと。SET_INFO の失敗で CLOSE が送られること
- smoke: `bin/e2e/smbcli-smoke.sh` の `rm --directory` の後に、directory が消えたかを確かめる
- wire が変わるので `make test` → `bin/e2e/container-samba.sh`

## 反証レビュー (opus、2026-12-06) の扱い

- 採った: `smbcli rm -d` は無い flag (P2。`--directory` に直した)・再帰の delete で消えていない親を「消した」と報告する件と、列挙から隠すエントリでの空振り (P2)・
  方針 2 が別の open で誤る件 (P2)・Samba が delete-on-close を付けない第 3 の形 (P2。記憶による未照合の材料として「未確認のこと」へ)・観測が 158 の worktree のコードによること (P3)・
  CLOSE の間接の証拠 (P3)・codec が無いこと (P3)・方針 1 / 3 の往復と後始末 (P3)・docs はどの方針でも直す (P3)・smoke が捕まえない (P3)・仕様の条番号は未照合 (P3)
- 反証できなかった: 経路 (`deleteNonRecursive` が消えたかを確かめない)・CREATE の flags・開き直し・`close` の throw・`SMBError.directoryNotEmpty` の実在・「directory は消えていない」 (同じパスへの後の列挙の open が通り、`STATUS_DELETE_PENDING` も無い)・まだ直っていないこと

- 2026-12-06: 158 は done (再帰の delete の種類の判断)。この issue (再帰でない delete が消えたかを確かめない) は継続

## 進捗

- [x] E2E で各段の status を測る (2026-12-07。ubuntu:24.04 の distro Samba、smb302-encrypted-required と smb311-signing-required で同じ結果。
  使い捨ての probe で、commit していない)
  - 今の再帰でない delete (`directory: false`) を空でない directory に当てる: success。子は残る (起票時の観測を master の後の木で再現)
  - delete-on-close の CREATE (`directory: true`): success。続く SET_INFO の disposition: `STATUS_DIRECTORY_NOT_EMPTY`。続く CLOSE: success。directory は残る
  - delete-on-close を付けない DELETE access の CREATE + SET_INFO: 同じく `STATUS_DIRECTORY_NOT_EMPTY`
  - 空の directory・ファイルに delete-on-close の CREATE + SET_INFO + CLOSE: どれも success で消える
  - 別の handle が開いている空の directory: SET_INFO は success、その間の stat は `STATUS_DELETE_PENDING` (0xC0000056)、その handle を閉じると消える
  - 「未確認のこと」の CLOSE の status は success と確かめた。Samba のソースと仕様の条番号は照合していない
- [x] 「fix(delete): directory の削除に SET_INFO の disposition を挟み、空でない directory を成功と報告しない (issue 249)」
  - `deleteOnClose` (`Sources/SMBee/SMBSession+Operations.swift`) に寄せ、`deleteNonRecursive` (開き直しを含む) と再帰の delete の `deleteTarget` が通る。
    directory のときだけ CLOSE の前に SET_INFO を送り、失敗したら `bestEffortClose` で閉じて error を返す。ファイルの削除は CREATE と CLOSE のまま
  - reparse point の子の削除 (`.deleteReparsePoint`、FILE_OPEN_REPARSE_POINT) は変えていない
  - delete の DocC 6 か所に `directoryNotEmpty` を足し、`docs/smb-protocol.md` の delete の行を直した
  - テスト: unit 3 本 (空でない directory が失敗し CLOSE を送る・ファイルには SET_INFO を送らない・continueOnError の再帰で親が failures に載り `.delete` が出ない)、
    台本の既存 3 本に SET_INFO の応答を足した。E2E `testDeleteWithoutRecursionRefusesADirectoryThatIsNotEmpty` (2 プロファイル)。
    smoke の `rm --directory` の後の `stat` が rc=4、中身のある directory への `rm --directory` が rc=1 で中身が残る
  - 検証: Linux container で `SMBSessionOperationTests` 24 本 失敗 0、E2E 2 プロファイル 通過、smbcli の smoke (smb302) rc=0、strict SwiftLint 違反 0、macOS の `swift build` rc=0
- 変異 (802c14f、Linux の container、`mutate-verify`): SET_INFO を送らない・ファイルにも送る・再帰の `deleteTarget` を CREATE + CLOSE に戻す・
  開き直しを CREATE + CLOSE に戻す、はどれも想定したテストで red。SET_INFO の失敗の後の `bestEffortClose` を消す変異は、想定したテストが
  要求の数を見た後に添字で読んでプロセスごと落ちたので、要求の数を guard してから読む形に直した。df0f4bf で当て直し、この変異と開き直しの変異は
  想定したテストの assert で red (プロセスは落ちない)
- 実装の反証レビュー (opus 2 体、802c14f。実サーバと呼び出し元 / テストの素通りと退行): P1・P2 無し。採った P3 は
  「fix(delete): 非再帰の dry run が中身のある directory も消すと報告することを DocC に書き、249 の E2E を CI の必須にする (issue 249)」で直した
  (非再帰の dry run は何も送らず中身のある directory も消すと報告する・DocC の字下げ・新しい E2E を `e2e.yml` の `required_test` に足す・E2E の失敗時の片付け・unit の guard)
  - 採らなかった: SET_INFO が取り消し・timeout で落ちたとき、空の directory は後の `bestEffortClose` の CLOSE で消えるのに error が返る
    (continueOnError の再帰では消えた親が failures に載る)。修正の前も CLOSE の失敗で同じことが起きた。directory だけ delete-on-close を外して
    CREATE → SET_INFO → CLOSE にすれば失敗のときに消えない (往復の数は同じ)。「error なのに消えていた」の報告が来たら、delete-on-close を外した CREATE を
    空の directory で測ってから切り替える
  - 採らなかった: reparse point の子の削除 (`.deleteReparsePoint`) は SET_INFO を送らないので、中身のある reparse の directory
    (Cloud Files の placeholder など、名前の置き換えでない tag) では同じ空振りが残りうる。symlink / junction は link そのものを開くので空。
    起きるかは推測で、今回の変更で悪くなっていない
  - 未確認: Windows・macOS SMBX での SET_INFO の答え (DocC の「空でない directory は directoryNotEmpty」は Samba で測ったもの)。
    `smb422-reparse` の `SMBReparsePointE2ETests` は手元で回していない (CI の e2e が判定する)
  - テスト計画の「E2E: continueOnError の再帰で親が failures に載る」は unit だけにした。Samba で子を消せない状態を作るには ACL の準備が要る
