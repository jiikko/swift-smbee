# 175 bug: smbcli setacl が allow の ACE を deny より前に並べる

起票日: 2026-12-05
関連: [181](../181-chore-broken-code-audit-low-findings-and-rejections.md)

## 概要

broken-code 監査 (2026-12-05。audit skill → forge Minimum+) の発見 (swift-language-expert が挙げ、architecture-reviewer が確かめた。重要度は high)。
`SetACL.run` (`Sources/smbcli/SMBCLI.swift`) は DACL を

```swift
let aces = try allow.map { try parseACE($0, type: 0) } + deny.map { try parseACE($0, type: 1) }
```

で組む。`--allow` の ACE が必ず `--deny` の ACE より前に入る。Windows の access check は DACL を先頭から順に読み、求められた権限が allow で
揃った時点で許可するので、同じ trustee (または同じ利用者が属する group) に allow と deny の両方があり、前の allow が求められた権限を全部満たすと、後ろに置いた deny は読まれない (allow が一部しか満たさなければ、残りの bit には deny が当たる)。
canonical な並びは deny が先 (MS-DTYP の条番号は未照合)。

## 発火条件

- `smbcli setacl smb://… --allow S-1-1-0:0x1F01FF --deny S-1-5-21-…-1001:0x00010000` のように、広い allow と、それに含まれる利用者への deny を同時に渡す
- 期待: その利用者は deny した権限 (例では DELETE) を使えない。実際: Everyone の allow が先に当たり、deny は働かない
- エラーも警告も出ず、`setacl` は成功する。`getacl` で読むと ACE は 2 つとも入っているはずなので (コードからの読み。実サーバでは未確認)、並びを見ない限り気づけない
- `--allow` と `--deny` は別々の配列で、利用者が打った順は入口で失われる (打つ順を変えても並びは変わらない)
- 実サーバでの確認はしていない (コードを読んで導いた)。Samba が DACL を順に評価するかは ACL の backend による (未実測)

## 決定 (2026-12-05 ユーザー)

- 1 + 3 を採る: CLI で deny を先に組み、canonical な並びに並べ替える helper を公開して CLI もそれを使う。ライブラリは渡された DACL を自分では並べ替えない

## 対応方針 (どの層で直すかの判断が要る)

1. **CLI で deny を先に組む** (`deny.map + allow.map`) [推奨。まずこれ]。codec は変わらない。help に並びの規則を書く。失うもの: なし (今の並びを意図して使う手段は、もともと無い)
2. ライブラリの `SMB2SetInfo.validateWritableDACL` で、canonical でない並びを `force` なしでは断る。失うもの: 公開の `setSecurityInfo` に、意図して
   allow を先に並べた DACL を渡している利用者の呼び出しが失敗する (`force` で通せる)
3. canonical な並びに並べ替える helper を公開し、CLI もそれを使う。ライブラリが渡された DACL を自分では並べ替えない (意図した並びを変えない)

1 だけだと、公開の API を直接呼ぶ利用者には同じ落とし穴が残る。1 + 3 が、既存の呼び出しを壊さずに入口を揃える形。継承された ACE (inherited) を
明示の ACE の後ろに置く規則まで扱うかも決める (今の `setacl` は明示の ACE だけを書く)。

## テスト

- unit: `--allow` と `--deny` を渡した `setacl` が送る security descriptor の bytes で、ACE の type の並びが deny → allow であること。連結の順を戻す変異で赤
- E2E (Samba): deny した利用者の DELETE が `ACCESS_DENIED` になること。Samba の ACL の backend で順の評価が再現するかを先に確かめる (再現しないなら E2E は置かず、その理由を書く)。
  `test/e2e/smb/*.conf` と `bin/e2e` に `vfs objects` / `acl_xattr` の指定は無く (grep 0 件)、今の profile では NT ACL が POSIX ACL に写されるので、
  順の評価も ACE が 2 つとも読めることも再現しない見込みが高い。E2E を置くなら `acl_xattr` を入れた profile を先に足す
- CLI だけの修正なら production の wire の codec は変わらないが、送る bytes が変わるので `bin/e2e/container-samba.sh` で `setacl` / `getacl` を通す

## 進捗

- [x] 1. CLI で deny を先に組む
- [x] 3. canonical な並びに並べ替える helper を公開し、CLI もそれを使う
- [x] unit のテストと変異
- [x] Samba で setacl / getacl を通す (下。並びは Samba では確かめられない)
- [x] push と verify-agent-push (7857535。Performance run 47509051648。rc=0)

## 結果 (2026-12-05)

commit `fix(smbcli): setacl は deny の ACE を allow より前に書く (issue 175)`:
- `SMBAccessControlEntry.canonicallyOrdered(_:)` (公開): 明示の deny → 明示の allow → 継承の ACE (渡された順のまま) に並べる。deny は AceType 0x01 / 0x06 / 0x0A / 0x0C、
  継承は AceFlags の INHERITED_ACE (0x10) で判定する (MS-DTYP 2.4.4.1)。並びの規則は Win32 の "Order of ACEs in a DACL" (明示が継承より前、明示の中では deny が先)。
  継承の ACE は継承の段 (親・祖父母…) の情報が ACE に無いので並べ替えない
- `SetACL.makeDACL()` がこの helper を通す。`--allow` / `--deny` の help に並びを書いた
- ライブラリの `setSecurityInfo` は渡された順のまま書く (ユーザー決定)。`SMBee.setSecurityInfo` と `SMBClientSession.setSecurityInfo` の doc に helper を案内した

テスト:
- `SMBCLIHelperTests.testSetACLWritesDenyACEsBeforeAllowACEs`: `--allow` を先に打っても type の並びが [1, 0, 0]。変異: `makeDACL` から helper を外すと red
- `SMBFileInfoCodecTests.testCanonicallyOrderedPutsExplicitDenyFirstAndKeepsInheritedOrder`: 4 種の deny、object の allow、継承の allow → deny の順が保たれる。
  変異: 継承を区別せず deny を全部先に出す素朴な形に戻すと red

テストの節の「送る security descriptor の bytes」の unit は置いていない: 並びを決めるのは `makeDACL` で、そこから bytes への encode は既存の codec のテストが守る。

Samba での確認 (`smb302-encrypted-required` の profile、Linux container の smbcli。台本は使い捨て): put したファイルに
`--allow <owner>:0x1F01FF --allow S-1-1-0:0x120089 --deny S-1-1-0:0x2` で setacl → rc=0 で受け付けた。読み直した DACL に deny の ACE は無かった
(POSIX ACL の backend が保存しない。読み直すと allow が 5 つで、owner と group (S-1-22-2-1001) が 2 つずつと S-1-1-0)。よって Samba では並びも評価の順も確かめられない。
このことを `SMBee.setSecurityInfo` の doc の Samba の注記に書いた。E2E は置かない (理由は同じ)。Windows と `acl_xattr` を入れた Samba での評価の順は未確認。

レビュー (opus の敵対的レビュー) の扱い: 採った P3 は 2 つ (公開の `setSecurityInfo` の doc から helper へ案内が無い → 足した、
送る bytes が変わるのに実サーバで通していない → 上の Samba の確認)。採らなかった指摘は無い。
