# 193 docs: 文書にある cleanupFailed の .file を作るコードが無い

起票日: 2026-12-05
関連: [187](187-design-library-has-no-always-on-warn-sink-for-swallowed-failures.md), [done/069](069-bug-cleanup-failure-kills-shared-session.md), [195](../195-chore-error-handling-audit-low-findings-and-rejections.md)

## 概要

`SMBCleanupFailureResource` (`Sources/SMBee/SMBError.swift`) には `.file(treeId:fileId:)`・`.tree(treeId:)`・`.session` の 3 つがあり、
`SMBee.docc/ErrorsAndCancellation.md` は「`SMBError.cleanupFailed(resource:underlying:)` reports a failed File or Tree cleanup」と書く。`docs/api-stability.md` の Error contract も同じ error を挙げる。

`SMBError.cleanupFailed` を投げる箇所は `SMBClientSession.swift` の 3 か所だけで、どれも `.tree` (`grep -rn 'cleanupFailed' Sources`。b48b265)。
`.file` と `.session` を作るコードは無い。File の CLOSE の失敗は、`bestEffortClose` の経路では捨てられ (187)、`closeCreatedHandle` の経路 (delete・mkdir など) では元の error のまま投げられる。

## 発火条件

- 文書を読んだ利用者が、handle の CLOSE の失敗を `cleanupFailed(.file)` で受け取れると考えて分岐を書いても、その分岐には来ない。`bestEffortClose` の経路では、handle が閉じられなかったことを知る手段が無い

## 対応方針

- **文書を実装に合わせる** [推奨]: File の CLOSE は best-effort で、失敗は error にせず warn に出す (187)、と書く。`.file` と `.session` は deprecated にするか、0.x のうちに消す
  (`docs/api-stability.md` の方針に従う)。`docs/api-stability.md` の Error contract も同じ変更で直す
- 採らない案: CLOSE の失敗を `cleanupFailed(.file)` として投げる。91 か所の `bestEffortClose` の意味 (本体の結果を後片付けの失敗で置き換えない) を変える。
  done/069 が決めたのは「後片付けの失敗で transport を閉じて共有の session を巻き添えにしない」ことで、error を返すかどうかは決めていない (外す理由にはならない)

## テスト

- 文書の例と公開の API を見るテスト (`SMBeeDocumentationExamplesTests`・`SMBeePublicAPITests`) の形で、文書が挙げる resource と投げる箇所の対応を固定できるかを見る
- 文書と deprecated の印だけなら production の wire は変わらない。`make test` と `make lint-analyze`

## 進捗

- [x] 決めたこと (ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。2026-12-11):
  - 起票の後に 209 (2026-12-09) が `withFileLock` の UNLOCK の失敗で `cleanupFailed(.file)` を投げるようにした (`SMBClient.swift` の `unlockAfterLockedBody`)。そのため `.file` は残す。
    今投げる所は `.tree` が `withTree` (`SMBOperationCloseOutcome.cleanupError`。TREE_DISCONNECT の失敗・送らなかった・待たなかった)、`.file` が `withFileLock`。どちらも body が戻った後だけ
  - `.session` は作るコードが無いので deprecated にした (`SMBError.swift`)。消すのは 1.0 まで。`SMBCleanupFailureResource` は Error contract にあり
    (130 で消した `parseProbeURL` と違って「Not currently guaranteed」に無い)、利用者の網羅した switch が `.session` を書いていると、消すとコンパイルが通らなくなる。deprecated なら警告で済む。`docs/api-stability.md` の Deprecated names に置き換え先の無い行として足した
  - 文書 (`ErrorsAndCancellation.md`・`docs/api-stability.md` の Error contract) を、投げる 2 つの所と、ファイルハンドルの CLOSE の失敗は投げないこと (`makeDirectory`・`delete`・再帰の delete の reparse point の削除は CLOSE の error そのもの、他は best effort で `cleanup_close_failed` の警告。wire が先に切れていたときと取り消し・接続断では出ない) に直した
  - 検査: macOS の `swift build`・`make lint` rc=0、Linux の全体のテスト 1298 本 失敗 0 (deprecated の警告は build のログに 0 件)。`make lint-analyze` はこの Mac で回せない (CI の job で見る)
  - 反証レビュー (opus) の指摘: 文書の案が事実と違った (`.tree` は TREE_DISCONNECT の失敗以外でも投げる・`cleanup_close_failed` は常には出ない・`closeCreatedHandle` の経路を「…」で済ませていた) → 直した。Deprecated names の表の説明が改名だけを語っていた → 置き換え先の無い名前の 1 文を足した。本文の「`SMBClientSession.swift` の 3 か所」は起票時の記録として残す
  - テストで文書と投げる所の対応を固定する案 (本文の「テスト」節) は採らなかった: 文書の英文を照合する検査は文言の揺れで壊れ、投げる所の振る舞いは既存のテスト (`SMBWarningTests` の `.file`、`SMBClientCloseReconnectRaceTests` の `.tree`) が持つ
- 187 で継続 (2026-12-06): `bestEffortClose` の File の CLOSE の失敗は `cleanup_close_failed` の警告に出るようになった (wire が先に切れていれば出さない)。文書に書くときはこの reason を指す
