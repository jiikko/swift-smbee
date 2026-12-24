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
起票のときは、port が重なったときに `container run` が失敗するかを確かめていなかった。結果は下の「確かめたこと」に書いた。

`SMBEE_E2E_CLIENT=linux-container` では container の IP につなぐので、port は重ならない。

## 対応方針

使用中なら、断って止める。run は始めに container の名前を lock で取り、終わるまで持つ (`bin/e2e/container-name.sh`)。

- lock は、名前ごとのファイル `~/Library/Caches/smbee-e2e/<名前>.lock` に掛ける。取れなければ、持っている run の pid と避け方を出して止まる。container には触らない
- 名前を取れたら、同じ名前の container は終わった run の残りだと言える。今までどおり、消してから始める
- run のプロセスが全部終わると、kernel が lock を外す。強制終了しても lock は残らない。launcher だけが止まり、client が走り続けている間は外れない
- `bin/e2e/smoke-all` は、3 つの profile の間ずっと名前を持つ。profile ごとの launcher は、その lock を引き継ぐ
- `make smoke` の `bin/e2e/smoke-agent` も、log のファイルを開く前に名前を取る
- port だけが同じときは、`container run` の失敗で止まる。port の確認は足さない
- lock は `python3` の `flock` で掛ける。macOS の `/usr/bin/lockf` に fd を渡す形は、古い macOS で使えない。Apple の shell_cmds-319.0.1 の man にはあり、309.120.3 には無い

### 起票のときの案から変えた理由

起票のときは、container の label に launcher の pid と起動時刻を書き、次の run が始めに照らすと決めていた。
実装して反証レビューに出すと、次の 2 つが見つかった。

- label を読んでから名前で消すまでの間に、別の run が同じ名前の container を起こせる。その container を消してしまう
- `smoke-all` では、持ち主が profile ごとの launcher になる。profile の切れ目で名前が空き、先に始めた smoke が 6 回中 1 回、3 つ目の profile で断られた

どちらも、確認を足しても隙間が狭くなるだけで残る。先に名前を取る形なら、隙間が無い。

### 採らない案

- 実行ごとに名前を分ける: 上のとおり port が重なる。強制終了した run の container も残り続ける
- `tmp/` に lock のファイルを置く: `tmp/` は worktree ごとに別なので、ほかの worktree の run が見えない。`TMPDIR` も run ごとに違うことがある
- 文書に環境変数を書くだけ: 渡し忘れると、今と同じことが起きる
- dotfiles の `serial-run` や `lockman` で並べる: dotfiles の無い Mac では並ばない
- 終わりに、container が自分のものかを確かめる: lock を持っている間は入れ替わらない。変更前の launcher を相手にするときだけ意味がある
- 終わりに lock のファイルを消す: 消した後に始めた run は新しいファイルに lock を掛けるので、古いファイルの lock を持つ run と並んでしまう

### 受け入れた残り

- この変更より前の checkout の launcher は、lock を見ない。同じ Mac で並べると、今までどおり消し合う
- run の途中で `~/Library/Caches/smbee-e2e/` を消すと、次の run は新しいファイルに lock を掛けて進み、動いている container を消す。消されたのが smoke の途中なら、その smoke も次の profile で止まる (`could not lock …`)
- `linux-container` の client は、VM の中で動く。ホストのプロセスが全部強制終了されると、lock は外れる。VM の中の client は最後まで動く (小さい container で確かめた。stdout に 8 MB を書き続けても止まらない)。次の run は、その client がつないでいる Samba を消して始める

## 確かめたこと (2026-12-24〜25)

本物の `container` (1.5.0) で確かめた。client だけ、port につないで待つ短いものに替えた。
結果は、lock の処理を最後に直した後で測ったもの。

| 場面 | 結果 |
|---|---|
| 1 本目の client が走っている間に 2 本目を始める | 2 本目は、1 本目の pid を出して rc=1。1 本目は最後まで通った |
| 名前だけを変えて、同じ port で始める | `container run` が `Address already in use (errno: 48)` で失敗し、rc=1 |
| launcher だけを強制終了し、client は走らせておく | 2 秒おきに 3 回始めて、3 回とも rc=1。client が終わると、次の run が残った container を消して最後まで通った |
| `SMBEE_E2E_KEEP_CONTAINER=1` で container を残す | 次の run が消して、最後まで通った |
| container が残っている状態で、2 本を同時に始める (5 回) | 毎回、1 本だけが最後まで通った。もう 1 本は断られた |

- 名前が同じ `container run` は rc=1 (`already exists`)。無い container への `container rm -f` も rc=1
- 0.0.0.0 で待つ別のプロセスが同じ port にいても、127.0.0.1 への接続は 10 回とも自分の container に届いた
- 本物の client でも、`bin/linux-test e2e smb302-encrypted-required` が rc=0 で通った
- `bin/ci/test-e2e-launchers` に 8 つのシナリオを足した。75 シナリオは 3 回続けて通った
- lock とその使い方をわざと 23 通りに壊すと、どれも足した検査が落ちた

## 反証レビュー (2026-12-24〜25、opus)

### 1 本目 (label を照らす案)

指摘は 15 件。14 件を解消し、1 件は上の「受け入れた残り」に入れた。

