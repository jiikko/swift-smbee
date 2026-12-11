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

- [x] 5 つの入口の表のテスト (`SMBPathAndURLTests.testEveryNameEntryRefusesTheSameBadComponents`。各行がその入口の文言で断ったことまで見る)
- [x] 検査を 1 つにする (2026-12-11、commit「refactor: SMB の名前の 1 要素の検査を SMBPath.componentProblem に寄せる (issue 144)」)
  - `SMBPath.componentProblem` が空・`.` / `..`・区切り・NUL を判定し、`SMBShareName.init`・`SMBPath.normalize`・`validateDirectoryEntryName`・
    URL の `decodeSMBURLPathComponent` がこれを呼ぶ。文言は入口ごとに今までのものを保った (テストが見ている)
  - 挙動が変わったもの (docs/api-stability.md の Breaking changes に 1 行): NUL を全部の入口で断る (MS-FSCC 2.1.5.2)。
    `parseReadURL` は前後の `/` は今までどおり落とし、中の空の要素 (`a//b`) は断る (163 の記録の食い違いを解消)。
    `directoryEntry(matching:)` は `SMBPath.normalize` を通し、`stat` と同じく空の要素と NUL を断る
  - 変異 (Linux で red を確認): URL の分割を `omittingEmptySubsequences: true` に戻す → 2 本 / `componentProblem` の NUL の判定を消す → 5 本 /
    `directoryEntry(matching:)` を元の split に戻す → 2 本 / URL の NUL の検査だけを外す → 2 本。Linux の全体は 1234 本・0 failures
  - 反証レビュー (opus 1 体、2026-12-11): P1・P2 なし。`normalize` の `.separator` の `preconditionFailure` は届かない
    (`split(kind: .smb)` と `contains(kind: .smb)` が同じ scalar で切る)。前と同じ結果になることを確かめた入力: `smb://host/share`・`/share/`・`//share`・
    `%2F` / `%5C`・query と fragment・`directoryEntry` の `""`・`"/"`・`"docs/"`・先頭の `\`。親を `\` で連ねる変更は wire に出る名前を変えない
    (CREATE の encode が `normalize` を通す)。P3 の 2 件 (URL の NUL の行が後段の `normalize` でも断られて緑のまま / 理由を見ない assert) はテストを直した
- [x] 列挙の API が返す名前の検査 (上の「記録の監査から移したもの」の 169 の記録 4)。2026-12-11 決定 (ユーザー許可 (2026-12-06) により opus の反証レビューの上で推奨を採った):
  **名前は検査せずに返し、`SMBDirectoryEntry.name` の DocC に「サーバが送った名前のまま。空・`/`・`\`・NUL を含みうる (`.` と `..` は除く)・重なりうる。ローカルのパスに使う前に検査する」と書く**。新しい公開 API は足さない。
  - 根拠 (レビューが確かめた): ライブラリが列挙の名前でローカルのパスを組むのは再帰の download だけで、直前に `SMBPath.validateDirectoryEntryName` を通す。smbcli も `validateRemoteEntryName`・`verifiedRelativePath` で検査する。
    `SMBDirectoryEntry` は `public var name` と public の init を持つので、decode の段で検査しても利用者の受け取る名前が検査済みとは保証できない。
  - 採らなかった案: (a) decode の段で検査して落とす・断る (落とすと再帰の操作が今の「悪い名前で止まる」から「黙って飛ばす」に変わる。正規の名前を断らないかの実測も要る) /
    (c) 検査の関数を public にする (公開面が増え、利用者が自分で書ける検査)
  - レビューの P3 (DocC に書いた): 長さ 0 の名前は decode を通る。`decodeUTF16LE` は奇数のバイト数の最後の 1 バイトを捨て、対の無い surrogate を U+FFFD にするので、別の名前が同じ文字列になりうる
