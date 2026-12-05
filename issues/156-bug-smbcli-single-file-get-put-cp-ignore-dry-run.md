# 156 bug: smbcli の単一ファイルの get / put / cp が --dry-run を受け付けて使わず、実際に転送する

起票日: 2026-12-05
関連: [163](163-chore-entry-parity-audit-low-findings-and-rejections.md)

## 概要

`smbcli get`・`put`・`cp` は `--dry-run` を受け付けるが、`dryRun` を読むのは `if recursive` の枝の中だけ (`Sources/smbcli/SMBCLI.swift` の `Get.run`・`Put.run`・`Copy.run`)。
`-r` を付けずに `--dry-run` を付けると、エラーも警告も出ずに、実際に download・upload・copy が走る (宛先が在れば上書きする)。
`rm` は再帰でないときも `dryRun` をライブラリの `delete` に渡すので、同じ flag が入口によって働いたり働かなかったりする。
4 つのサブコマンドの `--dry-run` の help は同じ文 (`Show planned recursive actions without modifying destinations`) で、再帰の計画と書いている。docs/smbcli-json.md も再帰の文脈でしか書いていない。ただし `-r` なしの指定を断る検査は無く (`validate()` も ArgumentParser の検査も無い)、help の文は再帰でなくても働く `rm` とも合っていない。

2026-12-05 の entry-parity 監査 (forge Minimum+) の発見 (N2)。2 体が報告し (high 1・medium 1)、反証の担当が high に揃えた。
main が `grep -n dryRun Sources/smbcli/SMBCLI.swift` と `Get.run` の再帰でない枝 (`SMBee.download(… overwrite: !noOverwrite …)` に `dryRun` が無い) を読んで確かめた。実行では確かめていない。

## 詳細

### 発火条件

`smbcli get --dry-run smb://host/share/a.txt ./a.txt` (`-r` なし)。計画だけを見るつもりの利用者のローカルの `a.txt` が上書きされる。`put` ではリモートのファイルが上書きされる。`cp` は `--replace` のとき上書きし、無ければ新しいファイルを作る。silent。

### 同じ形の option

`-r` が無いと読まれない option はほかにもある (監査のエージェントの読み): `--include`・`--exclude`・`--skip-existing`・`--continue-on-error`。これらは無視されても書き込みの結果を増やさない (転送されるファイルは指定した 1 つ) ので、重さは `--dry-run` と違う。

## 決定 (2026-12-05 ユーザー)

- 案 A (`-r` が無いのに `--dry-run` があれば ValidationError で断る) を採る

## 対応方針

直し方は 2 つあり、ユーザーの判断が要る。

- 案 A: `-r` が無いのに `--dry-run` があれば ValidationError で断る。何が起きるか: 今は実行される呼び出しがエラーになる。失うもの: `--dry-run` を付けたまま単一ファイルを転送している script が止まる (今は flag が働いていないので、止まる方が安全)
- 案 B: 単一ファイルにも dry-run を実装する (計画の 1 行を出して転送しない)。何が起きるか: `rm` の再帰でない dry-run と揃う。失うもの: ライブラリの単一ファイルの API に `dryRun` を足すか、CLI の中で計画の行を組むことになる (後者は判断を CLI に置く形)

推奨は案 A (断る)。どちらの案でも:
1. 断る・実装するの判定は 1 つの関数に置き、`Get`・`Put`・`Copy` それぞれの `validate()` から呼ぶ (`dryRun` は各サブコマンドが自分の `@Flag` で持つので、`rm` には及ばない)。help の文も実際の挙動に合わせて直す (`rm` の文を含む)
2. 監査の中で出た構造の案: `run()` の中で再帰の値を `-r` のときだけ non-nil になる 1 つの値にまとめてから分岐する (単一ファイルの枝から再帰の option が見えなくなる)。163 の「構造の案」に記録した
3. `--include` などを断るか警告にするかは、`--dry-run` と分けて決める
4. テスト: `SMBCLIBatchTests` に、`-r` なしの `--dry-run` の parse (案 A) か、transport に書き込みの要求が出ないこと (案 B) を置く

`Sources/SMBee` を変えない (案 A) なら smoke は要らない。

## 進捗

- [ ] 案 A / B の判断 (ユーザー)
- [ ] 修正とテスト
