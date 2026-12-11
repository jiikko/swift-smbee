# 128 api: 操作の全体の期限 (operationTimeout) を当てる層が操作ごとに違い、SMBClient の 6 操作には無い

起票日: 2026-12-04
関連: [../docs/api-stability.md](../../docs/api-stability.md), [125-refactor-operation-bodies-copied-across-three-entry-layers.md](../125-refactor-operation-bodies-copied-across-three-entry-layers.md)

## 概要

操作の全体の期限 (`operationTimeout` → `SMBOperationDeadline.run`) を当てる層が、操作によって違う。
read・withReadStream・download は `SMBClient` が期限を持つ。upload・delete・downloadDirectory・uploadDirectory・copyDirectory は facade (`SMBee`) だけが持ち、`SMBClient` の overload には `operationTimeout` の引数が無い。
単一ファイルの copy は、どちらの層にも無い。
transport を注入できるのは `SMBClient` の overload だけ (`SMBee.swift` に `makeTransport` は 0 件) なので、transport を注入する利用者は、この 6 つの操作に全体の期限を付けられない。

2026-12-04 の design 監査 (forge Minimum+) の発見。監査のエージェントの指摘は 3 操作だったが、反証レビューで表が誤っていると分かり、main が overload を機械で数え直して 6 操作に広げた。

## 詳細

`public static func` の overload のうち、`operationTimeout: Duration` の引数を持つ数 (2026-12-04 に `Sources/SMBee/SMBee.swift` と `SMBClientAPI.swift` を awk で数えた。数え方: `public static func` の行から次の `public static func` の行までに引数の宣言があるか):

| 操作 | `SMBee` (期限あり / overload) | `SMBClient` (期限あり / overload) | `SMBClient` の `perFileTimeout` |
|---|---|---|---|
| read | 2 / 3 | 1 / 2 | — |
| withReadStream | 2 / 3 | 2 / 3 | — |
| download | 2 / 3 | 2 / 3 | — |
| upload | 6 / 9 | **0 / 6** | — |
| delete | 2 / 3 | **0 / 2** | — |
| downloadDirectory | 2 / 3 | **0 / 2** | 2 / 2 |
| uploadDirectory | 2 / 3 | **0 / 2** | 2 / 2 |
| copyDirectory | 2 / 3 | **0 / 2** | 2 / 2 |
| copy | **0 / 2** | **0 / 2** | — |

- `SMBOperationDeadline.run(timeout: operationTimeout)` は `SMBee.swift` に 15 か所、`SMBClientAPI.swift` に 5 か所 (read・withReadStream・download)。`SMBClientAPI.swift` にはほかに `run(timeout: perFileTimeout)` が 2 か所ある (main が `grep -n` で数えた)
- ディレクトリの 3 操作で `SMBClient` が持つのは `perFileTimeout` (ファイル 1 本ごとの上限) だけ。全体の期限は facade が `SMBOperationDeadline.run` で包んで当てる
- docs/api-stability.md が `operationTimeout` を契約として書いているのは、`SMBClient` と `SMBee` の withReadStream・download と、`SMBClientSession` の同じ 2 つだけ (`grep -n operationTimeout docs/api-stability.md` の 5 行を読んだ)。facade の upload・delete・ディレクトリの操作の期限は文書に無い
- facade と `SMBClient` で signature が違うこと自体は docs/api-stability.md が契約として受け入れている。この issue が扱うのは、期限という方針の置き場が操作ごとに 2 つの層へ分かれている点と、copy にだけ期限が無い点

### 発火条件

1. `makeTransport` を渡す consumer が upload・delete・ディレクトリの転送に全体の上限を付けたいとき。今は呼び出し側で Task を cancel するしかなく、`SMBOperationDeadline.run` が行う「取り消しの後始末が終わってから `timedOut` を返す」扱いを自分で組むことになる
2. 期限の意味 (何を含めるか・後始末を待つか) を変えるとき。read 系は `SMBClient`、他は facade を直す必要があり、片方を直し忘れても build は通る
3. facade の `copy` を使う consumer は、サーバ側のコピーが長引いても全体の上限を付けられない (124 の `requestTimeout` が one-shot に入るまでは、応答 1 つの上限も無い)

## 対応方針

