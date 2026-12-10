# 170 bug: upload(resume: true) で QUERY_INFO が失敗すると FileId が閉じられない

起票日: 2026-12-05
関連: [done/066](066-leak-cancellable-create-close-pairs-remain.md), [094](../094-ci-resource-lifecycle-regression.md), [174](../174-chore-resource-leaks-audit-low-findings-and-rejections.md)

## 概要

resource-leaks 監査 (2026-12-05。audit skill → forge Minimum+) の発見。3 体が一致し、main が該当の行を読んだ。
`SMBClientSession.upload(path:fileURL:overwrite:resume:onProgress:)` (`Sources/SMBee/SMBClientSession.swift`) の resume の枝は

```swift
do {
    fileId = try await session.create(treeId: treeId, request: .uploadResume(path: path))
    remoteSize = try await session.queryInfo(treeId: treeId, fileId: fileId).size
} catch SMBError.notFound {
    remoteSize = 0
    fileId = try await session.create(treeId: treeId, request: .upload(path: path, overwrite: true))
}
```

の形で、CREATE が成功した後の QUERY_INFO が失敗すると、開いた FileId を閉じる経路が無い。

- QUERY_INFO が `notFound` 以外 (取り消し = `STATUS_CANCELLED`・`accessDenied` などサーバのエラーの status) で throw する → そのまま外へ抜け、`bestEffortClose` に届かない。
  request の timeout は当たらない (`SMBSession.requestDidTimeOut` が session ごと閉じるので、サーバが handle を片付ける)
- QUERY_INFO が `notFound` で throw する → catch の中の 2 回目の CREATE が `fileId` を上書きし、1 つ目を閉じないまま失う。
  **この枝が実際に起きる条件は未確認** (反証レビューの指摘): `SMBErrorMapper` が `.notFound` にするのは `OBJECT_NAME_NOT_FOUND` / `OBJECT_PATH_NOT_FOUND` だけで、
  サーバが handle を失ったときの `FILE_CLOSED` / `INVALID_HANDLE` は `.unsupported` になり上の枝に入る。handle を指定した QUERY_INFO が `notFound` を返すサーバがあるかは分からない

## 影響

- 永続の `SMBClientSession` では、session を閉じるまでサーバに open が 1 つ残る。`SMB2CreateRequest.shareAccess` は指定しなければ `0x0000_0007`
  (READ | WRITE | DELETE) で `.uploadResume` も変えないので、SMBee 自身の resume のやり直しは `sharingViolation` にならない。
  共有を求めない別の client の open は失敗しうる
- ワンショットの API は `withSession` が接続ごと閉じるので、残るのは接続の間だけ
- 実行では再現していない (コードを読んで導いた)

## 対応方針

- CREATE (`.uploadResume`) の直後から `remoteSize` の確定までを do / catch で包み、失敗したら `bestEffortClose` してから rethrow する。
  CREATE 自身の `notFound` (ファイルが無いので新しく作る) と QUERY_INFO の `notFound` (1 つ目を閉じてから作り直す、または失敗にする) を分けて catch する
- 再発防止 (3 体が同じ方向): CREATE から CLOSE までを 1 つの関数 (`withCreatedHandle(treeId:request:) { fileId in … }` の形。throw で `bestEffortClose` して
  rethrow) に寄せ、この修正を最初の利用者にする。done/066 の方針 5 (「lint または構造 test で、CREATE 結果を受け取った scope に cleanup fallback がない直接 CLOSE を検出する」) は
  未実装 (関連の lint は `try? await close(treeId:` の形を見る 1 本だけ)。066 の方針 5 の対象は「cleanup の fallback の無い直接の CLOSE」で、今回の形 (CLOSE がそもそも無い) は
  その対象の外にある。CREATE の呼び出しは、反証レビューの数えで `Sources` に 52 か所: 字面の `session.create(` が 37 (`SMBClientAPI.swift` 12・`SMBClientSession.swift` 23・
  `SMBClientTreeSession.swift` 2。main も `grep` で 37 を確かめた)、`SMBSession+Operations.swift` の中の素の `create(treeId:` が 12、`session.createForMetadata(` が 3。
  反証レビューは 52 か所の後ろの行を読み、今回と同じ形は他に無かったとした。全部を一度に移さず、触った箇所から移し、移し終えたら関数の外からの CREATE を
  SwiftLint の custom rule で止める (`session.create(` だけを見ると残りの 15 か所を見落とす。3 つの形を全部対象にする)。先に `dupscan index -name` で似た helper が無いかを見る
- FileId を素の `[UInt8]` の `var` で持つので、上書きと閉じ忘れを型で止められない。所有権つきの型 (noncopyable) は async の境界の制約があるので、
  上の関数を入れた後に検討する (記録だけ)

## テスト

