# 175 bug: smbcli setacl が allow の ACE を deny より前に並べる

起票日: 2026-12-05
関連: [181](181-chore-broken-code-audit-low-findings-and-rejections.md)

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
