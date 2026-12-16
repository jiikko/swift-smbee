# 179 bug: QUERY_DIRECTORY の OutputBufferLength を交渉した MaxTransactSize で絞っていない

起票日: 2026-12-05
関連: [131](131-chore-design-audit-low-findings-and-rejections.md), [121](../pending/121-refactor-smbsession-state-collaborators.md), [181](181-chore-broken-code-audit-low-findings-and-rejections.md)

## 概要

broken-code 監査 (2026-12-05。forge Minimum+) の発見 (architecture-reviewer が挙げ、swift-language-expert が grep で確かめた。重要度は medium / low に割れた)。
Samba で `smb2 max trans = 65536` にすると QUERY_DIRECTORY が断られることを実測した (下の「実測」。Samba は指定しなければ 8 MiB)。

`SMBSession` は NEGOTIATE 応答の `maxReadSize` / `maxWriteSize` を控えて READ / WRITE の長さを絞るが、`maxTransactSize` は控えていない
(`grep -n maxTransactSize Sources` は `SMBNegotiate.swift` の decode と、表示用の `SMBCLIOutput.swift`・`smbcli probe` だけ。main が確かめた)。
`queryDirectoryPage` (`Sources/SMBee/SMBClient.swift`) は `creditCappedLength(SMB2QueryDirectory.outputBufferSize)` (256 KiB を credit の残高で絞る) を
そのまま OutputBufferLength に入れる。MS-SMB2 は QUERY_DIRECTORY・QUERY_INFO・IOCTL・CHANGE_NOTIFY の出力の長さを `Connection.MaxTransactSize` 以下にすると
定める (3.2.4.17 ほか。条文は未照合)。

## 発火条件

- `MaxTransactSize` が 256 KiB より小さいサーバ (`smb2 max trans` を絞った Samba・古い NAS) で、credit の残高が十分ある
- QUERY_DIRECTORY が `STATUS_INVALID_PARAMETER` で失敗し、`list`・再帰の転送・`delete -r` が全部使えなくなる (サーバが断らずに自分の上限で切るなら何も起きない。どちらかは未実測)
- 64 KiB の IOCTL (`queryAllocatedRanges`・DFS の referral・`pipeTransceive`)・CHANGE_NOTIFY・QUERY_INFO (`SMB2QueryInfo.encodeRequest` の `outputBufferLength: 65_536`。`querySecurityInfo` など) は、
  `MaxTransactSize` が 64 KiB より小さいサーバで同じことになる。ただし仕様は MaxTransactSize を 65536 以上にするよう求めていたはずで (条文は未照合)、Samba が `smb2 max trans` に下限を
  置くかも未確認なので、64 KiB の方は該当するサーバが無い可能性がある。SET_INFO に同じ上限が掛かるかも未照合

## 対応方針

- 交渉した上限 (`maxRead` / `maxWrite` / `maxTransact`) を 1 つの値の型にまとめ、connect の後は変わらない値として session に持つ。
  QUERY_DIRECTORY・QUERY_INFO・IOCTL の MaxOutputResponse・CHANGE_NOTIFY の長さが同じ関数を通って絞られる形にする
- 131 の L5 (chunk の上限の定数の置き場が read と write で非対称) と同じ場所を触るので、一緒に閉じる
- 先に、Samba の `smb2 max trans = 65536` の profile で QUERY_DIRECTORY の応答を 1 回採る (断るか・切るか)。切るだけなら重要度は low に下げ、修正は仕様への準拠として入れる

## 実測 (2026-12-05)

`test/e2e/smb/smb302-encrypted-required.conf` に `smb2 max trans = 65536` を足した Samba (container の ubuntu:24.04 の distro Samba) に、
`SMBeeE2ETests.testAuthenticatedTreeConnectAndListShowsKnownFile` を当てた (origin/master 082e915 の上)。

- SMBee は `unsupported(status: 3221225485 (0xC000000D STATUS_INVALID_PARAMETER), operation: "QUERY_DIRECTORY")` で失敗した
- Samba の log: `smbd_smb2_query_directory_send: client ignored max trans:source3/smbd/smb2_query_directory.c:330: 0x0003FFF8: 0x00010000` の直後に
  `NT_STATUS_INVALID_PARAMETER`。送った OutputBufferLength は 262136 (256 KiB - 8)、交渉した MaxTransactSize は 65536
- サーバは自分の上限で切らずに断る。`MaxTransactSize` が 256 KiB より小さいサーバでは `list`・再帰の転送・`delete -r` が全部使えない。重要度は medium のまま
- 同じテストは指定しない profile (8 MiB) では CI の E2E で通っている。64 KiB の IOCTL / QUERY_INFO は、この設定では上限ちょうどなので断られない (65536 未満を Samba が受け付けるかは未実測)
- 再現: 上の conf の `smb encrypt = required` の次に `smb2 max trans = 65536` を足して起こし、同じテストを当てる。修正では、この設定を `test/e2e/smb/` の profile として足し、E2E で残す

### 32768 での追加の実測 (2026-12-05)

`smb2 max trans = 32768` (Samba は 65536 未満も受け付けた) で、修正の前のコードに E2E を当てた。

| 要求 | 送った長さ | 結果 |
|---|---|---|
| QUERY_DIRECTORY | 262136 | INVALID_PARAMETER |
| CHANGE_NOTIFY | 65536 | INVALID_PARAMETER (`smb2_notify.c:82`)。SMBee は error を返さず、E2E は「通知が来ない」で落ちた (テストが watcher の error を捨てていた) |
| IOCTL FSCTL_QUERY_ALLOCATED_RANGES | 65536 | 通った (Samba は IOCTL の MaxOutputResponse を max trans で断らない) |
| QUERY_INFO (security) | 65536 | 修正の前は未測。修正の後は 32768 で通る |

