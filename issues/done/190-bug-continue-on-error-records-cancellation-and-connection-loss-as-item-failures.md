# 190 bug: continueOnError の再帰操作が、取り消しと接続の断を項目ごとの失敗として記録して続ける

起票日: 2026-12-05
関連: [126](../126-perf-library-recursive-transfer-reconnects-per-file.md), [139](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [125](../125-refactor-operation-bodies-copied-across-three-entry-layers.md), [195](../195-chore-error-handling-audit-low-findings-and-rejections.md)

## 概要

再帰の操作 (`copyDirectory`・`deleteRecursively`・`downloadDirectoryRecursive`・`uploadDirectoryRecursive`) の項目ごとの catch は次の形で、error の種類を見ない
(`grep -rn 'guard continueOnError' Sources` で 9 か所。`SMBSession+Operations.swift` と `SMBClientAPI.swift`)。

```swift
} catch {
    guard continueOnError else { throw error }
    collector.record(path: sourceChild, error: error)
}
```

`continueOnError: true` のとき、`CancellationError`・接続の断・時間切れも「その項目の失敗」として記録され、次の項目へ進む。その後どう終わるかは入口で分かれる (発火条件)。

記録の型にも同じ形がある: `SMBRecursiveFailure.init(path:error:)` (`SMBRecursiveOperation.swift`) は `self.error = error as? SMBError` で、transport の error (`SMBTransportError`) と
`CancellationError` は `nil` になり、`message` の文字列だけが残る (DocC は「non-SMB failures retain nil」と書いており、今の形は文書どおり)。

## 発火条件

反証レビュー (2026-12-05) で、入口ごとに分かれると分かった。

- **one-shot の `downloadDirectoryRecursive` / `uploadDirectoryRecursive`** (`SMBClientAPI.swift`): entry を先に配列で持ち、最後の項目の後に取り消しを確かめずに `failures.throwIfNeeded()` へ進む。
  `continueOnError: true` で最後の項目の途中に取り消すと、`CancellationError` ではなく `recursiveOperationIncomplete` (記録つき) で終わる。接続の断は項目ごとに新しい接続を張るので (126)、
  一時的な断は進行中の 1 項目の失敗として記録され、`withSession` が `SMBError.connectionLost` に包むので `error` は nil にならない
- **session の `copyDirectory` / `deleteRecursively`** (`SMBSession+Operations.swift`): 取り消しが項目の失敗として記録されても、次のページを取りに行く `queryDirectoryPage` の頭の
  `Task.checkCancellation()` が `CancellationError` を投げるので、多くの場合は正しく終わる。例外は `deleteRecursively` の root 自身を消す最後の CREATE で取り消したとき。
  接続の断は、今のページの残りの項目が 1 つずつ記録された後、次のページの取得で transport の error が上がる。記録の `error` は nil (`SMBTransportError`)
- どちらの入口でも、取り消し・接続の断が「項目の失敗」の記録に混ざる (最後は正しい error で終わる場合でも、`onAction` や記録を読む側には項目の失敗に見える)
- 実行では再現していない (コードを読んで導いた)

## 対応方針

- **記録する前に分類する**: `CancellationError` と、session がもう使えない error (接続の断・操作全体の期限切れ) は記録せずに投げ直す。記録するのは、その項目に対するサーバの status の error と、
  **項目ごとの期限 (`perFileTimeout`) の時間切れ**。`perFileTimeout` は `SMBOperationDeadline.run` が項目ごとに `SMBTransportError.timedOut` を投げる仕様で、記録して次へ進むのが意図。
  session を閉じる request の時間切れと同じ型なので、**型だけでは分けられない**。どの期限の時間切れかを、投げる側で分かる形にする必要がある (139 の分類と合わせて決める)。
  判定は 139 で 1 つにする分類の関数を使い、9 か所に条件を写さない (catch を 1 つの関数に寄せる)
- 接続の断のときに「止める」か「再接続して続ける」かは 126 と一緒に決める
- `SMBRecursiveFailure.error` は、`underlying: any Error` を持たせるか、分類の enum (接続の断 / サーバの error / その他) に置き換えるかを決める。公開の型なので `docs/api-stability.md` の判断が要る
  (投げ直す側だけ直しても、項目の途中の `timedOut` などは nil のまま残る)

## テスト

- one-shot の download / upload で、最後の項目の途中に取り消し、`CancellationError` で終わること (今は `recursiveOperationIncomplete`)。`deleteRecursively` は root を消す CREATE で取り消す。
  session の copy / delete の「最後の子 directory で取り消す」形は今でも緑なので、赤を見る入力にならない
- 取り消し・接続の断が項目の失敗の記録に入らないこと、`perFileTimeout` の時間切れは記録されて続くこと。分類を外す変異で赤
- 既存のテスト (`SMBDirectoryTransferTests` など) は status の失敗だけを固定していて、取り消しと接続の断は固定していない
- wire は変わらないので `make test`

## 進捗

- [x] 139 の分類 (`SMBFailureKind`) は入っていたので、それを使って catch を寄せた (2026-12-11)。commit「fix(recursive): continueOnError でも、取り消しと接続・share の断は項目の失敗にせず投げる (issue 190)」
  - 項目ごとの catch は 10 か所 (`SMBSession+Operations.swift` 6・`SMBClientAPI.swift` 4。起票時の 9 から 1 つ増えていた) で、どれも
    `SMBRecursiveFailureCollector.recordItemFailure(_:path:continueOnError:)` を通す。投げ直すのは `SMBFailureKind` の
    `.cancellation`・`.transportClosed`・`.transportTimedOut`・`.invalidAddress`・`.connectFailed`・`.connectionLost`・`.shareUnavailable`・`.treeUnavailable`
    (`endsTheOperation`。下の反証レビューの後、session の入口だけ。one-shot は取り消しだけ)。記録するのは status の error・`SMBCodecError`・`.cleanupFailed` など
  - 項目の期限: `perFileTimeout` を包む `SMBOperationDeadline.run` を `runRecursiveItem` に替えた。自分の timer が鳴ったとき、または項目の期限が
    いちばん早い期限で、それを過ぎた後の `.timedOut` を内部の `SMBRecursiveItemTimedOut` にし、`recordItemFailure` が `SMBTransportError.timedOut` に戻して
    記録する (`continueOnError: false` でも `.timedOut` で投げる。利用者には内部の型が出ず、`message` も前と同じ)。request の時間切れと
    `operationTimeout` は `.timedOut` のまま投げ直す
  - docs: api-stability の Breaking changes に行を足し、ErrorsAndCancellation.md と smbcli-exit-codes.md の注記を直した (反証レビューの後に直し直した)
  - テスト `SMBRecursiveItemFailureTests` (6 本): 記録する error・投げ直す error の表、項目の期限の時間切れの記録と `.timedOut` への戻し、
    `runRecursiveItem` の 2 つの時間切れの区別、one-shot の download で最後のファイルの接続が切れると記録せずに投げること。
    変異: 分類を外す → 表と download のテストが赤 / download のファイルの catch だけ前の形に戻す → download のテストが赤 / timer の印を外す → 期限のテストが赤
- [x] 反証レビュー (2026-12-11、opus) を受けて分類を入口で分けた。commit「fix(recursive): one-shot の再帰の接続の断は 126 の判断まで記録のままにする (issue 190)」
  - P2 (対応): one-shot の download / upload はファイルごとに接続し直す (126) ので、接続の断で全体を止めるのは 126 の「止める / 再接続して続ける」(ユーザーの判断・未決) を
    先に決めることになっていた。判断 (2026-12-06) が投げ直すのは「session がもう使えない error」で、one-shot では次の項目はその session を使わない。
    `recordItemFailure(_:path:continueOnError:connection:)` に `.sharedSession` / `.perItem` を渡し、`.perItem` は取り消しだけを投げ直す。接続の断・接続の失敗・
    share の断は今どおりファイルの記録になり、smbcli の `get -r` / `put -r` は今どおり 1 で終わる (docs/smbcli-exit-codes.md も元の注記に戻した)
  - P3 (対応): 時計の枝 (`itemDeadlineBinds && now() >= itemDeadline`) にテストが無かった → `testATimedOutAfterTheItemDeadlinePassedIsAPerItemTimeout`。download のテストが
    どのファイルで失敗したかを見ていなかった → 記録の path と `ok.txt` の中身を確かめる形にした。session の copy で share の断が次のファイルを試さずに止まるテストを足した。
    ErrorsAndCancellation.md の「status の error だけを記録」は言い過ぎだった (`SMBCodecError`・ローカルのファイルの error も記録する) ので直した
  - P3 (記録): one-shot で途中でパスワードが変わる・アカウントがロックされると、残りのファイルごとに SESSION_SETUP の失敗が 1 回ずつ増え、ロックアウトの方針に当たりうる。
    前から同じで、126 の判断と一緒に扱う
  - P3 (記録): transfer の window が項目の期限で `.timedOut` を投げ、one-shot の `withSession` がそれを接続の断として `connectionLost` に包んで先に届くと、項目の期限の
    時間切れが `connectionLost` として記録される (one-shot では止まらないので、記録の種類が変わるだけ)。timer が先に鳴るのが普通で、実測はしていない
  - 崩せなかったもの: `SMBRecursiveItemTimedOut` が利用者へ出る経路 (呼び出し 3 か所とも直後の catch が `recordItemFailure` を通す)、request の時間切れの誤認、
    外側の期限が早い場合、入れ子での分類のし直し、項目の途中の取り消し、投げ直した種類の exit code
  - 変異 (Linux で red): session で share の断を記録する / per-item で接続の断を止める / 時計の枝を外す / timer の印を外す
- [x] 直した差分の 2 周目の反証レビュー (2026-12-11、opus): P1・P2 なし。P3 2 件を記録 (どちらも 6e2df20 より前と同じ挙動):
  - one-shot の最後のファイルの READ / WRITE の途中で取り消し、それが transport の close として上がると、`withSession` が `connectionLost` に包み、`.perItem` が記録して
    `recursiveOperationIncomplete` で終わりうる (下の未着手のテストの形。transport が取り消しをどう返すかは確かめていない。smbcli は Ctrl-C で 130)
  - `operationTimeout` の期限で READ / WRITE が外の timer より先に `.timedOut` を投げると、`.perItem` はそれを 1 ファイルの記録にする。外の timer が鳴って止まるので
    `operationTimeout` を越えて走ることは無く、残りが先に終わる狭い窓で `.timedOut` の代わりに `recursiveOperationIncomplete` になるだけ
  - 崩せなかったもの: 10 か所の catch の接続の種類 (one-shot の子の一覧・mkdir・ファイルはどれも自分の接続、`SMBClient.copyDirectory` と再帰の delete は 1 つの `withSession` なので
    `.sharedSession`)、`SMBRecursiveItemTimedOut` の変換、docs と exit code、session の copy のテストの CREATE の数の区別、時計のテストが `runRecursiveItem` の `now` を動かすこと
- [x] wire の通しのテスト 2 本を足した (2026-12-11)。commit「test(recursive): 最後のファイルで取り消す・項目の期限が切れる再帰を wire で通す (issue 190)」
  - `testCancellingTheLastFileOfADownloadDirectoryEndsItWithCancellation`: one-shot の `downloadDirectory` (`continueOnError: true`) で、最後のファイルの CREATE に
    応答せず、その間に取り消す → `CancellationError` で終わり、CANCEL が wire に出る。変異: download のファイルの catch を前の形
    (`guard continueOnError else { throw error }; record`) に戻す → `recursiveOperationIncomplete` で赤
  - 取り消す点を READ でなく CREATE にした理由: 取り消された read の転送は CANCEL を送らず、送った READ の応答を `cleanupTimeout` (指定しなければ 5 秒) まで
    待つ (`stopReadTransfer` → drain の timer)。応答しない READ では、テストの hang guard (3 秒) より長く待つ。本物のサーバは READ に答えるので、この待ちは
    不具合とは扱っていない。2 周目のレビューの P3 (READ の途中の取り消しが transport の close として上がる) は、このテストでは確かめていない
  - `testCopyDirectoryRecordsAFileThatRanOutOfThePerFileTimeoutAndGoesOn`: one-shot の `copyDirectory` (1 つの session、`.sharedSession`) で、1 つ目のファイルの
    CREATE に応答せず、項目の timer (`SMBOperationDeadline.sleeperForTesting`) を鳴らす → `timedOut` で記録し、2 つ目のファイル (accessDenied) へ進み、
    `recursiveOperationIncomplete` に 2 件。変異: `runRecursiveItem` の変換を外す → 赤 / session の copy で `runRecursiveItem` を素の `run` に戻す → このテストだけが赤
  - テストの道具: `SMBValidateNegotiateScriptTransport` に `answersCancelOfUnansweredRequests` を足した (応答しない要求に CANCEL が来たら、サーバと同じく
    STATUS_CANCELLED を返す)。無いと、取り消した CREATE の応答を待って止まる
- [x] `SMBRecursiveFailure.error` (対応方針の 3 つ目): ユーザー許可 (2026-12-06) によりレビューの上で推奨を採った (2026-12-11)。
  commit「feat(recursive): SMBRecursiveFailure に元の error を underlying として残す (issue 190)」
  - `error: SMBError?` と `message` はそのまま。`public let underlying: (any Error)?` を足した (`init(path:error:)` が入れ、`init(path:message:)` は nil)。
    `==` は手で書き、今までどおり `path`・`message`・`error` だけを比べる (`any Error` は比べられない)
  - smbcli の `recursiveOperationIncomplete` の行は、`SMBTransportError`・`SMBCodecError` の項目に、その error の説明文を出す (前は `timedOut` のような case の写し)。
    ローカルのファイルの error などは今どおり `message` を出す (Foundation の error の説明文は Darwin と Linux で変わりうる)。exit code と JSON の category は変わらない
  - 採らなかった案 (反証レビューで比べた): 種類ごとの欄 (`transportError` など。codec・ローカルの error に種類ごとの欄が要る)、公開の分類の enum (package の
    `SMBFailureKind` を公開の約束にする。重い)、何もしない (191 の後、one-shot のファイルごとの `connectFailed` が case の写しで出る)
  - 反証レビュー (opus、1 周): P1 なし。P2 3 件を条件として入れた: `==` が `underlying` を比べないことを doc とテストで固定、`==` の欄を固定するテスト、
    smbcli の行のテスト (transport・codec・ローカル)。P3: `underlying` の名前は `SMBError.cleanupFailed(underlying: String)` と型が違う (`SMBCLIFileFailure.underlying` とは同じ型)。
    `message` は 222 の決定どおり変えない
  - テスト: `testRecursiveFailureKeepsTheUnderlyingErrorOutsideEquality`・`testRecursiveFailureLinesUseTheSentenceOfSMBeeErrors`。変異: `==` から message を外す → 赤 /
    smbcli を前の行の出し方に戻す → 赤 / `underlying` を入れない → 2 本とも赤
  - docs: api-stability の Breaking changes、ErrorsAndCancellation.md

## 判断 (2026-12-06)

ユーザー許可 (2026-12-06) により、opus の反証レビューの上で推奨を採った。

- 対応方針のとおり、記録する前に分類し、`CancellationError` と session がもう使えない error は投げ直す。レビューが挙げた次を条件にする
  - 項目の期限の時間切れを「投げる側で分かる値」にするなら、`continueOnError: false` の `guard continueOnError else { throw error }` から内部の値がそのまま利用者へ出る。`docs/api-stability.md` は時間切れを `SMBTransportError.timedOut` と約束しているので、投げ直す前に戻す。記録するときも `message` が内部の型名 (`String(describing:)`) にならないようにする (smbcli は `message` を表示する)
  - 191 の後は one-shot の接続の失敗が `connectionLost` (`SMBError`) から素の `SMBTransportError` に変わり、`SMBRecursiveFailure.init(path:error:)` の `error as? SMBError` で `error` が nil になる。191 と一緒に入れるなら、`SMBRecursiveFailure.error` の扱い (対応方針の 3 つ目) を先に決める
- 投げ直しで記録が消える点は今と同じ (次のページの取得で `throwIfNeeded` を通らずに抜ける) ので、悪化ではない
- 139 で継続 (2026-12-06): `--continue-on-error` の recursive 転送の接続断を 5 にするかは 139 で決めず、docs/smbcli-exit-codes.md に注記した (今は 1)

- 191 で継続 (2026-12-06): one-shot の再帰 (download / upload の項目ごと) の接続の失敗は `SMBTransportError.connectFailed` になり (`SMBError` ではない)、
  `SMBRecursiveFailure` の記録の `error` が nil になる。191 では `SMBRecursiveFailure` に欄を足さず、ここ (対応方針の 3 つ目) で扱う
