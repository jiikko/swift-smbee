# 222 (ux): SMBError などの公開の error に人が読む説明が無い

起票日: 2026-12-05

## 概要

`SMBError`・`SMBTransportError`・`SMBCodecError` は説明の文を持たない (`CustomStringConvertible` にも `LocalizedError` にも準拠していない)。`smbcli` は error を文字列補間して出すので、利用者が見るのは `Error: notFound(status: 3221225524, operation: "CREATE")` や `Error: invalidValue("expected smb://…")` のような、case の名前と関連値の並びになる。
status は 10 進で、どのパスで失敗したかも、次に何を確かめればよいかも出ない。

ux 監査 (2026-12-05。forge Minimum+) の発見。3 体が独立に報告した。

## 詳細

### 該当箇所

- `Sources/SMBee/SMBError.swift` の `SMBError`: status を持つ case の関連値は `status: UInt32` と `operation: String` (CREATE などの command の名前) で、パスは持たない。`transport(String)`・`recursiveOperationIncomplete`・`treeUnavailable`・`cleanupFailed`・`securityPolicyNotMet` などは別の関連値を持つ
- `Sources/SMBee` で `CustomStringConvertible` に準拠している型は `SMBReparseKind` だけで、`LocalizedError` は 0 件 (`grep -rn 'CustomStringConvertible\|LocalizedError' Sources`)
- `Sources/smbcli/SMBCLI.swift` の `printError`: `"Error: \(error)\n"`。JSON の error の欄も `String(describing: error)` を入れる (`errorJSONString`。反証レビューが読んだ)
- 実測 (2026-12-05): `smbcli stat 'http://x'` の stderr は `Error: invalidValue("expected smb://[user@]host[:port]/share[/path]")`

### 発火条件

`smbcli` のどの失敗でも出る。ライブラリの利用者 (obaket など) が `error.localizedDescription` を画面に出すと、Foundation が作る汎用の文 (操作を完了できませんでした、の類) になる (未実測。Swift の error を NSError に橋渡ししたときの挙動からの見込み)。

### 直すときに壊しうるもの

- テストが error の文字列に依存している: `String(describing: error)` を使うテストは 10 か所・5 ファイル (`grep -rn 'String(describing: error)' Tests`。NegotiateValidation 3・SessionSetupSecurity 3・WireTraceRedaction 2・SessionOperation 1・TransferM4 1)。関連値の文字列の部分一致を見るものと、秘密が出ないことを見るもの (`SMBWireTraceRedactionTests`) がある。説明の文を足すと、これらが見る文字列が変わる
- ライブラリの中にも依存が 2 か所ある: `SMBRecursiveOperation.swift` の `SMBRecursiveFailure.init(path:error:)` は `message` に `String(describing: error)` を入れる (案 a を採ると、公開の `SMBRecursiveFailure.message` の値と、CLI がパスごとに出す行が変わる)。`SMBClient.diagnosticError` も同じ
- `docs/smbcli-json.md` の error の例 (`notFound(status: 3221225524, …)`) は、文を変えれば書き直しが要る
- `docs/smbcli-json.md` は、error の text を「診断用で、安定した値として解析してはいけない」と書いている。text を変えること自体は契約の範囲

## 対応方針

決めること (ユーザー判断。監査の 3 体で割れた):

| 案 | 何が起きるか | 今から失われるもの・懸念 |
|---|---|---|
| a. ライブラリの error に `CustomStringConvertible` を足す | `print`・文字列補間・`String(describing:)` が読める文になる。CLI はそのまま良くなる | ライブラリの利用者のログ・文字列補間の文字列が変わる。上の 10 か所のテストが見る文字列が変わる |
| b. ライブラリは `LocalizedError.errorDescription` だけを足し、CLI は自分の関数で文を組む | `String(describing:)` は今のまま。`localizedDescription` だけが良くなる | 説明の文が 2 か所 (ライブラリと CLI) になる |
| c. ライブラリは変えず、CLI の関数だけで文を組む | ライブラリの利用者には何も変わらない | ライブラリの利用者には説明が届かない |