## テスト

- unit: NEGOTIATE の台本で `MaxTransactSize = 65536` を返し、続く QUERY_DIRECTORY の OutputBufferLength が 65536 以下であること。絞りを外す変異で赤
- wire が変わるので `make test` → `bin/e2e/container-samba.sh` → `make smoke`

## 修正 (2026-12-05)

- `SMBSession` の `maxReadSize` / `maxWriteSize` / `maxTransactSize` を `negotiateResponseResult` から読む computed property にした (NEGOTIATE の前は `UInt32.max`)。
  対応方針の「値の型にまとめる」は、値を 1 か所 (`negotiateResponseResult`) から読む形で足りるので採らなかった
- `transactOutputLength(_:)` (`min(requested, maxTransactSize)`) を、QUERY_DIRECTORY (`queryDirectoryPage`。credit の絞りの前)・CHANGE_NOTIFY (`changeNotifyOnce`)・
  QUERY_INFO の 3 か所 (`queryInfo`・`querySecurityInfo`・`queryFilesystemInfo`) に通した。`SMB2QueryInfo.defaultOutputBufferLength` / `SMB2ChangeNotify.defaultOutputBufferLength` を足し、codec の省略時の値もそこから読む
- IOCTL は絞らない (`SMBSession.ioctl` の doc コメントに理由。上の実測で Samba は断らず、絞ると `dfsReferral` が受け付けない BUFFER_OVERFLOW と `queryAllocatedRanges` の切り詰め (176) が増える。断るサーバを測ったら見直す)
- 131 の L5 (chunk の上限の定数の置き場) は今回は触っていない。131 に残る
- profile `smb302-max-trans-32k` (`test/e2e/smb/smb302-max-trans-32k.conf`) を足し、e2e.yml の matrix で `testProbeNegotiatesExpectedProfile` (交渉した値が 32768) と
  `testOperationsFitASmallNegotiatedMaxTransactSize` (list・stat・securityInfo・volumeInfo・allocatedRanges・change notify) を必須にした。`testChangeNotifyReceivesFileCreation` は watcher の error を XCTFail にする

## テストと変異

- unit `SMBDirectoryListingTests.testOutputBuffersStayWithinNegotiatedMaxTransactSize`: 32 KiB を交渉し、QUERY_DIRECTORY・QUERY_INFO (stat・security・filesystem)・CHANGE_NOTIFY の OutputBufferLength が 32768 以下
- 変異で red: 絞りを全部外す / security の 65_536 を直書きに戻す / CHANGE_NOTIFY の長さを省略に戻す / `queryFilesystemInfo` の絞りを外す (`command 0x10` で落ちる)
- E2E (32k profile、修正の後): 3 本 pass、samba.log に max trans の断りは 0 件

## レビュー (opus、設計と実装の 2 周)

採ったもの: 上限を `negotiateResponseResult` から読む (再接続で古い値が残らない) / E2E の watcher の error を捨てない / Samba を模した台本の unit /
volumeInfo の経路を unit に足す / 交渉した 32768 を E2E で確かめる / allocatedRanges を 32k の E2E に足す / docs/testing.md に profile を足す /
`transactOutputLength` の 0 の guard を外す (0 を交渉するサーバは仕様の外で、そのときは 0 の長さを送って相手の応答をそのまま返す。先に断る分岐を足す理由になる実例が無い)

記録して採らなかったもの:

- codec の省略時の値 (65_536) を消して必須にする案 (2 体が推した): 省略で上限を超える経路は今は session の外 (テスト) だけで、session の経路は op から辿る unit が守る。
  新しい QUERY_INFO の呼び出しを足すときに省略すると絞りを素通りする。そうした呼び出しが増えたら必須に変える
- SET_INFO の入力が max trans を超えたときに断られるか: 未実測
- 大きな security descriptor が 32 KiB を超えると BUFFER_TOO_SMALL になりうる: 修正の前は INVALID_PARAMETER で必ず落ちていたので退行ではない
- E2E の後始末が defer でない: 既存の E2E と同じ形


### 2 周目 (opus、修正の commit に対して。P1・P2 なし)

- 採った: 32 KiB の複数ページの一覧を実サーバで通していない → E2E で 100 文字の名前のファイル 250 本を列挙する (1 ページに約 100 件) / ioctl の doc コメントの「実測」が FSCTL_QUERY_ALLOCATED_RANGES 1 つだけ → DFS の referral と srvsvc の pipe は未実測と書いた
- 記録: `make smoke` (push 前の gate) に 32k の profile が無い (CI の E2E で必須にしてあるので gate には足さない) / `testAuthenticatedTreeConnectAndListShowsKnownFile` に足した 32k の case は CI では走らない (手元で filter を付けずに回したとき Unknown profile で落ちないための case)
- 壊せなかった主張: `negotiateResponseResult` は nil に戻らない (reconnect は新しい `SMBSession`)・QUERY_INFO / QUERY_DIRECTORY / CHANGE_NOTIFY の encode は全部絞られている (attribute tag は 8 byte 固定)・unit の offset は MS-SMB2 の配置と合う・CI の required_test は skip を落とす・credit の charge は送る長さから計算される

## push (2026-12-06)

- 2fe9678 (fix) と b15d975 (test) を push した。手元の `make smoke` はこの Mac の SwiftLint の plugin が sourcekitd を読み込めずに build で止まり、走らなかった。
  実サーバの確認は Linux の container の 32k の E2E (上記) と、CI の E2E (全 profile) で見る
- [x] b15d975 の verify-agent-push (2026-12-06、rc=0。Test・E2E・Performance・Issues が成功)
