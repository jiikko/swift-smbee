# 193 docs: 文書にある cleanupFailed の .file を作るコードが無い

起票日: 2026-12-05
関連: [187](done/187-design-library-has-no-always-on-warn-sink-for-swallowed-failures.md), [done/069](done/069-bug-cleanup-failure-kills-shared-session.md), [195](195-chore-error-handling-audit-low-findings-and-rejections.md)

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

- [ ] `.file` / `.session` を消すか deprecated にするかを決める
- 187 で継続 (2026-12-06): `bestEffortClose` の File の CLOSE の失敗は `cleanup_close_failed` の警告に出るようになった (wire が先に切れていれば出さない)。文書に書くときはこの reason を指す
