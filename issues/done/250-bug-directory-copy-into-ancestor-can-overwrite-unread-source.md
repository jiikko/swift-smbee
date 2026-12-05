# 250 (bug): directory を祖先の directory へ overwrite で copy すると、まだ読んでいない source を上書きする

起票日: 2026-12-06

## 概要

`copyDirectory(fromPath: "a\\b", toPath: "a", overwrite: true)` のように宛先が source の祖先だと、問題が起きる。source の木の中に
「宛先から見た source の相対パス」(この例では `b`) と同じ名前の階層があるときだ。その階層の中身が、source のまだ読んでいないファイルを
OVERWRITE_IF で上書きしてから読む。上書きされた元の中身は、宛先にも source にも残らない (container Samba で再現。下の「実測」)。
CLI からは `smbcli cp -r --replace smb://h/s/a/b smb://h/s/a` で同じ経路に入る。`--verify` でも気づけない (下の「影響」)。
159 の反証レビュー (P2 の参考) で見つけた。159 の修正 (同じファイルへの overwrite の copy を断る) の前からある。

## 詳細

### 今の検査が通す理由

- `SMBPath.validateDirectoryCopyTarget` が断るのは、source が空、宛先が source と同じ、宛先が source の中 (`foldedDestination.starts(with: foldedSource)`)
  の 3 つだけで、宛先が source の祖先の向きは見ない。再帰のたびに呼ばれるが、子の段 (from `a\b\b`, to `a\b`) も祖先の向きなので通る
- 祖先への copy を通すことは unit で固定されている: `SMBPathAndURLTests.testSMBPathAllowsNonRecursiveDirectoryCopyTargets` の
  `XCTAssertNoThrow(try SMBPath.validateDirectoryCopyTarget(fromPath: "a\\sub", toPath: "a"))`。祖先は「再帰にならない宛先」とみなされていた
- `SMBSession.copyDirectory` (`SMBSession+Operations.swift`) は宛先の mkdir が `nameCollision` を返すと、`overwrite` のときだけ既存の directory を使い回す
  (`catch SMBError.nameCollision where overwrite` が `skipExisting` より先)。`overwrite: false` は root の mkdir の `nameCollision` で止まり、
  `skipExisting` なら root ごと skip するので何も書かない。共有の root (`toPath: ""`) が祖先のとき、Samba が `nameCollision` を返してこの枝に入るかは未確認
- 159 で足した `SMBPath.validateFileCopyTarget` は 1 回の copy の `fromPath` と `toPath` だけを比べるので、別の source ファイルへの上書きは見ない
- `copyFile` は source を `.read` (共有アクセス R|W|D) で開き、宛先を OVERWRITE_IF で CREATE する。上書きされる source のファイルはそのとき誰も開いていないので、切り詰めは通る

### 実測 (2026-12-06、container Samba の smb302-encrypted-required、一時の測定テストで。テストは残していない)

木: `R\b\a.txt` (`outer-a.txt`)・`R\b\z.txt` (`outer-z.txt`)・`R\b\b\a.txt` (`inner-a.txt`)・`R\b\b\z.txt` (`inner-z.txt`)。directory `b` をファイルより先に作った。

- `R\b` の列挙の順: `["b", "a.txt", "z.txt"]` (作った順)
- `copyDirectory(fromPath: "R\\b", toPath: "R", overwrite: true)` はエラー無しで終わった。`onAction` の順は copy `R\b\a.txt` → `R\b\z.txt` → `R\a.txt` → `R\z.txt`
  (最初の 2 つは `R\b\b\*` を source の `R\b\*` へ書いたもの)
- 終わった後の中身は `R\a.txt`・`R\z.txt`・`R\b\a.txt`・`R\b\z.txt`・`R\b\b\a.txt`・`R\b\b\z.txt` の 6 つとも `inner-*`。`outer-a.txt` と `outer-z.txt` はどこにも残らない

### 起きる条件

宛先から見た source の相対パスを `r` とすると、source の中に `r` で始まる階層があるときに起きる (要素ごとの比較で、大文字小文字の扱いはサーバに依る)。
失うかは列挙の順に依る。上の 2 階層の形では、`R\b` の列挙が子の `b` をファイルより先に返したときに失う。階層を深くすると、どこかの階層で `b` が先に返れば失う。
失わない順でも source の木は書き換わる (source の `R\b\x` が `R\b\b\x` の中身になり、source に無い名前は source の中に新しいファイルとして作られる)。
重なっている以上これは避けられないので、影響として書いておく。

`SMBClient.queryDirectory` は 1 ページを受け取り、エントリごとに `onEntry` を await してから次の QUERY_DIRECTORY を送る。
書き込みは列挙の途中に入るので、同じページに並んでいても中身を読んだことにはならない。列挙中に書き足したファイルが後のページに現れるか (二重に copy されるか) は未確認。

### 影響

- 公開の入口は 6 か所: `SMBee.copyDirectory` 3 つ・`SMBClientAPI.copyDirectory` 2 つ・`SMBClientSession.copyDirectory` 1 つ。CLI は `Copy.run` (`smbcli cp -r --replace`) が `SMBee.copyDirectory` を呼ぶ
- `smbcli cp -r --verify` (`verifyRecursiveCopies`) は copy の後に source と宛先を読み比べる。失った後は両方に同じ `inner-*` が入っているので、size も hash も一致して緑になる

## 対応方針 (案。選ぶのはユーザー)

**ユーザー決定 (2026-12-06): 案 F** (祖先への copy でも、source の中に同じ名前の入れ子があるときだけ断る)。