どの案でも:

1. status は `0xC0000034 STATUS_OBJECT_NAME_NOT_FOUND` の形で出す。名前の表は `SMB2Status` と同じ場所に 1 つだけ置き、`SMBErrorMapper` と説明の文の両方がそこを引く (表を別々に持たない)
2. パスと接続先は、CLI が知っている文脈なので CLI で前に付ける。ライブラリの error にパスを持たせるか (case に足す・文脈を包む型を挟む) は、`docs/api-stability.md` と照らして別に決める (case に関連値を足すと、関連値を束縛する pattern と error を作る側が壊れる。包む型を挟むと `catch SMBError.notFound` そのものが当たらなくなる)
3. a・b を採るなら、説明の文に関連値の文字列を必ず含める (既存のテストの部分一致を保つ)。`SMBWireTraceRedactionTests` の検査が、変更の後も同じ文字列を見ていることを変異で確かめる (秘密を説明の文に入れる変異で赤になること)
4. [221](done/221-bug-smbcli-argument-errors-print-commanderror-dump-without-usage.md)・[224](done/224-bug-smbcli-url-errors-exit-1-and-verify-mismatch-exits-2.md) の分類の関数を先に入れ、文を組む場所を 1 つにしてから足す

重さ: 監査の中で high と medium に割れた (終了コードとデータは正しく、文の問題)。ここでは medium として扱う。

## 関連

- [223-bug-unmapped-ntstatus-reported-as-unsupported.md](done/223-bug-unmapped-ntstatus-reported-as-unsupported.md): status の名前の表を共有する
- [130-design-cli-only-types-in-library-public-api.md](130-design-cli-only-types-in-library-public-api.md): CLI 用の型がライブラリにある件
- [167-security-smbcli-text-output-prints-server-strings-with-control-characters.md](167-security-smbcli-text-output-prints-server-strings-with-control-characters.md): text の出力に入る文字の扱い

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 は無し。P2 2 件を反映した: テストの依存は 5 ファイル (9 と書いていた)、ライブラリの中の依存 2 か所。P3: 関連値の説明、関連値を足したときに壊れる範囲、docs の例。
崩せなかった主張: 準拠は `SMBReparseKind` だけで `LocalizedError` は 0 件、text と JSON の error の欄が同じ文字列であること。

## 進捗

- [x] 案の決定 (2026-12-09): b。下の「判断」
- [x] status の名前の表 (2026-12-09): `SMB2Status.text(_:)` (`Sources/SMBee/SMB2Constants.swift`)。名前の表は `SMB2Status` の定数を鍵にした 1 つで、`SMBErrorMapper` も同じ定数を引く。表に無い status は hex だけ
- [x] 説明の文とテスト (2026-12-09): `SMBError`・`SMBTransportError`・`SMBCodecError` に `LocalizedError.errorDescription` (`Sources/SMBee/SMBErrorDescription.swift`)。関連値を全部含める。`String(describing:)` は case の並びのまま。CLI は `cliErrorMessage` で `errorDescription` を使い、再帰の失敗の行は `SMBRecursiveFailure.error` があればそこから組み直す (公開の `message` は変えていない)。`docs/api-stability.md` の Error contract と Breaking changes、`docs/smbcli-json.md` の例を直した
  - テスト `SMBErrorDescriptionTests` (全 case の説明が関連値を含む。switch に `default` が無いので case を足すと compile が止まる)・`SMBCLIHelperTests` の text・`SMBWireTraceRedactionTests` に `errorDescription` の検査
  - 条件 3: Linux の Foundation で `localizedDescription` が `errorDescription` を使うことを `testLocalizedDescriptionUsesTheDescription` が Linux の container で確かめた。macOS は push の後の CI で走る
  - 条件 4: obaket が同じ適合を書いているかは確かめていない (checkout が無い)。重複すると compile が止まることを Breaking changes に書いた
  - 変異: CLI を `String(describing:)` に戻す → `SMBCLIHelperTests` の 2 か所が赤 / `SMBCodecError.invalidValue` の説明に case の並びを足す → redaction のテストと説明のテストが赤 (Linux container)。全体 1172 本 (skip 30) 失敗 0、make lint rc=0、macOS の swift build rc=0