1. 期限を当てる層を `SMBClient` に揃える: upload・delete・downloadDirectory・uploadDirectory・copyDirectory・copy の `SMBClient` の overload に `operationTimeout` を足し、facade は渡すだけにする (read・withReadStream・download が今その形)
2. 公開 API の追加になる。足し方は docs/api-stability.md の既存の方法に合わせる: credential の overload は `operationTimeout: Duration? = nil` を足す。provider の overload は、既存の overload を残し、`operationTimeout` を必須の引数にした overload を別に足す (関数の値として参照している利用者の overload の解決を変えないため)
3. facade の `copy` に期限を足すかは 2 と同じ変更で決める (足さないなら、その理由を `SMBee.copy` の doc comment に書く)
4. ディレクトリの 3 操作は、`perFileTimeout` と `operationTimeout` の両方が `SMBClient` に並ぶ。両方を渡したときにどちらが先に切れるかを、今の facade の挙動のままにする (facade のテストを `SMBClient` の層へ写して確かめる)
5. 期限が `SMBClient` の層で働くことを、注入した sleeper のテストで確かめる (壁時計は使わない)。facade のテストは、期限が渡っていることだけを見る形に縮める
6. docs/api-stability.md の期限の段落に、期限を持つ操作の一覧を書く
7. 125 (本体の集約) と触る場所が重なる。125 を先に入れると overload の数が減るので、順番は 125 → 128 が安い

## 関連ファイル

- `Sources/SMBee/SMBee.swift`、`Sources/SMBee/SMBClientAPI.swift`、`Sources/SMBee/SMBOperationDeadline.swift`
- `docs/api-stability.md`: 期限の契約の段落

## 反証レビュー (2026-12-04、opus の read-only サブエージェント 1 体)

崩れた主張: 元の本文の表は「`SMBClient.downloadDirectory` / `uploadDirectory` は `SMBClient` の層で期限を持つ」としていたが、この 2 つが持つのは `perFileTimeout` だけで、全体の期限は facade にある。対応方針の「`downloadDirectory` / `uploadDirectory` と同じ形」というお手本も成り立たない。
main が overload を数え直して本文の全体を書き直した。数え直しで新しく分かったこと: 単一ファイルの `copy` は facade にも期限が無い。
崩せなかった主張: `SMBClient` の upload・copyDirectory・delete に `operationTimeout` が無い / transport の注入は `SMBClient` だけ。

## 進捗

- [x] 表を埋める (2026-12-04)
- [x] 公開 API の足し方を決める (対応方針 2・3)。2026-12-11: docs/api-stability.md の既存の足し方に合わせた。credential の overload は `operationTimeout: Duration? = nil` を `timeout` の後ろに、
  provider は `operationTimeout` を必須にした overload を別に足す (引数の並びは既存の download・withReadStream と同じく `makeTransport` の前)。facade の `copy` にも足した (credential・provider の両方)
- [x] 実装とテスト (2026-12-11、commit「api: SMBClient の upload・delete・copy・ディレクトリの 3 操作にも operationTimeout を足す (issue 128)」と、その反証レビューの指摘を直した次の commit)
  - `SMBClient`: credential の overload 8 本 (upload の data・fileURL・localFile、delete、copy、downloadDirectory、uploadDirectory、copyDirectory) が本体を `SMBOperationDeadline.run` で包む。provider の期限つきの overload を 9 本 (read を含む) 足した
  - `SMBee`: credential の overload は期限を `SMBClient` へ渡すだけ。provider の overload は資格情報の解決を含めるため、今のまま自分で包む (copy の provider だけは `SMBClient` の新しい overload に渡す)
  - テスト `SMBClientOperationTimeoutTests`: 9 操作 × 4 つの入口 (`SMBClient` の credential・provider、`SMBee` の credential・provider) に、台本の後は応答しない transport を当てて timedOut を確かめる。
    期限の sleeper は transport が止まるのを待つので壁時計に依らない。provider の入口は、資格情報の解決が終わらないときも timedOut になることを別に確かめる。期限を無視する入口は hang guard (10 秒) で落ちる
  - 変異 (Linux で red): `SMBClient.delete` の credential が期限を当てない / provider の `SMBClient.copy` が期限を当てない / `SMBee.delete` が期限を渡さない /
    `SMBee.upload(localFile:)` が期限を渡さない / `SMBee.copy` の provider が期限を渡さない / provider の `SMBClient.delete` が資格情報の解決だけを期限で包む。Linux の全体は 1239 本・0 failures
  - 対応方針 4 (`perFileTimeout` と `operationTimeout` の関係): facade の期限を `SMBClient` に移しただけで、包む範囲は前と同じ (反証レビューが確かめた)。両方を渡したときの先後を写すテストは足していない
  - 反証レビュー (opus 1 体): P1 なし。採った指摘: facade の素通しの入口 (upload の fileURL・localFile、copy) を落としても気づくテストが無い (P2) → 4 つの入口の表に広げた /
    provider のテストが資格情報の解決しか見ていない (P3) → 応答しないサーバの表に provider の入口も入れた / 引数の並びが download と違う (P3) → 揃えた。
    受け入れた指摘: credential の overload の引数を足したので、引数のラベルを全部書いた関数の参照 (`SMBClient.copy(host:port:...:makeTransport:)`) はコンパイルできなくなる (repo の中には 0 件)。docs/api-stability.md の credential の overload の足し方 (省略できる引数を足す) と同じ扱い
- [x] docs/api-stability.md (期限を持つ操作の一覧と、`SMBClient` の overload が `makeTransport` も取ること)。README の同じ段落も直した