- unit: fake transport で、CREATE 成功の後の QUERY_INFO に ①エラーの status (`accessDenied`) ②取り消し ③`notFound` を返す 3 本 (③ は起きる条件が未確認でも、コードの枝として固定する)。1 つ目の FileId への CLOSE が
  ちょうど 1 回送られること (③ はその後に CREATE(.upload) が続くこと)。既存のテスト (`SMBClientSessionTests` の resume の 2 本) は成功の経路と
  prefix の不一致しか見ていない
- `bestEffortClose` を外す変異で赤くなること
- 094 (resource lifecycle の回帰の検査) に寄せられるかを見る
- 後始末の wire が変わるので、`make test` の後に `bin/e2e/container-samba.sh` を回す

## 進捗

- [x] QUERY_INFO の失敗で handle を閉じる修正とテスト
- [x] push と verify-agent-push (4233d83 で rc=0。2026-12-05)
- [x] CREATE から CLOSE までを 1 つの関数に寄せ、関数の外の CREATE を lint で止める (対応方針の 2 つ目。2026-12-10。下の「結果 (2026-12-10)」)

## 結果 (2026-12-05)

commit `fix: upload(resume: true) の QUERY_INFO が失敗したら開いた handle を閉じる (issue 170)`・`fix: resume の upload で無いファイルは FILE_CREATE で作る (issue 170)`・
`docs: resume の upload は overwrite を使わず、無いファイルは上書きせずに作ると書く (issue 170)`:
- `SMBClientSession.openForUploadResume(path:)` を切り出した。CREATE (`.uploadResume`) の後の QUERY_INFO が失敗したら、その handle を `bestEffortClose` してから rethrow する
- QUERY_INFO の `notFound` は作り直さず失敗にする (handle が開いているので、ファイルが無いという意味ではない。作り直すと OVERWRITE_IF で切り詰める)
- CREATE (FILE_OPEN) 自身の `notFound` で作り直すときは FILE_CREATE (`.upload(path:overwrite: false)`) にした。修正の前は呼び出し元の `overwrite` に関わらず OVERWRITE_IF で、
  2 つの CREATE の間に別の client が作ったファイルを切り詰めえた。今はぶつかると `SMBError.nameCollision`。public の `upload(path:fileURL:overwrite:resume:onProgress:)` の doc に、
  resume のときは `overwrite` を使わないことと合わせて書いた

テスト (`SMBClientSessionTests`):
- `testClientSessionUploadResumeClosesTheHandleWhenQueryInfoFails`: QUERY_INFO が accessDenied・cancelled・objectNameNotFound のそれぞれで、CREATE → QUERY_INFO → CLOSE (CLOSE の FileId は開いた handle)
- `testClientSessionUploadResumeCreatesAMissingFileWithoutOverwriting`: CREATE が notFound → FILE_CREATE の CREATE → offset 0 の WRITE → FLUSH → CLOSE
変異 (mutate-verify。どれも red): close を外す / QUERY_INFO の notFound で作り直す / FILE_CREATE を OVERWRITE_IF に戻す / CREATE の notFound の枝を消す。

反証レビュー (opus を 2 周):
- 1 周目: リークを再び起こす手順は無かった。採った: P2 (CREATE の notFound の枝をどのテストも通っていない) → テストを足した、P3 (その枝が `overwrite` を無視して OVERWRITE_IF) → FILE_CREATE にした。
  記録だけ: P3 (Task の取り消しを試していない): サーバの STATUS_CANCELLED と Task の取り消しは、どちらも同じ汎用の `catch` に入って CLOSE するので、挙動は分かれない
- 2 周目: 壊せなかった。採った: P3 (public の doc に書いていない) → doc の commit。記録だけ:
  - ファイルは在るのに FILE_OPEN が OBJECT_NAME_NOT_FOUND を返すサーバ設定 (推測。Samba の `hide unreadable` など) では、修正の前は上書きで通り、今は nameCollision で失敗する。既存のファイルを切り詰めない側の変化なので退行と数えない
  - directory の resume (`SMBClient.uploadDirectoryRecursive`) は、stat が notFound なら `overwrite: true` で upload する check-then-act の形のまま。「無い・大きさの違うファイルは上書きして upload する」と文書にある設計で、
    FILE_CREATE にしても大きさの違う既存のファイルの上書きは残るので揃えていない

## 結果 (2026-12-10)

commit `refactor: CREATE から CLOSE までを withOpenedHandle に寄せ、関数の外の CREATE を lint で止める (issue 170)` と、反証レビューを受けた続きの commit:
- 寄せ先は `withOpenedHandle(on:treeId:request:closing:_:)` と、`SMBSession.openForMetadata` の開き方 (directory ならもう一度 directory として開く) で開く
  `withOpenedHandle(on:treeId:metadataOf:closing:_:)` (`SMBSession+Operations.swift`。対応方針の案の名前 `withCreatedHandle` は使っていない)。
  body が throw したら `bestEffortClose` して rethrow、返ったら `closing` で閉じる (`.bestEffort` / CLOSE の失敗を投げる `.reportingFailure`。delete-on-close と makeDirectory が使う)。
  actor の `nonisolated` のメソッドには `isolated` の引数を書けないので、呼び出し元の isolation で body を走らせる free function にした