- A: 宛先が source の祖先なら断る (`validateDirectoryCopyTarget` を両向きにする)。
  失うもの: 親への「平らにする」copy (`a\b` の中身を `a` へ出す) が使えなくなり、上の unit の前提を覆してテストを書き換える。
  エラーの文言 (`destination is inside source directory`) は祖先の向きでは事実と違うので、別の文言にする。
  断るのを `overwrite: true` のときだけにするか、常にするかも決める。常に断ると次の 2 つが変わる。
  `overwrite: false, skipExisting: true` は今は root を skip して成功を返すが、エラーになる。
  `overwrite: false` だけのときは、エラーの種類が `nameCollision` から `invalidRecursion` に変わり、CLI の出力の分類も変わりうる (`SMBCLIOutput.swift` が `nameCollision` を分類している。未確認)
- F: 祖先への copy でも、source の中に `r` があるときだけ断る。宛先 `d\X` が source と重なるのは X が `r` で始まるときだけなので、始める前に `source\r` を 1 回 stat すれば足りる。
  普通の平らにする copy (同じ名前の入れ子が無い) はそのまま使える。残る穴は、copy の途中で別のクライアントが `source\r` を作る競合だけ
- C: 断らずに順序で直す。各 directory を列挙し終えてから処理し、`r` の鎖の次の要素にあたる子 (`r` = `b` なら子の `b`) を最後に処理する。
  上書きは必ず読んだ後になるが、source の木が書き換わるのは残る (上の「起きる条件」)。単に「ファイルを先、directory を後」にするだけでは足りない
  (root で `b` が `x` より先に返ると、`a\b\b\x\f` が `a\b\x\f` を読む前に上書きする)
- どの案でも、6 か所の公開の doc に、断る条件か、祖先への copy で source が書き換わることを書く

## 受け入れ条件

- [x] container Samba で再現し、どのファイルの中身が失われるかを実測して本文に書く (上の「実測」)
- [ ] 選んだ案で直し、unit (要求を出す前に断る、または上書きが起きない) と E2E (source の中身が残る) で固定する。E2E は列挙の順に頼らない形にする
  (directory `b` をファイルより先に作り、列挙の順を assert してから copy する。順が違えば XCTFail にする)
- [ ] 直した検査を外して、足したテストが落ちることを確かめる

## 反証レビュー (2026-12-06、opus 1 体)

- 採った: 公開の入口の数 (5 → 6)、祖先を通すと固定した既存の unit、案 F と案 C、CLI の入口と `--verify` で気づけないこと、
  失わない順でも source が書き換わること、再現が列挙の順に依ること、`queryDirectory` の callback の単位、共有の root の未確認、案 A で常に断るときに変わる挙動
- 反証できなかった (issue の核): 検査が祖先の向きを見ないこと、`nameCollision` の枝の扱い、`validateFileCopyTarget` の範囲、上書きした中身が失われること、159 より前からあること

## 関連ファイル

- `Sources/SMBee/SMBPath.swift` — `validateDirectoryCopyTarget` / `validateFileCopyTarget`
- `Sources/SMBee/SMBSession+Operations.swift` — `copyDirectory` / `copyFile`
- `Sources/SMBee/SMBClient.swift` — `queryDirectory`
- `Sources/smbcli/SMBCLI.swift` — `Copy.run` / `verifyRecursiveCopies`
- `Tests/SMBeeTests/SMBPathAndURLTests.swift` — `testSMBPathAllowsNonRecursiveDirectoryCopyTargets`
- issue 159 (同じファイルへの overwrite の copy)

## 進捗

- [x] 起票 (159 の反証レビューから切り出し)
- [x] container Samba での再現
- [x] 案 F で直す (fix(session): 祖先への directory の copy で、source が自分の名前を含むなら断る (issue 250))
  - `SMBPath.ancestorCopyOverlapPath` が宛先が source の祖先のときに `source\r` を返し、`SMBSession.refuseCopyThatOverwritesTheSource` が root の呼び出しで `overwrite` のときだけ
    `createForMetadata` で在るかを 1 回確かめる。在れば何も書かずに `SMBError.invalidRecursion` で断る。`overwrite: false` は宛先の mkdir の名前の衝突で止まるので確かめない
    (エラーの種類は今のまま `nameCollision`)。dry run も `overwrite` なら同じく断る
  - root だけで足りる理由: source の中に書く宛先は全部 `r` で始まるので、`source\r` が無ければ子の段でも重ならない。copy の途中で別のクライアントが `source\r` を作る競合は残る
  - 大文字小文字の扱いはサーバの CREATE に任せる (Samba が `B` を `b` と同じに開くなら断る)
  - 6 か所の公開の入口の DocC に断る条件を書いた
- [x] テスト: unit (`SMBPathAndURLTests.testAncestorCopyOverlapPathIsTheSourceJoinedWithItsRelativePath`・`SMBSessionCopyTests` の 3 本)、
  E2E (`testCopyIntoAnAncestorIsRefusedWhenTheSourceContainsItsOwnNameAndKeepsTheSource`。断った後に 4 つの中身が残り、入れ子を消すと平らにする copy が通る。required_test に追加)。
  Linux container で unit 34 件と、container Samba (smb302-encrypted-required) の `SMBeeE2ETests.testCopy*` が通った (2026-12-06)
- [x] 検査を外す変異で red を確かめた (`mutate-verify-list`): copyDirectory から `refuseCopyThatOverwritesTheSource` の呼び出しを消す → `SMBSessionCopyTests.testSessionCopyDirectoryIntoAnAncestorIsRefusedBeforeWriting…` が赤。`ancestorCopyOverlapPath` が常に nil を返す → `SMBPathAndURLTests.testAncestorCopyOverlapPath…` が赤
- [x] push と verify-agent-push: verify-agent-push 43c2af9 rc=0 (Test・E2E・Performance 成功。ca9e4a3 の analyzer の失敗は 43c2af9 で直した)
