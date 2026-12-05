# 159 bug: ファイルの copy が同じパスを断らず、overwrite のときコピー元を長さ 0 に切り詰める

起票日: 2026-12-05
関連: [144](../144-refactor-smb-name-component-validation-rules-diverge.md), [163](../163-chore-entry-parity-audit-low-findings-and-rejections.md)

## 概要

`SMBSession.copyFile` (`SMBSession+Operations.swift`) は、コピー元を読み取りで開いた後、コピー先を `.upload(path: toPath, overwrite: overwrite)` で開く。`fromPath` と `toPath` が同じかは見ない。
directory の copy は `SMBPath.validateDirectoryCopyTarget` で同じパス・配下へのコピーを断る (呼ぶのは 3 か所。`grep -rn validateDirectoryCopyTarget Sources`)。ファイルの copy には対応する検査が無い。
`SMB2CreateRequest` の `shareAccess` は 0x7 (読み・書き・削除を共有) なので、同じファイルを上書きで開く 2 つ目の CREATE は共有違反にならず、コピー元が長さ 0 に切り詰められる可能性がある。

2026-12-05 の entry-parity 監査 (forge Minimum+) の発見 (N2)。main が `copyFile` の頭と `shareAccess` の値を読んで確かめた。
実サーバで切り詰めが起きることを 2026-12-06 に確かめた (下の「実測」)。

## 詳細

### 発火条件

`smbcli cp --replace smb://host/share/a.txt smb://host/share/a.txt` (または大小・区切りだけが違う同じパス)、ライブラリでは `copy(fromPath: "a.txt", toPath: "a.txt", overwrite: true)`。
`overwrite: false` なら、コピー先の CREATE (disposition FILE_CREATE) が名前の衝突で止まるので害は無い。`overwrite: true` の disposition は 0x5 (OVERWRITE_IF)。
入口 (`SMBClient.copy`・`SMBClientSession.copy`・`Copy.run`) のどれも同じパスを断らない (`validateSameShare` が見るのは host・port・user・share だけ。反証レビューの読み)。
切り詰めが起きれば、copychunk か fallback の読み取りが短くなり、何かの error で終わるはず。error で終わっても、コピー元の中身は失われている。

## 対応方針

1. container の Samba の E2E で 1 回再現し、切り詰めが起きるかを確かめる (2026-12-06 に済んだ。起きた)
2. 直し方を選ぶ (監査の中で割れた)
   - 案 A: 全部の入口が通る `copyFile` の頭 (最初の CREATE の前) に、directory と同じ比べ方の検査を置く。大小を区別する share で `a` → `A` のコピーも断ることになる
   - 案 B: `overwrite: true` のときだけ断る
   - 案 C: コピー元を FILE_SHARE_READ だけで開き、サーバの共有違反に任せる (パスの比べ方に頼らない)。ほかのクライアントが書き込み中のファイルを copy できなくなる
3. 比べ方は directory と file で 1 つの関数にする (144 の名前の規則の統合と合わせる)
4. テスト: fake の transport で、同じパスのとき 2 つ目の CREATE が送られないことを確かめる

wire に出る要求が変わるので smoke が要る。

## 実測 (2026-12-06)

container の ubuntu:24.04 の distro Samba (smb302-encrypted-required) に、使い捨ての E2E テスト (commit していない) で当てた。
15 byte のファイルを upload し、`SMBClientSession.copy(fromPath:toPath:overwrite: true)` を当ててから、コピー元を読み直した。

| コピー先 | copy の結果 | コピー元の長さ |
|---|---|---|
| 同じパス (`x-a.txt` → `x-a.txt`) | `invalidValue("short SMB copy: 15 bytes remaining")` を throw | 0 |
| 大小だけが違うパス (`x-b.txt` → `x-B.TXT`) | 同じ | 0 |

- コピー元は長さ 0 に切り詰められ、中身は失われた。copy は error で終わるが、終わった時点でデータは無い
- この profile の Samba は大小を区別せずに名前を照合するので、大小だけが違うパスも同じファイルとして切り詰める
- `overwrite: false` は `nameCollision` (0xC0000035、CREATE) で止まり、切り詰めない (上の 2 回目の copy で確かめた。コピー元は既に 0 だったので長さは見ていない)

重さは「未実測」から、利用者のデータを失う不具合に上がった。

