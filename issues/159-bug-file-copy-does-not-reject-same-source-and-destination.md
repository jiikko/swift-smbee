# 159 bug: ファイルの copy が同じパスを断らず、overwrite のときコピー元を長さ 0 に切り詰める

起票日: 2026-12-05
関連: [144](144-refactor-smb-name-component-validation-rules-diverge.md), [163](163-chore-entry-parity-audit-low-findings-and-rejections.md)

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

## 進捗

- [x] E2E での再現 (2026-12-06。上の実測)
- [ ] 案を選んで直す
