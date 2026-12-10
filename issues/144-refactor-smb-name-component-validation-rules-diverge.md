# 144 refactor: SMB の名前 1 要素の妥当性の規則が複数の場所にあり、条件が違う

起票日: 2026-12-05
関連: [131](131-chore-design-audit-low-findings-and-rejections.md) (L1), [137](done/137-bug-smbcli-mget-recursive-writes-smb-relative-path-as-one-local-filename.md), [146](146-chore-duplication-audit-low-findings-and-rejections.md)

## 概要

SMB のパスの 1 要素 (ファイル名・share 名) が妥当かを決める規則が 5 か所にあり、NUL・空の要素・区切りの扱いが違う (反証レビューが 5 か所の実在と、下の差を確かめた)。
具体的な差: NUL は `validateDirectoryEntryName` が断り、`normalize` と `SMBShareName` は断らない。

- `SMBPath.swift`: `SMBShareName` / `normalize` / `validateDirectoryEntryName`
- `SMBProbe.swift`: `decodeSMBURLPathComponent`
- `SMBClientSession.swift`: `directoryEntry(matching:)` (自前の `.` / `..` の検査。`normalize` を通らない)

2026-12-05 の duplication 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の発見。実行での再現はしていない (コードを読んで導いた)。

## 発火条件 (未確認を含む)

- `directoryEntry(matching:)` に空の要素を含む path (`a\\b`) を渡すと、`stat` は断るのに、こちらは受ける (`SMBPathSeparator.split` を、空の要素を落とす指定のまま呼ぶため。反証レビューが確かめた)
- 5 か所のどれかに規則を足す (例: NUL を断る) と、ほかの入口は通す

## 対応方針

1. 先にテスト: 空の要素・`.`・`..`・区切り・NUL を含む名前を、5 つの入口に通して結果を表にする (今の食い違いの記録を兼ねる)
2. `SMBPath` に package の検査を 1 つ置き (空・`.` / `..`・区切り・NUL)、各所がこれを呼ぶ
3. `directoryEntry(matching:)` を `SMBPath.normalize` に通す前に、呼び出し元が渡す path の形 (先頭の `/`・`/` 区切り) を確かめる。`normalize` は空の要素を断る以外にも path を書き換えうるので、挙動が変わるかもしれない (反証の担当の指摘。未検証)
4. NUL を新しく断るのは公開 API の入力を狭める変更。docs/api-stability.md と照らす
5. error の文言をテストが見ている (監査の指摘)。変えるなら `Tests/` を grep する
6. 131 の L1 と同じ作業にする

## 記録の監査から移したもの (2026-12-10)

- [169](done/169-chore-security-audit-low-findings-and-rejections.md) の記録 4: 公開の列挙の API (`SMBClientSession.list(path:)`・`SMBee.list`・`SMBClient.list` など) は `SMBDirectoryEntry.name` を検査せずに返す。
  利用者が名前でローカルのパスを組むと、`..` や区切りを含む名前で外へ出うる。案: 列挙の decode の段で検査して検査済みの名前だけを返す
  (正規の名前を断らないかの実測が要る) / 検査の関数を public にして DocC に「名前はサーバ由来」と書く。obaket が list の名前でローカルのパスを組んでいるかは未確認
- [163](done/163-chore-entry-parity-audit-low-findings-and-rejections.md): smbcli の URL のパスは空の要素 (`a//b`) を詰めて受け (`SMBURLParser.parseReadURL` の `omittingEmptySubsequences: true`)、ライブラリの API は断る。名前の規則を 1 つにするときに揃える

## 進捗

- [ ] 5 つの入口の表のテスト
- [ ] 検査を 1 つにする
