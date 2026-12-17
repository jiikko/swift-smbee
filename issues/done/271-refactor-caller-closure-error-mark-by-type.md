# 271 (refactor): 利用者の closure の error に付ける印を、型で強制する

起票日: 2026-12-17

## 概要

利用者が渡した closure (callback・credential provider) が投げた error を、接続断と取り違えて再試行・再接続する不具合を 3 回直した
(262・265・267)。今は、包む (`SMBCallerCallbackError`) のも解くのも呼び出し元が手で書いているので、包み忘れ・解き忘れは compile も lint も止めない。
型で止める形に寄せる。

## 詳細

- 包む側の書き方が 2 通りある
  - 値を 1 つ受ける callback (`onEntry`・`onChange`・`onChunk`) は、公開の入口で `SMBCallerCallbackError.marking` を付ける
  - credential provider は `SMBClientSession.performReconnect` が手で `do` / `catch` を書いて包む (`CancellationError` だけは包まない)
- 内部の関数 (`SMBClient` と `SMBClientSession` の list / watch / stream) は、印の付いていない closure の型の引数で受け取る。新しい公開の入口が `marking` を付け忘れても通る
- `onChunk` の印の有無は Bool の引数 `onChunkIsUserCallback` で決まる (`SMBClientAPI.swift`・`SMBClient.swift`・`SMBClientSession.swift`・`SMBSession+Operations.swift`)。省略すると true (印を付ける) になる。
  照合のために false を渡す呼び出し (`SMBClientAPI.swift` の 3 か所・`SMBClientSession.swift` の 2 か所) が正しいかは、型が何も保証しない。
  この Bool は `SMBClient.streamRead` で、`invokeAsyncUserCallback` (session の executor で走らせ、ログに label を付ける) を通すかも決めている
- 印を付けずに利用者の closure を渡す入口が、理由つきである。どちらも失敗を分類する catch の外で呼ぶので、包むと解く所が無く、内部の型が利用者に届く
  - `SMBClientSession.withDirectoryStream` と `SMBClientTreeSession.withDirectoryStream` の `onEntry` (理由は done/265)
  - watch の再接続の後に送る合成の `.overflow` (生の `onChange` を catch の外で呼ぶ。done/262・done/265 で包まないと決めた)
- 解く catch は 5 か所あり、全部手で書いている
  - 印があれば中身をそのまま throw する形: `SMBClientAPI` の `withSession`、`SMBClientSession` の watch、stream の read の 2 か所
  - 分類してから解く形 (267): watch の再接続の catch
- `CancellationError` の扱いが 2 通りある
  - `marking` は `CancellationError` も包み、各 catch の先頭で解く
  - credential provider は、包む前に `CancellationError` だけを抜く

## 対応方針

- 内部の関数の引数を「印の付いた closure」の型 (例: `SMBCallerCallback<Value>`。`marking` を通してしか作れない) で受ける。付け忘れを compile error にする
- credential provider は今の形 (`performReconnect` の手書きの catch) のままにする。`ReconnectInfo` を作る所で包む案は 267 で採らなかった
  (再接続で provider を呼ぶのは 1 か所だけで、引数の無い provider 用の `marking` を足す分だけ増える)。再接続の経路が 2 つ目になったら見直す
- 内部の関数を印の付いた型にするなら、印を付けない入口 (上の `withDirectoryStream`・合成の `.overflow`) を表す形も型に持たせる。
  全部を印の付いた型にすると、この入口で内部の型が利用者に届くので、挙動を変えない寄せにならない
- `onChunkIsUserCallback` の Bool を、印の付いた利用者の callback と、ライブラリが自分で渡す closure を分ける型 (enum など) に置き換える。
  executor を決める役 (`invokeAsyncUserCallback` を通すか) も同じ型で決める
- 解く処理は `SMBCallerCallbackError` の関数に寄せる (「印があれば中身を投げる」と「分類した後に中身を取り出す」の 2 つ)
- `CancellationError` を包むかどうかを 1 通りに揃えるかは、着手のときに決める。揃えるなら、取り消しを判定する catch より前で必ず解ける形にする
- 範囲外: 失敗を分類しない catch の中で呼ぶ closure。例えば `SMBClientSession.upload(nextChunk:)` は、失敗すると書きかけを捨てるだけで再試行しない。
  投げない closure (`onProgress`・`warningHandler`) も範囲外
