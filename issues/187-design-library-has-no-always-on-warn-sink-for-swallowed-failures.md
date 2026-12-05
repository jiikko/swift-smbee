# 187 design: ライブラリに常に出る warn の出口が無く、握り潰した失敗が SMBEE_PERF / SMBEE_DEBUG のときしか見えない

起票日: 2026-12-05
関連: [131](131-chore-design-audit-low-findings-and-rejections.md), [139](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [174](174-chore-resource-leaks-audit-low-findings-and-rejections.md), [188](188-bug-self-initiated-transport-close-cause-never-reaches-waiters.md), [195](195-chore-error-handling-audit-low-findings-and-rejections.md)

## 概要

ライブラリ (`Sources/SMBee`) のログの出口は `SMBPerfLog` (`SMBEE_PERF=1`) と `SMBDebug` (`SMBEE_DEBUG`) だけで、どちらも環境変数を立てたときしか出ない。
処理を続けてよい失敗 (best-effort) を捨てる箇所は、ふだんは何も残さない。131 と 174 の記録 4 が「error-handling の監査で判定する」とした点の答えは、**出口が無い** (3 体一致)。

捨てている失敗 (監査の報告。件数は b48b265 で `grep` したもの):

- `SMBSession.bestEffortClose` の CLOSE の失敗: 呼び出し 91 か所 (`grep -rn 'bestEffortClose(' Sources` から宣言を除く)
- `withFileLock` の UNLOCK の失敗 2 か所、`lookupSIDs` の LsarClose、`disconnect` の TREE_DISCONNECT / LOGOFF
- keepalive の ECHO の失敗 (transport を閉じる原因になるが、原因は `SMBEE_PERF=1` のときの `[wire] close_transport` の行にしか出ない。188)
- `TCP_NODELAY` の設定の失敗、一時ファイルの削除の失敗、`performClose` の drain の未完了
- `withTree` で body と後片付けの両方が失敗したときの、後片付けの側の失敗 (優先順位は仕様。捨てた方が出ない)
- `performDemuxSend` の送信の失敗 (元の error が `wireFailure ?? connectionClosed` に置き換わる)
- `POSIXSocketTransport` の descriptor の lease の不変条件の破れ (`assertionFailure` だけで、release では何も出ない)

## 発火条件

- 利用者の環境で、handle が閉じられずに残る・接続が理由なく切れる・後片付けが失敗する、のどれかが起きたとき、ログからは何も分からない。再現させてから
  環境変数を立て直す必要がある (断続的な失敗では再現を待つことになる)
- 170・171 の修正は後始末を `bestEffortClose` に頼る経路を増やすので、捨てる失敗の数は増える
- `bestEffortClose` が失敗した FileId は retirement の ledger に残り (done/069 の M1)、64 件を超えると `cleanup_ledger_limit` で session ごと閉じる。
  そこへ向かっていることが、閉じるまで利用者に見えない

## 対応方針 (出力先はユーザーの判断)

**ユーザー決定 (2026-12-06): 案 1** (client / session の init に sink を渡せるようにし、渡さなければ何も出さない。smbcli は stderr へ出す sink を渡す)。

内部の warn の口を 1 つ置く点は 3 体一致。**どこへ出すか**で割れた。131 は公開の log handler を「consumer の需要が出てから」としている。

1. **client / session の init に sink を渡せるようにし、渡さなければ何も出さない** (smbcli は stderr へ出す sink を渡す)。
   失うもの: 公開の API が 1 つ増える (131 の「需要が出てから」を今に前倒しする)。渡さない利用者には今と同じく何も出ない
2. 内部の口だけを置き、何も指定しなければ Darwin は `os.Logger`、Linux は stderr へ出す。
   失うもの: 組み込んだアプリの stderr に内部の warn が混ざる (smbcli の利用者には、コマンドの出力と別に warn の行が出るようになる)。GUI のアプリでは stderr は読まれない
3. 内部の口だけを置き、環境変数 (`SMBEE_WARN=1` など) を立てたときだけ出す。失うもの: 「ふだんから残る」が満たされず、今と同じく再現待ちになる

どれを採っても決めること:

- **テストの差し込み口は session の instance に持たせる** (`SMBPerfLog.testSink` と同じ static にすると、並列のテストで記録が混ざる)
- PerfLog・Debug・warn の 3 つが並ぶので、同じ事象をどれに出すかを決める
- どの失敗を warn にするかの分類は 139 (接続の断の分類) を先に決める。取り消しと、接続が切れた後の CLOSE の失敗は正常に起きる分岐なので warn にしない
- 理由ごとに reason を分け、loop の中は件数をまとめる。FileId は全部を出さない。認証情報と path の扱いは `SMBDebug` の redaction に合わせる
- **再発防止**: 握り潰しの形を止める SwiftLint の custom rule を同じ変更で足す (意図して捨てる箇所は理由つきのコメントで許す)。
  止める形は `_ = try?` だけでは足りない: `try? ` は Sources に 32 行あり (`grep -rn 'try? ' Sources`。SMBee に 26 行)、UNLOCK の `try? await session.lock(...)` や
  `try? handle.close()` には `_ =` が付かない。本文が空の `catch` は 3 か所 (2 つの `makeRemoteParentDirectories` と、watch の `catch is CancellationError {}`)。
  規則は「結果を使わない `try?`」と「空の `catch`」の両方を対象にする

## テスト

- sink を差し替えて、失敗ごとに reason が出ることを assert する。warn の呼び出しを外す変異で赤
- wire は変わらないので `make test` と `make lint-analyze`

## 進捗

- [x] 出力先をユーザーに伺う (ユーザー決定の節)
- [ ] one-shot の経路 (`SMBClient` / `SMBee` の static の API。init が無い) へ sink を渡す道を決める (全部の overload に引数を足す / TaskLocal)。188 の判断 (2026-12-06) が、これを 188・191 の「原因は warn へ」の前提にした
