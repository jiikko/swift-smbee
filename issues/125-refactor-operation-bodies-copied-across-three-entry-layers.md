# 125 refactor: CREATE → 操作 → CLOSE の本体が 3 つの入口に写されている

起票日: 2026-12-04
関連: [123-bug-one-shot-list-retry-duplicates-entries.md](done/123-bug-one-shot-list-retry-duplicates-entries.md), [121-refactor-smbsession-state-collaborators.md](121-refactor-smbsession-state-collaborators.md)

## 概要

1 つの操作の本体 (CREATE の種類を選ぶ → コマンド → 成功と失敗の両方で `bestEffortClose`) が、one-shot (`SMBClient` の static)・`SMBClientSession`・`SMBClientTreeSession` の 3 つの入口に写されている。
入口ごとに挙動が食い違い始めていて、123 (LIST の再試行で entry が重複する) はその 1 例。

2026-12-04 の design 監査 (forge Minimum+) の発見。3 体とも同じ指摘。

## 詳細

- `bestEffortClose(` の呼び出しは 91 か所 (2026-12-04 に `grep -rn 'bestEffortClose(' Sources` から定義の 1 行を除いて数えた。内訳は `SMBClientSession.swift` 47・`SMBClientAPI.swift` 24・`SMBSession+Operations.swift` 14・`SMBClientTreeSession.swift` 6)
- stat と readlink は 3 か所で字面がほぼ同じ。CREATE と CLOSE を組にする共通の関数は無い (`func withOpen|withFile|withHandle` の grep で 0 件)。→ 170 で `withOpenedHandle(on:treeId:request:closing:_:)` (`SMBSession+Operations.swift`) を足し、CREATE の後の CLOSE はそこに寄せた (2026-12-10)。3 つの入口に写された本体そのものは残る
- 既にある食い違い:
  - 操作の名前: tree の stat は `"QUERY_INFO"` (`withOperationLease` の `treeUnavailable` に出る)、one-shot は `"STAT"` (`connectionLost` に出る)
  - 包み方: tree は `withOperationLease`、`SMBClientSession` は `ensureOpen` だけ、one-shot は `withSession` の再試行
  - read の範囲の検査 (`"read range starts past end of file"`) が 3 か所にある (`knownSize` の検査は session の API だけが持つ引数の検査で、入口のずれには数えない)
  - download が 2 実装 (親ディレクトリの作成・resume・一時ファイルの名前・`SMBDownloadSink` の有無が違う)
- 一方、`deleteNonRecursive`・`copyFile`・`copyDirectory` は `SMBSession+Operations.swift` に 1 つだけあり、どの入口も同じ本体を呼ぶ。寄せる先の形は既に repo の中にある

### 発火条件

操作の規則 (CLOSE の扱い・範囲の検査・cleanup の期限・新しい CREATE の option) を変えるとき、3 つの入口のどれかを直し忘れる。compiler もテストも止めない。

## 対応方針

1. 先に、3 つの入口が同じ入力に同じ結果を返すことを確かめるテストを置く (範囲の外の read・存在しない path の stat などを同じ fake の transport で通す)。集約の後も等価の証拠として使う
2. `SMBSession+Operations.swift` に、open → body → close を 1 か所で持つ関数 (例: `withOpenedFile(treeId:request:body:)`) と操作の単位の関数を置く。3 つの入口は包み (one-shot = `withSession` と再試行、session = `ensureOpen`、tree = `withOperationLease`) だけを持つ
3. 挙動を変えない commit として単独で入れる。123・124 の修正とは混ぜない
4. 集約の後、close を飛ばすよう実装をわざと壊して、3 つの入口すべてのテストが落ちることを確かめる

### 何が良くなるか (`verify-design-intent-before-refactor.md` の 3 問)

- 責務の分離: 操作の本体 (wire の手順) と入口の方針 (再試行・lease・接続の取得) が別の単位になる
- 探すコスト: 操作の規則を変えるときに触る場所が 3 か所から 1 か所になる

### 注意

- `operationName` を揃えると、利用者に見える error の文言が変わる。揃えるかは別に決める
- tree の lease を外さない (done/062 の不変条件)
- `SMBeePerformanceRegressionTests` のコマンド数と、ソースの形を読むテストに影響しないかを確かめる
- 121 が `SMBSession` の状態を collaborator へ移す途中なので、置き場は 121 と衝突しない extension にする
- download の resume の prefix の確認が先頭 64 KiB だけである点 (監査のエージェントの指摘。未確認) は、この issue では扱わず、着手のときに確かめて別の issue にする

## 関連ファイル

- `Sources/SMBee/SMBClientAPI.swift` / `SMBClientSession.swift` / `SMBClientTreeSession.swift` / `SMBSession+Operations.swift`

## 記録の監査から移したもの (2026-12-10)

- [163](done/163-chore-entry-parity-audit-low-findings-and-rejections.md): `get --create-dirs` が何も変えない。one-shot の download は必ず親の dir を作り、session の download は作らない。
  download を 1 本にするとき、親を作るかを引数にし、CLI の flag は外すか働くようにする

## 進捗

- 123 は 2026-12-05 に解消した。one-shot の LIST の本体は `SMBClient.enumerateDirectory` の 1 か所になった (本体を集約するときの起点)
- [ ] 入口の一致のテスト
- [ ] 集約 (挙動を変えない commit)
- [ ] 204 から移した (2026-12-09): one-shot の download と `smbcli cat` は `onChunk` の中でローカルへ同期に書く。入口を寄せるときに `SMBLocalFileIO.run` (upload の source・download の sink・再開の照合が使う) へ載せる
- [ ] 206 の記録 3 から移した (2026-12-10): one-shot の `download(resume: true)` は、先頭の比較 (one-shot の `read`) と本体 (`withReadStreamCore`) で接続を 2 本使う (`SMBClientAPI.swift` の `downloadCore`。`SMBOperationDeadlineTests` が transport 2 本の並びで固定している)。
  意図を書いたコメントは無く、performance 監査の 1 体は直す候補、別の 1 体はテストの口 (`SMBDownloadTestSeams.beforeResumeAppendConnection`) から意図した形と読んだ。入口を寄せるときに、1 本にするか、2 本のままにして理由をコードに書くかを決める