- 挙動を変えない寄せは単独の commit にし、テストを変えずに通ることを確かめる

## 経緯

2026-12-17、267 を直した後の rule-harvest で「利用者の closure の error には印を付ける」を rule にする案を出した。5 観点の反証レビューで却下した。

- 型で止められる (機械化の観点)
- 4 回の再発はどれも、監査や反証レビューが既存の経路から見つけたもので、新しい経路を書いた人が規範を読み落とした事例ではない (置き場所の観点)

同じ回の domain-review で出た「解く catch を 1 つの関数に寄せる」案も、この issue に含めた。

## 関連

- [123](123-bug-one-shot-list-retry-duplicates-entries.md): callback を呼んだ後は再試行しないと決めた (取り違えとは別の不具合)
- [262](262-bug-watch-callback-error-triggers-reconnect.md)・[265](265-bug-one-shot-and-stream-read-user-callback-error-as-connection-loss.md)・[267](267-bug-watch-reconnect-retries-credential-provider-transport-error.md)

## 型の設計 (2026-12-17)

- 内部の型 `SMBDelivery<Value>: Sendable` (enum) を足す。値を渡す closure が誰のものかを case で持つ
  - `.caller(closure)`: 利用者の closure。呼ぶと投げた error に `SMBCallerCallbackError` の印を付ける。READ では `invokeAsyncUserCallback` を通す
  - `.callerUnclassified(closure)`: 利用者の closure だが、失敗を分類する catch の外で呼ぶので印を付けない (session と tree の `withDirectoryStream`。done/265)
  - `.library(closure)`: SMBee 自身の closure (collector・download の sink・resume の照合)。印を付けない。inline で呼ぶのは `streamRead` だけで、
    `queryDirectory`・`changeNotify` は今どおりどの case も `invokeAsyncUserCallback` で呼ぶ
- 印は closure を呼ぶ所 (`SMBDelivery` の呼び出し) で 1 回だけ付ける。公開の入口と途中の層は `SMBDelivery` を渡すだけで、`marking` を重ねない
  (重ねると 2 重に包まれ、解いた後も `SMBCallerCallbackError` が利用者に届く)
- 公開の入口から呼ばれる内部の関数は、素の closure でなくこの型で受ける: `SMBSession.enumerateDirectory`・`watchChanges`・`streamFile`、
  `SMBClient.streamRead`、2 つの `withReadStreamCore`。呼ぶ側は case を選ばないと compile が通らない。
  強制されるのは case を選ぶことまでで、利用者の closure に `.library` を選ぶ誤りは止めない
- `prefixRead` の sink の `.stream` は enum を使わない。呼ぶ側は `withPrefixReadStream` だけで、渡すのは必ず利用者の closure なので、
  引数を `onCallerChunk` にして `prefixRead` の中で印を付ける (反証レビューの P2: `.library` を受けても意味を決められず、試す呼び出し元も無い)
- `onChunkIsUserCallback` は消す。`streamRead` は `.library` 以外を `invokeAsyncUserCallback` で呼ぶ (今の true / false と同じ)
- 下の層の `queryDirectory`・`changeNotify` は素の closure のまま。どちらも渡された closure を必ず `invokeAsyncUserCallback` で呼び、印には関わらない。
  テストが直接呼んでいる (6 か所・7 か所) ので、ここを変えるとテストを変えずに通すことができなくなる。
  このため新しい入口が `queryDirectory` を直に呼ぶと、印を付けずに通る (今は再帰の copy・delete が SMBee 自身の closure で直に呼ぶ)。
  呼べる場所を lint (custom rule) で限るかは、型の寄せの後に別に決める
- tree の `list` は tree の `withDirectoryStream` を collector で呼ぶので `.callerUnclassified` を通る。挙動は同じで、case の名前だけが合わない
- 合成の `.overflow` は `SMBClientSession` の watch の中で生の `onChange` を呼んでおり、内部の関数を通らないので型の外のまま (理由のコメントはある)
- 解く側: `SMBCallerCallbackError.callerError(in:)` (印があれば中身、無ければ nil) を足し、`as? SMBCallerCallbackError` の 4 か所をこれに寄せる。
  watch の `catch let … as SMBCallerCallbackError` は、`CancellationError` の catch より前に印を解く順が要るので、catch の形のまま残す
