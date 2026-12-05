# 177 bug: 読み取りだけの allocatedRanges が書き込み権限つきの CREATE で開く

起票日: 2026-12-05
関連: [176](../176-bug-allocated-ranges-silently-truncated-on-buffer-overflow.md), [181](../181-chore-broken-code-audit-low-findings-and-rejections.md)

## 概要

broken-code 監査 (2026-12-05。forge Minimum+) の発見 (2 体が挙げ、architecture-reviewer が確かめた。重要度は medium)。
`SMBClientSession.allocatedRanges` (`Sources/SMBee/SMBClientSession.swift`) は `SMB2CreateRequest.sparse(path:)` で開く。この factory の
`desiredAccess` は `0x0000_0001 | 0x0000_0002 | 0x0000_0080` (FILE_READ_DATA | FILE_WRITE_DATA | FILE_READ_ATTRIBUTES) で、
SET_SPARSE・SET_ZERO_DATA (書き込み) と共用している (`.sparse(` の呼び出しは `SMBClientSession.swift` に 3 か所)。問い合わせは読み取りだけで足りる。

## 発火条件

- 読み取り専用の share (`read only = yes`)・読み取りの権限しか無い利用者・別の client が書き込みの共有を許さずに開いているファイルに対して
  `allocatedRanges` / `smbcli sparse --query` を呼ぶ → CREATE が `ACCESS_DENIED` / `SHARING_VIOLATION` で失敗する。読めるファイルなのに問い合わせだけができない
- 実サーバでの確認はしていない (コードを読んで導いた)。`FSCTL_QUERY_ALLOCATED_RANGES` が求める access (MS-FSA / MS-FSCC の条番号) は未照合

## 対応方針

- 問い合わせ用の `SMB2CreateRequest` (FILE_READ_DATA | FILE_READ_ATTRIBUTES。directory でないこと) を足して `allocatedRanges` で使う。`.sparse` の access は変えない
  (SET_SPARSE・SET_ZERO_DATA が要る)
- factory の名前が操作の名前 (`sparse`) で、求める権限が読めないことが原因の 1 つ。名前を権限で付け直すか、同じ factory を読み取りの操作が
  使い回している所が他に無いかを `SMB2CreateRequest` の static の一覧で確かめる
- 求める access の条番号を引いてコメントに残す

## テスト

- unit: 既存の `allocatedRanges` の台本に、CREATE の DesiredAccess に FILE_WRITE_DATA (0x2) が立っていないことの assert を足す。factory を `.sparse` に戻す変異で赤
- E2E: 普通のファイルを置く読み取り専用の share は `test/e2e/smb/` に無い (`read only = yes` は `msdfs.conf` の `msdfs root = yes` の share だけ。2026-12-05 に確認) ので、
  profile に足して `sparse --query` が通ることを見る
- wire が変わるので `make test` → `bin/e2e/container-samba.sh` → `make smoke`

## 進捗

- [x] 修正とテスト (unit・Linux container の Samba E2E)
- [x] push と verify-agent-push (4233d83 で rc=0。2026-12-05)

## 結果 (2026-12-05)

commit `fix: allocatedRanges は読み取りだけの CREATE で開く (issue 177)`:
- `SMBClientSession.allocatedRanges` は `.read(path:directory: false)` (DesiredAccess 0x81 = FILE_READ_DATA | FILE_READ_ATTRIBUTES) で開く。`.sparse` (0x83) との違いは DesiredAccess だけで、
  disposition・create options・share access は同じ。`.sparse` の access は変えていない (SET_SPARSE・SET_ZERO_DATA が使う)。`.sparse` の doc に「書き込む FSCTL 用」と書いた
- 求める access の根拠: 条番号は引けていない (MS-FSA の節ページを WebFetch で取れなかった)。代わりに FSCTL の control code そのものを読んだ。CTL_CODE の bit 14〜15 (RequiredAccess) は
  QUERY_ALLOCATED_RANGES 0x940CF が 1 (FILE_READ_ACCESS)、SET_ZERO_DATA 0x980C8 が 2 (FILE_WRITE_ACCESS)、SET_SPARSE 0x900C4 が 0 (FILE_ANY_ACCESS)。計算で確かめ、`allocatedRanges` のコメントに残した
- factory の名付け直しはしていない (下の「記録」)

テスト:
- unit: `SMBSessionOperationTests.testSparseSessionOperationsDriveFsctlsOverTransport` に、3 つの CREATE の DesiredAccess (offset 88) の assert を足した。QUERY_ALLOCATED_RANGES の CREATE は
  FILE_WRITE_DATA が立たず FILE_READ_DATA が立つ。変異 (mutate-verify): `.sparse` に戻すと red
- E2E: `test/e2e/smb/smb302-encrypted-required.conf` に `[readonly]` share (`/srv/smbee/public` を `read only = yes` で出す) を足し、
  `SMBeeE2ETests.testAllocatedRangesWorksOnAReadOnlyShare` を足した。public に書いたファイルを readonly から開き、`setSparse` が accessDenied になること (share が本当に読み取り専用であること) と、
  `allocatedRanges` が空でない範囲を返すことを見る。smb302-encrypted-required でだけ走る。Linux container の Samba (smb302-encrypted-required) で pass (skip ではない) を確かめた。
  e2e.yml の smb302 の `required_test` に入れたので、CI で skip のまま緑にはならない
- `docs/testing.md` の smb302 の profile の行に `[readonly]` share を書いた
- `make smoke` はこの Mac に XCTest が無く回せない。3 つの profile の E2E は push の後の CI (verify-agent-push) で見る

反証レビュー (opus 1 周 + 指摘を直した commit の 2 周目):
- 壊せなかった: 読み取りだけの open に変えて新しく失敗する場面は無い (書き込み access が要らなくなった分、deny-write で開かれたファイル・READONLY 属性のファイルでも通る)。
  `allocatedRanges` の入口は 1 つ (`smbcli sparse --query` もここを通る)。`[readonly]` share を足しても、share の一覧の検査はどれも「含む」の判定なので壊れない
- 採った (commit `test: 読み取りだけの共有の E2E を smb302 の必須のテストに入れる (issue 177・161)`):
  - P2: 新しい E2E は QAR が unsupported なら XCTSkip するので、必須に入れないと skip のまま緑になる → e2e.yml の smb302 の `required_test` に足した
  - P3: 条番号の代わりに CTL_CODE の読みをコメントに残す
- 記録だけ:
  - P2: 同じ形の過剰な権限が `SMB2CreateRequest.byteRangeLock` に残る。`withFileLock(shared: true)` は「読み手どうしの調整」に使うと doc にあるのに READ|WRITE で開くので、
    読み取り専用の share・読み取りの権限しか無い利用者では CREATE で断られる。allocatedRanges と別の操作なので、この issue では直さない (別に起票する候補)。
    ほかの factory (`metadata`・`reparsePoint`・`querySecurity`・`changeNotify`・`uploadResume`) はレビュワーが呼び出し元と突き合わせて問題なしと見た
  - factory を権限で名付け直す案は採らなかった。読み取りの操作が `.sparse` を使い回していたのは allocatedRanges だけで、直した後は名前と用途 (書く FSCTL) が合う
  - samba-compat.yml の smb302 の行 (Samba 4.15・4.17、毎週) の `required_test` には足していない。古い Samba が read only の share への書き込みの open に ACCESS_DENIED 以外を返すと
    `setSparse` の catch に当たらず fail する恐れがある (レビュワーの推測。記憶では ACCESS_DENIED を返す)。毎週の run が落ちたらここを見る
