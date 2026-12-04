# 135 cleanup: SMBUnsentRequestRecord の actor を本番が使わず、テストだけが使う

起票日: 2026-12-04
関連: [121-refactor-smbsession-state-collaborators.md](121-refactor-smbsession-state-collaborators.md), [done/106-feat-unsent-request-retirement-primitive.md](done/106-feat-unsent-request-retirement-primitive.md), [done/119-refactor-split-smbclient-and-test-monoliths.md](done/119-refactor-split-smbclient-and-test-monoliths.md)

## 概要

`Sources/SMBee/SMBUnsentRequestRecord.swift` の `actor SMBUnsentRequestRecord` は、`Sources` の中では自分のファイルにしか名前が出ない。
使うのは `Tests/SMBeeTests/SMBWireDiagnosticsTests.swift` だけ (`SMBUnsentRequestRecord(` が 17 か所)。
このテストが検査するのは本番のコードが呼ばない actor の遷移で、本番の record (`SMBSessionActiveRequestRecord` と `SMBSession` の遷移) が退行しても落ちない。

2026-12-04 の responsibility 監査 (forge Minimum+) の発見。main が `grep -rln 'SMBUnsentRequestRecord\b' Sources Tests` (2 ファイル) と `grep -c 'SMBUnsentRequestRecord('` (17) で確かめた。
grep は型を解決しないので、消す前に `make lint-analyze` (unused_declaration) でも確かめる。

## 詳細

- 同じファイルにある `SMBRequestIdentity` などは本番が使う。消す対象は actor と、actor だけが使う型 (`SMBOneShotCreditRefundToken`・`SMBRequestRefundOwner`・`SMBRequestRetirementEffectOwner`・`SMBRequestAcknowledgementState`・`SMBRequestAcknowledgementSnapshot`)。反証レビュー (opus) が型ごとに数え、どれも `Sources` の中の参照は自分のファイルだけだった。
  `SMBRequestRecordSnapshot` は消さない (`SMBClient.swift` の `postAuthRequestRecordSnapshotForTesting` が使う。main が grep で確かめた)
- `SMBUnsentRequestActivationTests` は本番の経路を試している (監査のエージェントの判定)。名前が似ているが、消す対象ではない。
  done/119 は、このファイルが `SMBUnsentRequestActivationTests.swift` と「1対1 に対応する」と書いていて、この判定と合わない。対応方針 2 のときに中身を読んで確かめる
- done/119 の Phase 2a は、このファイルを「独立した状態型・actor の分離」として作った。actor が本番に接続されていないことは 119 に書かれていない

### 発火条件

未送信の要求の後片付け (credit の返金・ack の後の receipt) を本番で変えたとき、`SMBWireDiagnosticsTests` の 17 か所は緑のまま通る。
テストがあるので守られていると読み違える。

## 対応方針

1. done/106 を読み、この actor を後の milestone で本番に接続する計画が残っていないかを確かめる (反証レビューの grep では見当たらなかった。done/106 が「production は未接続」と書くのは準備の段 (lease など) の方)。残っていれば、この issue は「接続する」か「計画を取り下げる」かの判断に変わる
2. `SMBWireDiagnosticsTests` の 17 か所を 1 つずつ読み、主張を本番の record に向け直すか、本番の側に同じ主張のテストが既にあれば消す。
   消す前に、そのテストだけが捕まえる本番の壊し方を当て、残るテストが落ちることを確かめる (落ちなければ向け直す)
3. actor と、actor だけが使う型を消す。`make lint-analyze` を回す
4. 消す前後で `SMB2CreditWindow` の coverage を比べる (このテストだけが通していた返金・shrink の行があれば、床を割る。未確認)
5. 失ったカバレッジがあれば、この issue に書く

## 進捗

- [ ] done/106 の計画の確認
- [ ] 17 か所の向け直し・削除
- [ ] actor の削除と lint-analyze