- [x] CLI が知る文脈 (パス・接続先) を説明の前に付ける (2026-12-09): **全部のコマンドに付ける形は採らず、mget・mput の 1 ファイルの失敗にだけファイルのパスを付けた**。ユーザーの指示「opus に 3 回相談した上で判断を決めてよい」により、観点を分けた opus の read-only 3 体 (案を出す・案を壊す・過去の決定と記録) に相談して決めた
  - 全部のコマンドに付けない理由: 1 つの対象を扱うコマンドでは、パスも接続先も利用者が引数に書いたもので新しい情報が無い。URL をそのまま付けると `smb://user:pass@host` のパスワードが出る (`SMBCLIURLValidation.swift` が URL を error から外すと決めている)。再帰の失敗は既にパスごとの行を出している
  - mget・mput に付ける理由 (反証役の P2): glob で広げたファイルは利用者が書いたパスではなく、失敗した 1 ファイルが error から分からなかった (`--progress` のときだけ stderr に名前が出ていた)
  - 形: `SMBCLIFileFailure(path:underlying:)` で包み、`cliErrorOutcome` と `cliErrorMessage` の 2 か所だけが中を読む (終了コードと category は中の error のもの。包んだ error の型で分岐する箇所が他に無いことを、`withBatchSession`・`SMBOperationDeadline.run` を読んで確かめた)。text と JSON の `error` は同じ文字列 (`dir\a.txt: The file …`)。包むのはリモートの操作 (mget の download、mput の親ディレクトリの作成と upload) だけで、`ValidationError` は包まない
  - テスト: `testABatchFileFailureNamesTheFileAndKeepsTheUnderlyingExitCode` (6 種の error で終了コードと category が変わらないこと・JSON)・`testBatchFileContextWrapsOnceAndPassesResultsThrough`。変異: `cliErrorOutcome` の中を読む行を外す → 6 つの assert が赤 / パスの前置きを外す → 7 つの assert が赤 (Linux container)。全体 1178 本 (skip 30) 失敗 0
  - 受容: mget・mput のループの中の配線 (どの呼び出しを包んだか) は、session の fake が無くテストしていない。`cp`・`mv` の CREATE の失敗が元と先のどちらかは出ない (どちらかを error が言わないので、両方を付けると誤解させる)。サーバから来たファイル名の制御文字は、同じ名前を出す action の行と同じく [167](167-security-smbcli-text-output-prints-server-strings-with-control-characters.md) で扱う

- 2026-12-09: 221 は done。終了コードと stderr の文は `cliFailureReport(_:jsonOutput:showsUsage:)` (`Sources/smbcli/SMBCLI.swift`) が決める (継続)。

## 判断 (2026-12-09)

ユーザー許可 (2026-12-06) によりレビューの上で推奨を採った。opus の read-only サブエージェント 1 体に反証させた。

- b を採る: ライブラリの error は `LocalizedError.errorDescription` だけを足し (`String(describing:)` は今のまま)、CLI は `errorDescription` から文を組んで、CLI が知る文脈 (パス・接続先) を前に付ける。説明の文はライブラリの 1 か所に置く
- レビューが付けた条件 (実装のときに入れる):
  1. 再帰の失敗は `SMBRecursiveFailure.init(path:error:)` が `message = String(describing: error)` で持ち、`cliErrorText` はその `message` を出す。b だけでは `get -r` などの行は dump のまま。CLI は `failure.error` があればそこから文を組み直す (公開の `message` の値は変えない)
  2. `SMBWireTraceRedactionTests` の秘密の検査は `String(describing:)` しか見ていない。`errorDescription` にも同じ検査を足し、秘密を説明の文に入れる変異で赤になることを確かめる
  3. Linux の Foundation で `localizedDescription` が `errorDescription` を使うかは測っていない。利用者への利点として書く前に、Linux の container で測る (CLI は `errorDescription` を直接読むので、CLI の挙動は Linux でも同じ)
  4. 利用する側 (obaket) が既に `extension SMBError: LocalizedError` を書いていると、ライブラリが適合を足した時点で重複の適合で compile が止まる。obaket はこのマシンに checkout が無く、確かめていない。足す前に確かめ、`docs/api-stability.md` に書く