- 呼び出しは `Sources` に 38 か所 (SMBClientSession・SMBClientTreeSession・SMBClientAPI・SMBSession+Operations。数え方: `grep -rn 'withOpenedHandle(on:' Sources` から定義と中の転送 2 本を除く)。
  `SMBSession.openForStat` は呼び出し元が `stat` だけだったので消し、`stat` を `metadataOf:` の上で書いた
- SwiftLint の custom rule `no_unscoped_smb_create` (error): `create(` / `createOpenedFile(` / `openHandle(` / `openForMetadata(` に `treeId:` が続く形を、`func` の宣言を除いて止める。
  handle を外へ渡す・CLOSE の前に名前の衝突の分岐をまたぐ所は、理由を 1 行書いて `disable:next` (16 か所: `create` の wrapper の本体 2・`openHandle` の本体 1・`withOpenedHandle` の 2・upload の target 3・resume 2・
  copyDirectory の source 1・delete の listing 3・openForMetadata 2)。検出しない形 (`openUploadTarget` のように別の helper を通る CREATE・closure の値・括弧の前の空白) は rule のコメントに書いた
- fixture (`test/swiftlint-custom-rules/Sources/SMBee/CustomRuleFixtures.swift`) に検出する形と検出しない形を足した。`make test-lint-rules`: ok rules=15 expected_hits=51

テスト (`SMBOpenedHandleScopeTests` 7 本): body の throw で CLOSE が 1 回・返り値を返して CLOSE・`.reportingFailure` で CLOSE の失敗を投げる・`.bestEffort` で CLOSE が失敗しても値を返す・
Task が取り消され body が throw しても CLOSE が出る・`.reportingFailure` で body と CLOSE の両方が失敗したら body の error を投げる・CREATE が失敗したら body を呼ばず CLOSE も出ない。

変異 (どれも意図したテストだけが red):
- throw の経路の CLOSE を外す / 返った後の `.bestEffort` の CLOSE を外す / `.reportingFailure` を bestEffort にする
- throw の経路で、取り消されていたら CLOSE を飛ばす (`if !Task.isCancelled`) → 取り消しのテスト。`try? await closeCreatedHandle` の形は既存の lint
  (`no_cancellable_cleanup_close`・`unused_try_optional`) が build で止めた
- throw の経路でも `.reportingFailure` なら CLOSE の失敗を投げる → body の error を保つテスト
- lint の regex から `\s*` を外す / `(?<!func )` を外す / `openForMetadata` を外す → fixture の該当行
- CREATE の失敗のテストは変異を当てていない (CREATE が失敗した後に body に渡せる handle が無く、退行の形を作れない)

検証: Linux の全テスト 1229 本 (失敗 0・skip 32)、keepalive のテスト 10 本 ×3、`make lint` 0 件、macOS の `swift build` (`TOOLCHAIN_DIR` を付けて) 成功。
E2E (Linux + Apple container の Samba): smb302-encrypted-required 54 本 失敗 0、smb311-signing-required 失敗 0、smb422-reparse は CI と同じ `debian:13-slim` の image で
`SMBReparsePointE2ETests` 2 本が通過 (ubuntu の image で回したときの IOCTL の `unsupported` と、CI がこのプロファイルで回さない `SMBeeE2ETests` の「Unknown SMBEE_E2E_PROFILE」は、回し方の違いによる失敗)。

反証レビュー (opus 1 体、観点 3 つ: 挙動の退行・lint とテストの素通り・取り残し):
- 挙動の退行は作れなかった。差として記録: read の CREATE が `do` の中に入り、CREATE の失敗でも `progress.finishProgressNotifications()` が呼ばれる (progress はまだ何も通知していない)。
  SMBClientSession の CLOSE は、呼び出しの時点に取った session に送るようになった (前は CLOSE の時点で `self.session` を読み直し、reconnect の後なら古い FileId を新しい session に送っていた)
- 採った: P2 lint が `openForMetadata` / `openForStat` を通る手組み (openForStat・stat・refuseCopyThatOverwritesTheSource) を見ない → `metadataOf:` を足して寄せ、regex に `openForMetadata` を足した。
  P2 取り消しの経路・`.reportingFailure` で body が throw する経路・CREATE の失敗をテストが見ない → 3 本足した
- 採らなかった: P3 copyDirectory の source と deleteRecursively の listing の disable は移せる → 移すと deleteRecursively の depth 0 の枝で `notADirectory` の catch が子の削除の error まで拾い、
  copyDirectory は CLOSE と `collector.throwIfNeeded()` の順が変わる。今の形は閉じる経路が 1 本で、disable の理由に書いてある
- 採らなかった: P3 字面の回避 (`create (treeId:`・`treeId :`) → 自然には書かれない形で、rule のコメントに「検出しない」と書いた

