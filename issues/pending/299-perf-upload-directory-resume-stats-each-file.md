# 299 (perf): uploadDirectory の resume が、ローカルのファイルごとに宛先へ stat を送る

起票日: 2026-12-18

再開の trigger (pending): 利用者からの「resume の upload が遅い」という報告、または `SMBDirectoryTransfer` の upload の照合・stat を次に変える変更。再開したら下の「判断」の案 b から始める。

## 概要

`uploadDirectory(..., resume: true)` は、ローカルのファイル 1 本ごとに `SMBDirectoryTransfer.resumeTarget(at:size:)` を呼ぶ。
これは `client.stat(path:)` で、wire では CREATE と CLOSE の往復になる。往復はファイルの数だけ増える (N+1)。
転送しなくてよいファイル (宛先に同じ大きさで在る) にも、この往復が掛かる。
288 の G5 (performance) で見つけた。

## 詳細

- 場所: `SMBDirectoryTransfer.uploadFile` の resume の照合 (0326 で `SMBClient.uploadDirectoryRecursive` から移した。照合と往復の数は変えていない)。入口は `SMBClientSession.uploadDirectory` と one-shot の `uploadDirectory`。
- 対の download (`SMBDirectoryTransfer.downloadDirectory`) はディレクトリごとに `client.list` を 1 回呼び、ファイルの照合はローカルで済ませる。
- 見積もり (実測していない):
  - 1 回の stat の往復は宛先の状態で変わる (`openForMetadata`・`withOpenedHandle`): 無いなら 1 往復 (CREATE が失敗して CLOSE を打たない)、ファイルなら 2 往復 (CREATE + CLOSE)、
    ディレクトリか reparse point なら 3 往復。
  - 全部が既にファイルとして在る 10,000 ファイルの resume なら約 20,000 往復。RTT 1 ms で約 20 秒、RTT 20 ms で約 400 秒。
  - ディレクトリごとに列挙すると、往復はディレクトリの数 × (CREATE + QUERY_DIRECTORY のページの数 + CLOSE) になる。
- resume は「多くのファイルが既に在る」ときに使う機能なので、この往復の数が所要を決める。
- 正しさには影響しない。遅いだけで、何も出ない。性能のテスト (`SMBeePerformanceRegressionTests`・`SMBeeNetworkPerformanceE2ETests`・`SMBeeSmallReadPerformanceE2ETests`) は `uploadDirectory` も resume も測っていない。

## 対応方針

done/140 が同じ形の判断を既に下している。140 は smbcli の `mput` の「リモートに同名があるか」の事前の照合をやめ、
upload の FILE_CREATE が返す `nameCollision` で決める形にした (stat を打つのは `--dry-run` と `--atomic-replace` だけ)。
列挙での照合をやめた理由は、大文字小文字・正規化・ACCESS_DENIED・SHARING_VIOLATION で、列挙とサーバの判定が食い違うこと。
resume の判定 (宛先の大きさが同じなら送らない) に列挙を使うと、この差が戻る。次の案を比べる:

- 案 0: 今のまま (ファイルごとの stat)。正しさは 140 と揃っている。
- 案 a・b: 宛先のディレクトリを 1 回列挙して、名前から大きさと種類を引く表で照合する。

- **名前の照合の規則**: 列挙で得た名前とローカルの名前を照らすときの大文字小文字と正規化 (115・140・203)。
  - 203 は、`--verify size` で列挙を使って stat を省く案を、この懸念で見送っている。同じ懸念がここにも当たる。
  - 案 a: `SMBDirectoryEntrySelection.entry(matching:from:)` の規則に揃える。
  - 案 b: 列挙に無い名前とあいまいな名前だけを、今の stat に落とす。
- **`stat` との意味の差**: 大文字小文字・正規化 (115・140)、ACCESS_DENIED・SHARING_VIOLATION で、列挙の結果と stat の結果が食い違う
  (stat の CREATE は FILE_OPEN_REPARSE_POINT で開くので、reparse の先はたどらない)。225 の 3 値の判定 (同じ / 違う / 無い) と、nameCollision・上書きの判定が変わらないように、差を表にしてから実装する。
- 直す前に、RTT のある回線で前後を測る (`perf-claims-need-measurement`)。

## 関連

done/140 (mput の事前の照合をやめた判断)・done/225 (resume の 3 値の判定)・done/203 (`--verify size` の列挙の案を見送り)・done/206 (性能の監査の記録)・288 (監査の記録。G5)

## 判断 (2026-12-18、opus の反証レビューの上で)

- **pending にする。再開の trigger**: 利用者からの「resume の upload が遅い」という報告、または `SMBDirectoryTransfer` の upload の照合・stat を次に変える変更。
  理由: 直す価値は RTT のある回線での往復の数で決まるが、この Mac では実サーバの RTT を測れない (`perf-claims-need-measurement`)。CI の Performance の job は directory の resume を測っていない。
- **最初の起票の根拠の訂正**: 「140・203 が列挙での照合を却下した」は不正確。203 は列挙で stat を省く案を「後に回す」としただけで、却下していない。
  140 は存在の照合を列挙でやることを却下したが、同じ issue で「skip するファイルごとに stat の往復が増え、量を測っていなかった」を P2 として直している (production の経路から stat を外した)。
  140 で ACCESS_DENIED・SHARING_VIOLATION が問題になったのは stat の側 (列挙は飛ばし、stat がバッチを止めた) で、列挙の側ではない。
- **再開するときの第一候補は案 b**: 列挙で名前がちょうど 1 つに当たれば列挙の大きさを使い、当たらない・あいまいな名前だけ今の stat に落とす。
  大文字小文字・正規化の差は「当たらない」になって stat に落ちるので、正しさは今と同じ。download の向きは既に列挙で resume を判定している (`SMBDirectoryTransfer.keepsLocalItem(at:insteadOf:)` が `entry.fileSize` とローカルの大きさを比べる)。
  案 b で変わる意味は、列挙に当たったのに stat なら ACCESS_DENIED・SHARING_VIOLATION になるファイルが skip になること (140 の「SHARING_VIOLATION は在る」と同じ扱い)。実装の前にこの差を表にする。

## 進捗

- [x] 照合の規則を決める (上の判断。再開したら案 b)
- [ ] 前後を測ってから直す (pending の trigger が来たら)
