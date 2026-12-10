# 154 bug: SMBRecursiveAction.path が操作によってローカルのパスにもリモートのパスにもなり、docs の例と食い違う

起票日: 2026-12-05
関連: [129](../129-bug-smbcli-mget-recursive-bypasses-library-guards.md), [130](../130-design-cli-only-types-in-library-public-api.md), [155](../155-chore-encapsulation-audit-low-findings-and-rejections.md)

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

- [x] `relativePath` の追加と docs・テスト (2026-12-10)
  - commit:
    - `feat: SMBRecursiveAction に relativePath を足し、smbcli の検証と JSON をそれに寄せる (issue 154)`
    - `fix: smbcli の検証で比べる 2 つのファイルを relativePath と root から組む (issue 154 の反証レビュー)`
  - `relativePath` は操作の root からの SMB の相対パス (root 自身は `""`)。ライブラリが出す action は kind と操作に関わらず全部埋める。
    `path` の値は変えていない。`init(kind:path:)` は source の互換のために残し、`relativePath` は `""` になる
  - smbcli の検証は `remoteRelativePath` / `localRelativePath` をやめた。`verifiedPair(of:remoteRoot:localDirectory:)` を使い、
    比べる 2 つのファイルを両方とも `relativePath` とそれぞれの root から組む。copy は source と destination の root から組む。
    `verifiedRelativePath(of:)` は要素を `validateDirectoryEntryName` で確かめ、空・`.`・`..` を断る。root の外を指すパスを断る性質は残っている
  - 再帰の `--json` の行に `relativePath` のキーを足し、`docs/smbcli-json.md` の例を実際の形に直した (`/` が `\/` と出ることも書いた)
  - `docs/api-stability.md` の Breaking changes に書いた。Equatable が `relativePath` も比べるので、ライブラリが出す action は
    `SMBRecursiveAction(kind:path:)` と等しくならない
  - 対応方針 5 (ライブラリが出した action から JSON を組んで照合するテスト) は、dry-run の download のテストの終わりに置いた
- 変異 (Linux。どれも狙ったテストだけが赤):
  - v1: download の relativePath を entry 名にする
  - v2: `verifiedRelativePath` の検査を外す
  - v3: copy の relativePath を entry 名にする
  - v4: `deleteRecursively` の再帰に relativePath を渡さない
  - v5: JSON から relativePath を外す
  - v6: upload の resume の skip の relativePath を `remoteChild` にする
  - v7: `verifiedPair` がリモートの root を落とす
- unit 全体 (Linux): 1231 本・skipped 32・失敗 0。`make lint`: 違反 0。macOS の `swift build` も通った。wire は変えていないので smoke は不要
- 反証レビュー (opus): P1 は無し。P2 1 件と P3 3 件は 2 つ目の commit と、この節で直した
  - P2: 検証で比べる 2 つのファイルを、別々の値 (`action.path` と `relativePath`) から作っていた
  - P3: upload の skip を root の無いテストでしか固定していなかった
  - P3: docs の `/` のエスケープ
  - P3: この進捗の書き戻し
  - 壊せなかった観点:
    - relativePath の埋め損ねは無い。`relativePath:` の無い構築は Sources で 0 件
    - root の正規化の違いで食い違う経路は無い
    - Equatable の変化で意味の変わる比較は、repo の中に無い
    - docs と DocC に、`path` の意味を書いた古い記述は無い
- 残すもの: 次の 2 つの skip の `relativePath` には、root を指定したテストが無い。どちらも resume の skip (v6) と同じ式を使う
  - upload の `nameCollision` の skip (`SMBClientAPI.uploadDirectoryRecursive`)
  - 既にある dir の skip (`skipExisting && !created`)
  - 確かめるには、dry-run でない upload の台本 (CREATE の collision) が要る。その経路を変えるときに足す
