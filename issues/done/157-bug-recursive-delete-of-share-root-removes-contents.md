# 157 bug: 再帰の delete に share の root (空の path) を渡すと、どの入口も断らずに中身を消しにいく

起票日: 2026-12-05
関連: [158](../158-bug-recursive-delete-directory-detection-lives-in-cli.md), [163](../163-chore-entry-parity-audit-low-findings-and-rejections.md)

## 概要

`SMBSession.deleteRecursively` (`SMBSession+Operations.swift`) は、`path` が空 (share の root) でも断らない。`directory: true` なら root を開いて列挙し、子を 1 つずつ再帰で消し、最後に root 自身の delete を試みる。
`smbcli rm -r smb://host/share` は `endpoint.path` (空) をそのまま `SMBee.delete(… directory: directory || recursive, recursive: recursive …)` に渡す。
directory の copy は、コピー元・コピー先の検査 (`SMBPath.validateDirectoryCopyTarget`) を持つ。delete には、root を名指しした再帰を止める検査が無い。

2026-12-05 の entry-parity 監査 (forge Minimum+) の中で 2 体が言及し、反証の担当が high の発見に上げた (監査の型の外)。
main が `deleteRecursively` の本体 (path の検査が depth と名前だけ) と `Remove.run` を読んで確かめた。同日の反証レビュー (opus) が、URL の parse から CREATE の encode までの経路を読み、空の path を断る箇所がどこにも無いことを確かめた (下)。**実行では確かめていない** (最後の root の delete がどの status で失敗するかは未実測)。

## 詳細

### 経路 (反証レビューの読み。main は `nameBytes.isEmpty ? [0] : nameBytes` と `.`・`..` を落とす行を確かめた)

- `SMBURLParser.parseReadURL` は空の要素を詰めて分けるので、`smb://h/share` も `smb://h/share/` も path は `""`。`SMBPath.normalize("")` は `""` を返す
- `Remove` に `validate()` は無い。`SMBClient.withSession` は path を受け取らない。`deleteRecursively` が呼ぶ検査は `validateRecursionDepth` と、子の名前の `validateDirectoryEntryName` だけ
- `SMB2Create.encodeRequest` は、名前が空なら root を開く CREATE を組む
- 列挙の `.` と `..` は `SMB2QueryDirectory.decodeResponse` が落とすので、名前の検査で全体が止まることはない。子のパスは `joinSMBPath` が root の直下の名前として組む
- root を意図して消すことを書いた docs・テストは無い (`Tests` に `path: ""` の delete は無い)
- `--dry-run` で root を渡すと、計画の最後の行が path `""` の delete になる

### 発火条件

`smbcli rm -r smb://host/share` (path を打ち忘れた・変数が空だった script)。share の中身が全部消える (コードの経路として確定。実行は未確認)。最後の root の delete はエラーで終わるはず (status は未実測)。
ライブラリでは `SMBee.delete(… path: "", directory: true, recursive: true)`。
利用者が頼んだとおりの動作とも読めるので、bug か仕様かはユーザーの判断が要る (下)。

## 決定 (2026-12-05 ユーザー)

- 案 A (ライブラリの `deleteRecursively` の頭で、空の path の再帰の delete を断る) を採る

## 対応方針

1. container の Samba で 1 回再現し、最後の root の delete の status を記録する
2. 扱いを決める (ユーザーの判断)
   - 案 A: ライブラリの `deleteRecursively` の頭 (最初の CREATE の前) で、空の path の再帰の delete を断る。何が起きるか: share の中身を全部消す操作がエラーになる。失うもの: share を空にする用途で `rm -r` を root に打っていた利用者は、子を名指しして消すことになる
   - 案 B: 断らず、CLI に明示の flag (例: `--allow-share-root`) を足して、無ければ断る。ライブラリは今のまま。失うもの: 判断が CLI だけに置かれ、ライブラリを直接呼ぶ利用者は守られない (entry-parity の N1 の形)
   - 案 C: 今のまま (仕様)。docs と `rm` の help に「root を渡すと中身を全部消す」と書く
   推奨は案 A
3. テスト: `InMemoryTransport` で、root を渡した再帰の delete が、列挙の要求を 1 つも送らずに失敗することを確かめる。検査を外すと赤になることを見る

`Sources/SMBee` の操作の挙動を変えるので、make test → commit → smoke の順で進める。

## 進捗

- [x] 再現: 取らないと決めた (断りは request を送る前に起きる。下の「結果」)
- [x] 案の判断 (ユーザー): 案 A
- [x] 修正とテスト
- [x] push と verify-agent-push (7857535。Performance run 47509051648。rc=0)

## 結果 (2026-12-05)

commit `fix: share の root の再帰 delete はライブラリで断る (issue 157)`:
- `SMBPath.validateRecursiveDeleteTarget(_:)`: `normalize` した結果が空 (`""`・`/`・`\`) なら `SMBError.invalidRecursion("refusing to recursively delete the share root")`
- `SMBSession.deleteRecursively` が `validateRecursionDepth` の直後 (最初の CREATE より前) に呼ぶ。one-shot (`SMBClient.delete`) と session (`SMBClientSession.delete`) の両方がここを通る。
  dry run も断る (dry run では列挙できるのに本番で断られる、という食い違いを作らない)。`recursive: false` の root の delete は従来どおり
- 公開の delete の 6 つの overload の doc に Throws、`docs/smb-protocol.md` の URL / path の節に root の扱い、`smbcli rm` の `-r` の help に「share の root は断る」を足した

テスト: `SMBSessionOperationTests.testRecursiveDeleteOfShareRootIsRefusedBeforeAnyCreate` (`""` / `/` / `\` × dryRun × one-shot / session で `invalidRecursion` になり、
CREATE を 1 本も送らない。`recursive: false` の root と `dir`・`/dir/sub` は断らない)。
変異: `deleteRecursively` から呼び出しを外すと red (mutate-verify。テストを書き足した後に当て直した)。Linux container の unit と SwiftLint strict は緑。

再現 (対応方針 1) は取っていない: 断りは wire の request を送る前に起きるので、最後の root の delete の status は修正の確かめに要らない。既存の delete の経路の E2E は push の後の CI が回す。

レビュー (opus の敵対的レビュー) の扱い:
- 採った: P3 (`directory: false` の root も確かめる → テストのケースに足した)、P3 (doc と help に root の扱いが無い → 足した)
- 採らなかった (記録だけ):
  - root を指す symlink を delete の対象にする形: 脅威モデルの外 (書き忘れ・空の変数の事故を止める検査で、名指しした別名までは追わない)
  - 不正な path (`.`・`..`・空の要素) のエラーが、`directory: false` の dry run と continueOnError のときに今までより早く出るようになった: エラーの種類は同じで、早く出て困る経路は無い
  - root の dry run も断る: 意図した挙動 (上の一貫性)
  - 再帰の各段で検査が走る: 1 回の normalize で、network の往復に比べて無視できる
