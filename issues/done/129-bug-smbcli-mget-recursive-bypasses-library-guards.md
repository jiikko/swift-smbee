# 129 bug: smbcli mget -r の再帰と glob の照合がライブラリの守りを通らない

起票日: 2026-12-04
関連: [done/016-perf-batch-recursive-cli-reuses-session.md](016-perf-batch-recursive-cli-reuses-session.md)

## 概要

`smbcli mget -r` はリモートの再帰の列挙を CLI の中で実装していて、ライブラリの再帰の守りを通らない: reparse point のディレクトリに入らない検査 (`SMBClient.downloadDirectoryRecursive` の `entry.isReparsePoint`) と、深さの上限 (`SMBPath.maxRecursionDepth` = 64 と `SMBError.invalidRecursion`)。
include / exclude の照合も別の実装で、`smbcli get -r` (`SMBee.downloadDirectory`) と同じ `--exclude` を渡しても、選ばれるファイルが変わる入力がある。

2026-12-04 の design 監査 (forge Minimum+) の発見。1 体の指摘で、反証の担当は妥当と判定した。main は関数の所在と、`maxRecursionDepth` の参照が `SMBPath.swift` にしか無いことを grep で確かめた。実サーバでの再現はしていない。

## 詳細

- `Sources/smbcli/BatchCommands.swift`: `remoteRecursiveBatchGlobEntries` / `appendRemoteRecursiveBatchGlobEntries` (2 つの overload) が再帰の列挙、`globMatches` / `isExcludedByGlob` が照合
- CLI の `appendRemoteRecursiveBatchGlobEntries(session:)` は `isDirectory` だけを見て再帰する。`isReparsePoint` を読む箇所は `BatchCommands.swift` に無い (2026-12-04 に grep で確かめた)。ライブラリは reparse point を飛ばす
- ライブラリの照合 (`SMBLocalTransferHelpers.swift` の `recursiveGlobMatches`) は pattern と相対パスの `\` を `/` に揃えてから照合する。CLI の `isExcludedByGlob` は `fnmatch` を素のまま当てる。
  食い違う入力の例 (反証レビューがコードを読んで導いた。未実行): リモートのファイル `sub\a.tmp` に `--exclude 'sub/*.tmp'`。`get -r` は両方を `/` に揃えて一致するので除外する。`mget -r` は `fnmatch("sub/*.tmp", "sub\a.tmp")` が偽、basename の `a.tmp` も偽なので転送する
- 元から違う設計の部分: `mget` の位置引数の pattern は basename だけに当てる (help は "File glob pattern")。ライブラリの include は相対パスにも当てる。この差は対応方針 5 で扱う
- endpoint を引数に取る 2 つ目の `appendRemoteRecursiveBatchGlobEntries` と `remoteDirectoryEntries(endpoint:...)` は、自分自身の再帰のほかに呼び出し元が無い (監査のエージェントの grep。未使用なら消す。`make lint-analyze` で確かめる)
  → 対応方針 4 で消した (下の進捗)。この節は起票のときの状態

### 発火条件

1. サーバが親を指すディレクトリを見せる (Samba の symlink を辿る設定・junction) と、`mget -r` は reparse point にも入り、深さの上限なしに再帰する。実サーバでの再現はしていない (未確認リスク。Samba 4.22 の reparse の profile で E2E にできるかを着手のときに見る)
2. `--exclude 'sub\*.tmp'` のように `\` を含む pattern を渡すと、`get -r` と `mget -r` で結果が食い違う (未再現。テストで確かめる)

## 対応方針

1. 先に、同じ pattern と同じ entry の一覧を `get -r` の照合と `mget -r` の照合に通し、結果が一致することを確かめるテストを書いて赤を見る
2. 照合の関数を 1 つにする (CLI の `globMatches` / `isExcludedByGlob` を消し、ライブラリの照合を使う)。ライブラリの照合が internal なら、smbcli から見える口 (`package` の可視性) にする
3. `mget -r` の列挙を、ライブラリの再帰の歩き方 (reparse point を飛ばす・深さの上限) を共有する形にする。少なくとも reparse point の検査を足し、深さの上限を同じ定数から取る
4. 呼び出し元の無い関数を消す
5. `mget` と `get` で pattern の意味が元から違う設計 (basename だけに当てる等) だった場合は、その差を README か `--help` に書いて、照合は分けたまま残す (`entry-point-parity.md`: 入口ごとの差には理由を書く)

## 関連ファイル

- `Sources/smbcli/BatchCommands.swift`
- `Sources/SMBee/SMBLocalTransferHelpers.swift`: `recursiveGlobMatches`、`SMBPath.swift`: `maxRecursionDepth`

## 記録の監査から移したもの (2026-12-10)

[163](163-chore-entry-parity-audit-low-findings-and-rejections.md) の entry-parity 監査の記録のうち、`mget`・`mput` をライブラリの再帰へ寄せる作業で閉じるもの:
- (2026-12-11 に決着: help を「get -r, put -r and cp -r だけが読み、ほかは無視する」に直し、`watch --reconnect` も `withOperationDeadline` の中で動くようにした。進捗の最後の項) `--per-file-timeout` は全部のサブコマンドが受け付ける (`TransportOptions`) が、読むのは `get -r`・`put -r`・`cp -r` だけ。`watch --reconnect` の枝は
  `withOperationDeadline` を通らず、`--operation-timeout` も `TransportOptions.validate()` も効かない。上限を当てるか、help の文を直す
- (2026-12-11 に決着: ユーザー決定「別名を足す」。`mget`・`mput` に `get -r`・`put -r` と同じ名前の `--skip-existing` を足し、`--no-overwrite` はその別名として飛ばす動きのまま残した。
  help に「get / put の --no-overwrite と違い、失敗せずに飛ばす」と書いた。`SMBCLIBatchTests.testMGetAndMPutTakeSkipExistingAndTheOlderNoOverwrite`。別名を外す変異で赤)
  `--no-overwrite` の意味が `get`・`put` (失敗する) と `mget`・`mput` (飛ばして exit 0) で違う。揃える向きは利用者に見える変更なので、着手の前にユーザーに伺う。
  選択肢: `mget`・`mput` に `--skip-existing` を足して `--no-overwrite` を「失敗」に揃える (失うもの: 飛ばして exit 0 を前提にした script が失敗するようになる) / 今のまま差を help と docs に書く
- `mget`・`mput` が、走査・上書きの判定・timeout をライブラリと別に持つ。再帰でない走査も深さ 1 として同じ関数を通すと、上の 2 件がまとめて閉じる

## 進捗

- [x] 入口の一致のテストで赤を確認 (2026-12-11): `SMBCLIRemoteRecursionTests.testMgetExcludesWhatGetExcludes` が、同じ木と同じ `--exclude` を `mget -r` の列挙と
  `get -r` の dry run に通し、選んだファイルが一致することを見る。変更前のコードで 2 つの入力とも赤: `--exclude 'sub/*.tmp'` で `mget -r` だけが `sub\a.tmp` を選び、
  `--exclude sub` で `mget -r` だけが除外したディレクトリに入った
- [x] 照合を 1 つにする (2026-12-11): smbcli の `globMatches`・`isExcludedByGlob` を消し、`mget`・`mput` (再帰も非再帰も) の位置引数の pattern は `smbGlobMatches` (`package` にした)、
  `--exclude` は `recursiveEntryIsExcluded` を通す。`mget -r` は除外したディレクトリに入らない (`get -r` と同じ)。`BatchCommands.swift` は libc を使わなくなったので Darwin / Glibc の import を外した
  - 247 から継続の決定: 大小を区別し、Unicode の正規化をしない (今の挙動のまま。NFC の pattern は NFD の名前に当たらない)。`mget`・`mput` の help に書き、
    `SMBCLIBatchTests.testGlobMatchingDoesNotNormalizeUnicode` (表) で固定した。照合で正規化する変異で赤。この表は前の `globMatches` でも同じ結果なので、変更の回帰テストではなく help の約束を固定するもの
  - 位置引数の pattern は名前だけと照合する (`get -r --include` は相対パスとも照合する)。元からの差で、`mget`・`mput` の help に書いた (対応方針 5)
  - 変異: `mget -r` で除外をファイルだけに当てる → `testMgetExcludesWhatGetExcludes` が赤
  - 反証レビュー (opus) の P3 で、直していないもの:
    - 非再帰の `--exclude` も `/` に揃えた pattern を名前に当てるので、bracket の中で `\` を escape に使う pattern (`[!\]]`) は前より多く除外する。`get -r --exclude` と同じ挙動
    - 非再帰の `mput` は除外の後で送れない名前を検査するので、`foo\bar` という名前を `--exclude '*/*'` で除外すると、batch を失敗させずに飛ばす (前から `--exclude 'foo?bar'` で同じことができた)
    - Darwin の C locale の `?` は 1 byte に当たるので、`caf?.txt` は `café.txt` に当たらない
    - `mget -r` は飛ばした reparse point を表示しない (`get -r` は skip の action で知らせる)
- [x] 再帰しない `mget` も同じ歩き方を通す (2026-12-11): `remoteBatchGlobEntries(recursive:)` 1 つにし、`-r` が無ければ root の 1 段で止める
  (前の `batchGlobEntries` と `remoteRecursiveBatchGlobEntries` を消した)。再帰しない `mget` も直下の reparse のファイルを落とさなくなった (前は落としていた。
  `get -r`・`mget -r` と同じ扱い)。選ぶはずだった reparse point (pattern に当たるファイル・`-r` のときのディレクトリ。`--exclude` に当たるものは除く) は
  skip の行に出し、要約の skipped に数える (`get -r` は include に関わらず全部の reparse point を知らせる。mget は選ぶものだけにした)。help・README・docs/coverage.md に書いた
  - テスト `testMgetWithoutRecursionSkipsReparseFilesItWouldHavePicked` と、`testMgetDoesNotEnterOrDownloadReparsePoints` の skip の一覧。
    変異: reparse の検査を外す → 2 本が赤 / 選ぶものに限らず全部を skip に入れる → 再帰しないテストが赤
  - これで、上の P3「再帰しない `mget` は直下の reparse のファイルを落とす」「`mget -r` の skip は何も表示しない」と、下の「走査を別に持つ」の走査の部分は閉じた
  - 反証レビュー (opus 1 体と、codex の敵対的レビュー 2 周。2026-12-11): P1 なし。listing の作り方は壊せなかった (非再帰の順・exclude・名前の検査・dry-run の件数・
    reparse だけが拾われたときに警告を出さず summary が `downloaded: 0, skipped: N` で exit 0)。
    opus の P2 (skip の行と要約の件数にテストが無い) は、行を作る部分を `RemoteBatchListing.reparseSkipActions` と `isEmpty` に切り出し、上のテストで固定した。
    残した P3 (codex の 2 周目も同じ): `MGet.run`・`download` を通した実際の出力 (skip の行を出す loop と、要約の skipped に足す 1 項) を見るテストは無い。
    出力はプロセスの stdout へ直に書くので、見るには reparse を返す fake のサーバに smbcli を子プロセスで当てるテストが要り、守るのは 3 行の配線だけなので見送った。
    そのほかの P3 (記録): reparse の skip と `--skip-existing` の skip が同じ `skip src -> dst` で、JSON にも理由の欄が無い。reparse の skip は file の download より前にまとめて出る
    (`get -r` は歩いた順)。dry-run でも `would skip` にならない (`--skip-existing` の skip と同じ)
- [x] reparse point の検査と深さの上限を共有する (2026-12-11)
  - `mget -r` の列挙 (`appendRemoteRecursiveBatchGlobEntries(session:)`) が、ライブラリと同じ `SMBPath.validateRecursionDepth` (root が 0) で 64 段より深い tree を断り、
    reparse point (ディレクトリもファイルも) に入らず・選ばない。ライブラリの `get -r` と同じ扱い。`get -r` は飛ばした reparse point を `skip` の action で知らせるが、
    `mget -r` は知らせない (mget の skip の行・件数に入れるかは、照合を 1 つにするときに決める)
  - テスト `SMBCLIRemoteRecursionTests` (fake の transport): reparse point のディレクトリを開かない・65 段目で `invalidRecursion`。
    reparse の検査を外す変異と、深さの検査を外す変異で、それぞれ red (Linux)
  - 反証レビュー (opus、2026-12-11): 深さの数え方はライブラリと一致 (root が 0、64 まで可)。P3 を直した: テストが reparse のディレクトリ 1 つだけで、
    ディレクトリだけを飛ばす変異・全部を飛ばす変異で緑だった → reparse のファイルと普通のファイルを足し、普通のファイルだけが返ることを見る。両方の変異で red。
    記録 (直していない。→ 後の「再帰しない `mget` も同じ歩き方を通す」で解消): 再帰しない `mget` (`BatchCommands.swift` の非再帰の枝) は直下の reparse のファイルを今も落とすので、`mget '*.txt'` と `mget -r '*.txt'` で同じファイルの扱いが違う。
    `mget -r` の skip は何も表示しない。README・docs/coverage.md は「再帰の download は reparse を飛ばす」とだけ書き、mget には触れていない。照合を 1 つにするときに揃える
  - 対応方針 4: 呼び出し元の無い endpoint 版の `appendRemoteRecursiveBatchGlobEntries` と `remoteDirectoryEntries(endpoint:)` を消した (compiler が通ることで呼び出し元が無いと確かめた)
- [x] `watch --reconnect` も `--operation-timeout` で終わる (2026-12-11): `Watch.run` の 2 つの枝を両方 `transport.withOperationDeadline` の中に入れた
  (前は `--reconnect` の枝だけが期限を通らなかった。`TransportOptions.validate()` は ArgumentParser の `OptionGroup` が parse の時点で呼ぶので、前から効いていた。
  55e5e7f の commit message の「validate() も効かなかった」は誤り)。テスト `SMBCLIWatchTests` (loopback のサーバ。CHANGE_NOTIFY に答えず、
  CANCEL に STATUS_CANCELLED で答える): `--reconnect` の有無の両方で、期限が切れると `SMBTransportError.timedOut` で終わる。
  変異: 前の `Watch.run` に戻す → `--reconnect` のテストが 30 秒の安全網で赤 (付けない方は緑のまま)
  - 反証レビュー (opus、2026-12-11): 製品のコードは壊せなかった (`--operation-timeout` 無しは前と同じ・期限で cancel されても session を close する・再接続の backoff も cancel で抜ける・exit 5)。
    直した: テストの待ちに 10 秒の打ち切りがあり、負荷で CREATE まで 10 秒を超えると CHANGE_NOTIFY の assert が赤になりうる → 打ち切りを外し、外側の 30 秒の安全網に任せた。
    記録: 偽のサーバは STATUS_PENDING を返さないので、非同期の CANCEL (AsyncId 付き) の経路はこのテストで通らない (Samba は PENDING を返す)。期限が切れる仕組みはこの経路に依らない
- 247 から継続 (2026-12-07): 2 つの glob の照合 (`globMatches`・`smbGlobMatches`。どちらも `fnmatch(pattern, name, 0)`) を 1 つに寄せるときに、大小と NFC / NFD の扱いを決めて文書に書く。非 ASCII の名前の表のテストを先に書く。`FNM_CASEFOLD` を足すだけでは、OS の差と正規化の差が残る。
- 137 から継続 (2026-12-09): ローカルへ書く側の衝突は、`mget -r` とライブラリの `get -r` の両方にある。APFS では NFC と NFD・大小だけが違う 2 つのリモート名が同じファイルに写り、`--no-overwrite` を通り抜けうる。macOS の `:` も同じ問題を起こしうる (どれも未確認)。保存先の途中のパスにある symlink も辿る (`out/child -> /elsewhere` なら `/elsewhere/nested.txt` に書く)。2 つの経路を 1 つに寄せるときに、扱いを一緒に決める。`--progress` の行は `\` 区切りの相対パスのまま出る (表示の問題だけ)
- 2026-12-16 決着 (137 から継続の項目): この Mac の APFS (大小を区別しない既定の形) で測った。`A.txt` を作ると `a.txt` も在ると答え、NFC の `café` を作ると NFD の `café` も在ると答えた (同じファイル)。`mget -r` (`BatchCommands.swift` の `MGet.download`) とライブラリの `get -r` (`SMBClient.downloadDirectoryRecursive`) は、どちらも `--skip-existing` の有無を転送の直前にファイルごとに `fileExists` で見るので、同じ名前に写る 2 つ目のリモートのファイルは飛ばされる (「`--no-overwrite` を通り抜ける」は成り立たない)。上書きの指定 (既定) では 2 つ目が 1 つ目を置き換え、`--no-replace` では 2 つ目が「既に在る」で失敗する。どちらも、大小を区別する場所から区別しない場所へ写す `cp -r` などの道具と同じ扱いで、直さない。保存先の途中のパスの symlink を辿ることも同じ (ローカルの dir の symlink は利用者が置いたもの)。macOS の `:` は APFS の名前に使える (Finder が `/` と見せる) ので、書けないことは無い (測っていない)
- 再提起に要るもの: 2 つ目が飛ばされた・置き換えたことを利用者が知る手段が無くて困った例 (今は skip の行・download の行が両方出る)

## 検証 (2026-12-17)

- 手元: Linux の container の unit 全体 (1335 本・0 failures) と、Apple container の Samba 4.19 (smb311-signing-required) に当てた `SMBeeE2ETests` (29 本・0 failures)。新しいテストは、直す前の形に戻す変異で赤になることを Linux で確かめた (256 のテストは macOS だけなので CI で通ったことだけを確かめた)
- CI: f97bb5a の Test の run (49839263237) は macos-15 で 1359 本・0 failures (所要の上限の検査だけが赤で、beaa9db で直した)、E2E・Performance・Issues は success。beaa9db の run は (49848684769 ほか) で Test・E2E・Performance・Issues が success (Test は runner が割り当てられず 15 分で cancelled になった job を 2 回再実行した)。Performance の regression gate は PASS で、read_stream・write_stream の throughput と CPU はどれも within noise