## ユーザー決定 (2026-12-06)

案 B: `overwrite: true` のときだけ、`copyFile` の頭 (最初の CREATE の前) で同じパス (大小を無視して比べる) を断る。`overwrite: false` は今も名前の衝突で止まるので触らない。
8.3 の短い名前や hard link のように、パスが違って実体が同じ組は防げない (この決定で受け入れた)。

## 修正 (2026-12-06)

- `SMBPath.validateFileCopyTarget(fromPath:toPath:overwrite:)` を足し、`SMBSession.copyFile` の頭 (最初の CREATE の前) で呼ぶ。`overwrite: true` のときだけ、
  directory の copy と同じ `canonicalComparisonComponents` (大小と Unicode の正規化を畳む) で比べ、同じなら `SMBCodecError.invalidValue("copy destination is the source file")` を投げる。
  入口 (`SMBClient.copy` 2 つ・`SMBee.copy` 2 つ・`SMBClientSession.copy`・`smbcli cp`・`copyDirectory` の子) は全部 `copyFile` を通る
- 公開の copy の doc 5 つに Throws を書いた
- unit (`SMBSessionCopyTests`): 同じパスと大小・区切りだけが違うパスは要求を 1 本も送らずに断る・別の directory の同じ名前は断らない (`cp -r --replace` の子の形)・`overwrite: false` は断らずサーバの名前の衝突に任せる
- E2E (`testOverwritingCopyOntoTheSourceIsRefusedAndKeepsTheSource`、smb302-encrypted-required の `required_test`): 同じパスと大小違いを断り、コピー元が残る。`overwrite: false` は `nameCollision` で止まり、コピー元が残る
- 変異で red を確認: 検査の呼び出しを外す・大小の畳みを外す (`normalize` の文字列で比べる)・`guard overwrite` を外す・ファイル名だけを比べる (`.last`)

### 反証レビュー (opus、実装) の扱い

- 採った: 別の directory の同じ名前を断らないことの対照が無く、ファイル名だけを比べる変異が緑のまま通った (P2。unit を足し、変異で red を確認)・doc の「ignoring case」は Unicode の正規化も畳むことを言っていない (P3)・
  検出しない別名の一覧に symlink と `::$DATA` が無い (P3)・E2E が `overwrite: false` の同じパスを確かめていない (P3)・E2E の catch が直す前の失敗 (`short SMB copy`) も受け止める (P3。message を照合する)
- 記録 (実測で再現しなかった): 既定の stream の別名 `x.txt::$DATA` と、ドットの無い ı (U+0131) が検査を素通りする (P2)。2026-12-06 に container の Samba で当てた結果、
  `::$DATA` / `::$data` は `OBJECT_NAME_INVALID` で断られ (この profile は stream を扱わない)、`ınfo.txt` は別のファイルとして作られた。どちらもコピー元は残った。
  NTFS の Windows のサーバでは `::$DATA` が本体の stream なので切り詰めるはず (未実測)。再提起するなら、Windows か stream を有効にした Samba (`vfs objects = streams_xattr`) で `copy(x.txt → x.txt::$DATA, overwrite: true)` のコピー元の長さを採ってから
- 記録 (受け入れ): error の型が `SMBCodecError.invalidValue` で、直す前の途中の失敗 (`short SMB copy`) と case が同じ (message で見分ける)。パスの検査の誤りを invalidValue にする慣習 (`normalize`・share 名) に合わせた。
  `overwrite: true` で `toPath` が不正かつコピー元が無いとき、以前の `notFound` (終了コード 4) が `invalidValue` (1) になる
- [250](../250-bug-directory-copy-into-ancestor-can-overwrite-unread-source.md) に切り出した (container Samba で再現): 祖先への directory の copy (`copyDirectory(from: "a\\b", to: "a", overwrite: true)`) は、まだ読んでいないコピー元のファイルを OVERWRITE_IF で上書きしうる (P2 の参考。この差分の前からある)

## 進捗

- [x] E2E での再現 (2026-12-06。上の実測)
- [x] 案を選んで直す (fix(session): overwrite の copy で同じファイルへの copy を断る (issue 159))
- [x] push と verify-agent-push (2026-12-06。`bin/ci/verify-agent-push c37526837d37701a35425371e2014a418e90d1ec` rc=0。Test / E2E / Performance とも success)
