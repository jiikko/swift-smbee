# 179 bug: QUERY_DIRECTORY の OutputBufferLength を交渉した MaxTransactSize で絞っていない

起票日: 2026-12-05
関連: [131](131-chore-design-audit-low-findings-and-rejections.md), [121](121-refactor-smbsession-state-collaborators.md), [181](181-chore-broken-code-audit-low-findings-and-rejections.md)

## 概要

broken-code 監査 (2026-12-05。forge Minimum+) の発見 (architecture-reviewer が挙げ、swift-language-expert が grep で確かめた。重要度は medium / low に割れた)。
**該当するサーバがあるかは未確認** (Samba は指定しなければ 8 MiB)。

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

## テスト

- unit: NEGOTIATE の台本で `MaxTransactSize = 65536` を返し、続く QUERY_DIRECTORY の OutputBufferLength が 65536 以下であること。絞りを外す変異で赤
- wire が変わるので `make test` → `bin/e2e/container-samba.sh` → `make smoke`
