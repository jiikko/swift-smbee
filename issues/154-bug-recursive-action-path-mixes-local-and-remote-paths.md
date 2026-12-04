# 154 bug: SMBRecursiveAction.path が操作によってローカルのパスにもリモートのパスにもなり、docs の例と食い違う

起票日: 2026-12-05
関連: [129](129-bug-smbcli-mget-recursive-bypasses-library-guards.md), [130](130-design-cli-only-types-in-library-public-api.md), [155](155-chore-encapsulation-audit-low-findings-and-rejections.md)

## 概要

公開の型 `SMBRecursiveAction` (`SMBRecursiveOperation.swift`) の `path: String` は、何のパスかを型でも doc でも言っていない。
再帰の download は、ローカルの URL の `.path` (POSIX の絶対パス) を入れる (`SMBClientAPI.swift` の `actionChild = reportedDirectory.appendingPathComponent(entry.name)` → `SMBRecursiveAction(kind: .download, path: actionChild.path)`)。
一方、`docs/smbcli-json.md` の再帰の `--json` の例は `{"action":"download","path":"dir\\file.txt"}` (SMB の相対パス) で、実際の出力と合わない。
smbcli は upload・copy の action の `path` を SMB のパス (share の root からのパス) として読み、操作の root からの相対パスを自分で計算し直す (`SMBCLI.swift` の `remoteRelativePath(path:root:)`。呼び出しは 2 か所)。download の検証 (`verifyRecursiveDownloads`) は `path` をローカルのパスとして読む (`localRelativePath(file:directory:)`。呼び出しは 1 か所)。
つまり smbcli の本番のコードはライブラリと同じ前提で動いていて、食い違っているのは docs の例と、手で作った action を使うテストだけ。

2026-12-05 の encapsulation 監査 (forge Minimum+) の発見 (E3 生の値の越境)。main が `SMBRecursiveAction` の定義・`actionChild` の 6 か所・docs の例・`remoteRelativePath` を読んで確かめた。
`get -r --json` の出力は、反証レビューがコードで確かめた: `onAction` は `writeRecursiveAction` をそのまま呼び、`recursiveActionLine` は `action.path` を変えずに出す。出力は `{"action":"download","path":"/abs/dest/dir/file.txt"}` の形 (`--dry-run` も同じ。相対の destination は cwd からの絶対パスになる)。

## 詳細

- 操作ごとの `path` の中身 (反証レビューの読み): download は `download`・`mkdir`・`skip` がローカルの絶対パス。upload は `upload`・`mkdir`・`skip`、copy は `copy`・`mkdir`・`skip`、delete は `delete` が SMB のパス (share の root から)。`mkdir` と `skip` は、kind が同じでも操作によって中身が変わる
- docs の例の `dir\\file.txt` は、root を空にした upload の形にしか合わない
- ライブラリは download の走査の中で `relativeChild` (root からの SMB の相対パス) を計算しているが、action には入れていない
- テストは反対の前提のまま両方が緑になっている: ライブラリの側 (`SMBDirectoryTransferTests`) は download の `path` をローカルの絶対パスで固定し、CLI の側 (`SMBCLIBatchTests.testRecursiveActionLineFormats`) は `SMBRecursiveAction(kind: .download, path: "dir\\file.txt")` を手で作って出力の形を確かめる

### 発火条件

- `get -r --json` の出力を docs の例の形 (SMB の相対パス) で読む利用者は、ローカルの絶対パスを受け取る
- `SMBRecursiveAction` を受ける新しい呼び出し側が、`path` をどちらかに決めて扱うと、もう片方の kind で誤る。compile は通る (silent)

## 対応方針

2. 挙動を変えない追加として、`SMBRecursiveAction` に `relativePath` (操作の root からの SMB の相対パス) を足す。`path` の今の値は公開の挙動でテストが固定しているので変えない。`public init(kind:path:)` は残す
3. smbcli の `remoteRelativePath` の 2 か所と `localRelativePath` の 1 か所を `relativePath` に替える
4. docs の例を実際の出力に直す (または JSON に `relativePath` を足す)
5. ライブラリが実際に出した action から JSON を組み、docs の例の形と照合するテストを 1 本置く (手で作った action で確かめるテストは、ライブラリの出力が変わっても落ちない)

採らなかった案: `path` がローカルかリモートかを表す enum を足す。利用者が smbcli の 1 つだけの今は要らない (監査の反証の担当の判定)。再提起の条件: `relativePath` を足した後も取り違えが起きたとき。

公開 API に足す変更なので docs/api-stability.md を確かめる。wire は変わらないので smoke は要らない。

## 進捗

- [ ] `relativePath` の追加と docs・テスト
