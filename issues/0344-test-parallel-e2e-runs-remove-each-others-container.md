# 0344 (test): 同じ Mac で E2E を 2 つ同時に回すと、後の方が前の container を消す

起票日: 2026-12-24

## 概要

`bin/e2e/container-samba.sh` は、始めと終わりに `container rm -f` で Samba の container を消す。
名前は、環境変数 `SMBEE_E2E_CONTAINER_NAME` を渡さなければいつも `smbee-samba-container-e2e`。
同じ Mac で 2 つ目を始めると、1 つ目の Samba が途中で消える。1 つ目は接続のエラーで落ちる。
この repo では、複数のセッションが並んで作業することがある。

## 名前を分けるだけでは足りない

host で client を動かす形では、port (`SMBEE_E2E_PORT`、渡さなければ 1445) も同じになる。
起動の待ちは `nc -z` で port を見るので、2 つ目の client が 1 つ目の Samba につながりうる。profile が違えば、別の設定の Samba でテストが通ったことになる。
port が重なったときに `container run` が失敗するかは確かめていない。

`SMBEE_E2E_CLIENT=linux-container` では container の IP につなぐので、port は重ならない。

## 対応方針

使用中なら、断って止める。

- 後始末 (`cleanup`) では、自分が起こした container だけを消す。今の `trap cleanup EXIT` は始めの確認より前にあり、名前だけで消す。このままだと、断って止まる run が、使用中の container を消してしまう
- container を起こすときに、script の pid と process の起動時刻を label に書く (`container run --label`)。
  `ps` の起動時刻は locale と timezone で書き方が変わるので、読むときも書くときも `LC_ALL=C TZ=UTC` を付ける
- 始めに同じ名前の container があれば label を読む。持ち主の process が生きていれば、持ち主の pid と避け方を出して止まる。避け方は、`SMBEE_E2E_CONTAINER_NAME`・`SMBEE_E2E_PORT` に別の値を渡すこと
- 持ち主が死んでいるか label が無ければ、今までどおり消して進む。強制終了した run の container は、次の run が片付ける
- `SMBEE_E2E_KEEP_CONTAINER=1` で残した container も、持ち主は終わっているので次の run が消す。今と同じ
- host で client を動かす形では、container を起こす前に port が開いているかも見る。開いていれば、別の Samba につながるので断る

採らない案

- 実行ごとに名前を分ける: 上のとおり port が重なる。強制終了した run の container も残り続ける
- `tmp/` に lock のファイルを置く: `tmp/` は worktree ごとに別なので、ほかの worktree の run が見えない
- 文書に環境変数を書くだけ: 渡し忘れると、今と同じことが起きる

## 受け入れ条件

- [ ] 持ち主が生きている container があると、断って止まる。その container は、止まった後も残っている。断る文に、持ち主の pid と避け方がある
- [ ] 持ち主が死んでいる container は、消して進む
- [ ] 名前が違って port だけが同じときも、断って止まる
- [ ] 上の 3 つを `bin/ci/test-e2e-launchers` の偽の `container` で確かめる