| 指摘 | 扱い |
|---|---|
| label を読んでから消すまでの間に、動いている container を消す (P1) | lock に変えて解消 |
| label の無い container は、動いていても消す (P1)。変更前の launcher が起こしたもの | 上の「受け入れた残り」 |
| `smoke-all` の profile の切れ目で名前が空く | `smoke-all` が名前を持つ |
| 先に終わった run の container を消せないと、始められない | 消すときの失敗は、元のとおり無視する |
| locale の違い・終了処理の残ったプロセス・`container inspect` の失敗・linux-container の label・0.0.0.0 の説明 (5 件) | 照らす処理が無くなり、該当しない |
| 断られた run の後始末が「残した」と出す | 断られた run は、後始末まで進まない |
| 始めの削除から `-f` を外しても、テストが通る | 足したシナリオが、引数まで照らす |
| テストが一時領域に log を残す | 作る場所をテストの dir に変えた。macOS の `mktemp -d` は `TMPDIR` を見ないので、1 度目の直しでは残っていた |
| `make smoke` の画面に、断った理由が出ない | 断る文を `ERROR: ` で始めた |
| 案内の pid だけを止めると、client が残る | client が終わるまで、名前は空かない。残ったプロセスの調べ方を `docs/testing.md` に書いた |
| 文書が、port だけが同じときと smoke を説明していない | 書き足した |

### 2 本目 (lock の形)

同じ名前の 2 本が両方とも進む形は、見つからなかった。指摘は 9 件。8 件を直し、1 件は上の「受け入れた残り」に入れた。

| 指摘 | 扱い |
|---|---|
| 断られた 2 本目の `make smoke` が、1 本目の log を空にする | `smoke-agent` が、log を開く前に名前を取る |
| `docs/testing.md` の後始末のコマンドが、同じ名前で始めた別の run の container を消す | 次の run が消すので要らないと書いた。先に消すときのコマンドは、`lsof` で確かめてから消す形にした |
| 終わりの削除の前に lock を放しても、テストが通る | 1 本目が削除している間に 2 本目を始めるシナリオを足した |
| 壊しても落ちない所が、ほかに 4 つある | 別の名前の run を横で回す・本物の launcher を `smoke-all` から起こす・前の run の pid が残ったファイルで始める・名前を渡さずに始める、の 4 つを足した |
| fd 9 が別のファイルのとき、そのファイルに lock を掛けて進む | lock のファイルと同じかを確かめる |
| ほぼ同時に始めると、断る文の pid が空か、前の run のものになる | lock を取った直後に、同じ `python3` の中で書く |
| テストが macOS の一時領域に log を残す | 上の表の同じ項 |
| 「残っているのは client だけ」という文書の説明が、smoke では違う | launcher も残ると書いた |
| run の途中で lock のファイルを消すと、守りが外れる | 上の「受け入れた残り」 |

壊せなかった点

- 2 本を同時に始める形を 120 回試しても、両方が進んだ回は無い
- TERM・HUP・Ctrl-C で止めると container は消え、KILL では残る。どの場合も、プロセスが全部終わると名前が空く
- `swift build`・`swift run`・`swift test` の後に、fd 9 を持ったまま残るプロセスは無い (Command Line Tools で確かめた。Xcode では見ていない)

### 3 本目 (2 本目の後に直した所)

指摘は 4 件で、どれも直した。

| 指摘 | 扱い |
|---|---|
| `SMBEE_SMOKE_LOG` を export したシェルでテストを回すと、そのファイルを上書きして落ちる | テストの始めに、呼び出し元の変数を外す |
| 2 つのシナリオが、2 本目の rc だけを見る。別の理由で落ちても通る | 断る文も照らす |
| 「受け入れた残り」に、smoke 自身が止まる場合が無い | 書き足した |
| 「足したシナリオが落ちた」の 1 つは、前からあるシナリオに足した検査だった | 「足した検査」に直した |

壊せなかった点 (偽の `container` を使った)

- 始めと終わりを 40 秒間ぶつけ続けると、59 本が通り、1,143 本が断られた。client が重なった例も、使用中の container を消した例も無い
- run のプロセスの一部をでたらめに強制終了した 40 回では、lock を持つプロセスが残れば断られ、残らなければ次の run が進んだ

### 4 本目 (3 本目の後に直した所)

指摘は 2 件で、どちらも測り直した。実装の指摘は無い。

| 指摘 | 扱い |
|---|---|
| 「確かめたこと」の表は、lock の処理を最後に直す前に測った値 | 最後の形で測り直した。5 つとも結果は同じ |
| 「VM の中の client は最後まで動く」を、stdout に書き続けない container でしか確かめていない | 書き続ける container でも、最後まで動いた |

- `SMBEE_` で始まる変数などを 20 個あまり export したシェルで回しても、75 シナリオは通る (bash 5.3 と 3.2)
- その変数を外すテストの始めの行を消しても、CI では気づけない。CI の job は、このテストに変数を渡していない

## 受け入れ条件

- [x] 名前を使っている run があると、断って止まる。その container は、止まった後も残っている。断る文に、その run の pid と避け方がある
- [x] 終わった run が残した container は、消して進む
- [x] 名前が違って port だけが同じときも止まる
- [x] 上の 3 つを `bin/ci/test-e2e-launchers` の偽の `container` で確かめる