## 実装の反証レビュー (2026-12-09、opus の read-only サブエージェント 1 体)

崩せなかった主張: 説明の文に入る値は全部 `String(describing:)` に既にあった値 (新しく秘密が出る経路は無い)・status の名前と値の組・`localizedDescription` を読む Sources は `cliErrorMessage` だけ・SMB の型でない error (`CocoaError` など) の出力は macOS で変わらない (`LocalizedError` でないか、`errorDescription` が nil)・古い文を見る script・テストは無い。

- P2 (直した): `--json` の error が、再帰の失敗のパスを落としていた (説明の文は件数だけ)。`cliErrorMessage` が再帰の失敗をパスごとの行で返し、text と JSON の両方がそれを使う。JSON の形のテストを足した。`docs/api-stability.md` と冒頭のコメントの「関連値を全部含む」に、件数だけの例外を書いた
- P3 (直した): NetrShareEnum の WERROR が同じ欄に入るので、小さい値 (ERROR_NO_MORE_ITEMS = 0x103) が STATUS_PENDING と名付けられていた。名前は失敗の status (`0x80000000` 以上) だけに付ける
- P3 (直した): `.endOfFile` の文が READ に限った言い方だった
- P3 (直した): テストが文の入れ替え・名前の誤字を通していた。全部の server の断りの文と全部の名前を、表から読まずに書いたテストにした。変異: `STATUS_LOGON_FAILURE` を 1 字落とす → 2 本が赤 / `cliErrorMessage` の再帰の枝を外す → text と JSON の検査が赤 (Linux container)
- P3 (受容): 再帰の失敗のうち `SMBError` でないもの (transport・codec・手元の `CocoaError`) は、`SMBRecursiveFailure` が `error` を持たない (`init(path:error:)` が `SMBError` だけを残す) ので case の並びのまま。`SMBRecursiveFailure.error` の型を広げるのは公開の API の変更なので、要る例が出たら別に起こす
- P3 (受容): `cleanupFailed` の resource と `connectFailed` の内訳は、値の並び (`file(treeId: 1, fileId: [...])`) のまま文に入る。値は正しく、診断に要る
- CI (2026-12-09): `bin/ci/verify-agent-push c9a6dc1` rc=0 (106c5b9・0f565fa を含む tip。Test・E2E・Performance・Issues が success、gate は PASS。Test run 48256515100)。macOS の `localizedDescription` のテストもこの run の macOS の job で通った
- 実装の反証レビュー (2026-12-09、opus の read-only 1 体。7f73704 の push の後): P1 なし。P3 (直した): mput の親ディレクトリの作成の失敗に、ディレクトリではなくファイルのパスが付いていた → ディレクトリごとにそのパスで包む。P3 (受容): mget の download の中の手元の失敗 (書き込み・`--no-overwrite`) にもリモートのパスが付く (未確認。どのファイルの転送かは合っている)。サーバから来た名前の改行が text の error に入る (同じ名前を `--progress` の行が既に出す。[167](167-security-smbcli-text-output-prints-server-strings-with-control-characters.md))。崩せなかった主張: `main` の終了コード・Ctrl-C・期限・`catch SMBError.nameCollision`・包んだ error を読む他の箇所 (0 件)・秘密 (share の中のパスだけ)