- `CancellationError` の扱いは揃えない (挙動を変えない寄せにする)。`.caller` は今の `marking` と同じく `CancellationError` も包み、各 catch の先頭で解く
- credential provider は今の形のまま (上の対応方針)

## 進捗

- [x] 型の設計 (上の節)。opus の反証レビュー 1 体 (2026-12-17) で P1 なし。採った: 強制の範囲の書き過ぎと下の層の抜け道 (P2)・`prefixRead` の `.library` の扱いと `Sendable` (P2)・印を 1 回だけ付ける (P3)・inline は `streamRead` だけ (P3)。
  崩れなかった: 全部の呼び出し元の case の対応・executor と `CancellationError`・`markStarted` の順・`as?` の 4 か所の置き換え・watch の catch の形・テストと smbcli が変わる関数を呼ばないこと
- [x] 挙動を変えない寄せの commit: `refactor: 利用者の closure に印を付けるかを SMBDelivery の case で選ばせる (issue 271)`。
  テストは変えずに通った (Linux の container で unit 1344 件・失敗 0、E2E の smb302-encrypted-required と smb311-signing-required が rc=0、
  `make lint`、macOS の `swift build`)
  - 実装の反証レビュー (opus 1 体): P1・P2 なし。呼び出し元ごとの印と executor の対応・印を付ける時点 (retry ごと・watch の周ごとに作り直しても、
    `marking` は状態を持たないので同じ)・`CancellationError` と credential provider の分類・`.overflow` が印の外のまま、で崩れなかった
  - 採った: tree の `withDirectoryStream` に `.caller` を選んでも落ちるテストが無い (P3)。`test: tree の withDirectoryStream も、利用者が投げた接続断を
    そのまま返すことを確かめる (issue 271)` で `SMBUserCallbackErrorTests` に行を足し、`.callerUnclassified` を `.caller` に変える変異で赤を確かめた
  - 記録 (直さない): SMBee 自身の closure (download の sink・readAll・resume の照合) を `streamRead` が inline で呼ぶことを確かめるテストが無い (P3)。
    `isCallerClosure` を常に true にしても緑のままのはず (未実測)。executor の上を回っても値と error は変わらず、遅くなるだけなので、性能のテストの外では見えない
  - 却下: `prefixRead` で印の closure をチャンクごとに作る (P3、費用だけ)。増えるのは 1 チャンクあたり closure 1 個で、READ の往復 1 回に比べて小さい。
    ループの外へ出すには Optional を挟むことになり、読みにくくなる
- [x] 下の層 (`queryDirectory`・`changeNotify`) を直に呼べる場所を lint で限るか: 限らない (2026-12-17)。今は再帰の copy・delete が SMBee 自身の closure で
  呼ぶだけで、利用者の closure を渡す呼び出しは無い。2 つの関数の doc に「公開の入口からは `enumerateDirectory` / `watchChanges` を通す」と書いた。
  公開の入口がこの 2 つを直に呼ぶようになったら、lint (`no_unscoped_smb_create` と同じ形の custom rule) で限るかを見直す

## 反証レビュー (2026-12-17、opus の read-only サブエージェント 1 体)

崩れなかった: 解く catch の 5 か所と 2 つの形、包む書き方の 2 通りと `CancellationError` の扱い、`onChunkIsUserCallback` を持つ 4 ファイルと省略時の値、範囲外の例、`SMBee` の facade は `SMBClient` を通って印が付くこと、smbcli は印を使わないこと、one-shot の provider は分類の外で呼ぶこと、型の設計を決めた記録が todo2.md・docs に無いこと。

- P1 (採った): 印を付けない入口 (`withDirectoryStream` の 2 つ) を見落としていた。詳細と対応方針に足した
- P1 (採った): provider を包む型の案は 267 で採らなかった案 3 と同じだった。今の形を残すことにした
- P2 (採った): `onChunkIsUserCallback` は executor も決める・合成の `.overflow`・123 は別の不具合 (3 回に直した)
- P3 (却下): 267 へのリンク切れ。done へ移したときに `done/267-…` へ張り直してあり、`bin/ci/test-issue-conventions` も通った
