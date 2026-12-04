# 177 bug: 読み取りだけの allocatedRanges が書き込み権限つきの CREATE で開く

起票日: 2026-12-05
関連: [176](176-bug-allocated-ranges-silently-truncated-on-buffer-overflow.md), [181](181-chore-broken-code-audit-low-findings-and-rejections.md)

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
