# SMBee — 開発の流れ

pure-Swift SMB2/3 client。プロトコル正本は [docs/smb-protocol.md](docs/smb-protocol.md) /
[docs/architecture.md](docs/architecture.md)、テスト戦略正本は [docs/testing.md](docs/testing.md)、
実装 TODO は [todo2.md](todo2.md)。ここには「触ったときに必ず踏む手順」だけを置く。

## 「issue」= `issues/` 配下の Markdown（GitHub Issues ではない）

このリポジトリで **issue と言えば `issues/*.md`** を指す。番号（例: 「005」「issue 003」）も
`issues/005-*.md` のファイル名先頭の連番のこと。315 より後の番号はファイル名が 4 桁なので、「issue 316」は
`issues/0316-*.md` を探す。GitHub Issues は運用していないので、
`gh issue` / GitHub MCP の issue 系ツールで探さない（0 件しか返らない）。

- 一覧・検索: `ls issues/`、`grep -ril "<keyword>" issues/`
- 完了した issue は `issues/done/` へ移す。
- 新規 issue も `issues/<連番>-<種別>-<slug>.md` として **リポジトリ内に** 作る。

## push後のCI確認（Codex/Claude共通・必須）

pushしたら、完了報告前に必ず次を実行し、終了コード0を確認する。

```sh
bin/ci/verify-agent-push <full-commit-sha>
```

Test / E2E / Performanceを並行して待ち、失敗jobとlog要点を自動表示する。成功時は20ペア測定、
AB/BA順序、regression gate、raw artifact、統計再計算も検証する。どれかが失敗・skipした場合は
完了扱いにしない。Performanceだけを再検証する低レベルコマンドは
`bin/ci/verify-agent-performance`。canonical policyは
[docs/agent-performance-verification.md](docs/agent-performance-verification.md)。

🚨 **連続してpushするなら、verifyは最後のtipに対して1回だけ実行する。** workflowは
`cancel-in-progress`で前のrunを取り消すため、中間commitに対してverifyを走らせると
**検証対象のrunが後続pushに消される**（docsだけのcommitでも起きる）。commitを積む予定が
あるなら、積み終わってからverifyする。`issues/`だけのpushはTest / E2E / Performanceを起動しない
（取り消しも起きない）。そのcommitのverifyは、直近のコードを含む祖先のrunと`Issues` workflowで判定される。

- `samba-compat.yml`・`wire-stress-e2e.yml`・`swiftlint-analyze.yml`（samba-compat は `bin/e2e/client-steps.sh`・`test/e2e/required-tests/compat/` も）を変えたら、
  push で起動したその run も見る（verifyは待たない。docs/testing.md）。
- 必須のjobが落ちたら、落ちたstepとjobのlogを読み、作業の範囲内なら直してpushし、置き換えのrunを確かめる。
- 大きな変更と、SMBのtransport・framing・codec・署名・暗号・read/writeの経路・性能のテスト・性能のCIを
  触る変更では、push後にPerformanceのjobのsummaryとlogを読む。
- 性能を変える・改善するための作業で完了と言えるのは、runのURLを記録し、
  同じrunnerで交互に測った今のcommitと前のmasterの20ペアの中央値を比べた後。効果量・95%信頼区間・
  Holmで補正したp-value・ばらつきを報告し、1つの生の値やp-valueだけで改善と言わない。
  表の`Same code`が`inside`の差は、変更のせいと言わない（測るコードが同じrunでも出た大きさ。読み方はdocs/testing.md）。
- 転送の1回ごとに通るコードを変えたら（値の置き場・型の変更を含む）、pushの前に`bin/linux-test instructions origin/master`で
  命令の数を比べる。所要の比較では揺れに隠れる増え方が見える。数えるのは署名だけの転送で、暗号化・ソケット・
  手元のファイルのコードには使えない。
- push時の性能のregression gateは必須。緑にする目的でしきい値を緩めたり迂回したりしない。runnerの情報を
  比べられずにgateがskipされたら、性能は確かめていないと書き、比べられる測定を回してから完了と言う。

## 実装を変更したら smoke E2E を回す（最重要）

**production の wire 挙動（`Sources/SMBee/` の codec / crypto / session / transport など）を変更したら、
unit だけで済ませず container Samba に対する E2E smoke を実行する。** unit は `InMemoryTransport` +
synthetic frame なので「自分のエンコードを自分でデコードして通る」型の退行を取りこぼす
（実サーバが `INVALID_PARAMETER` を返す類）。実サーバ照合は smoke でしか担保できない。

```sh
make test                           # 1. まず unit（サーバ不要・必須）。swift build → swift test --skip SMBeeE2ETests (CI の macOS と同じ。検査の道具の自己テストだけ外す)
bin/e2e/container-samba.sh          # 2. production を触ったら container Samba E2E smoke
```

`make test` は dotfiles の serial-run (重いコマンドの待ち列。既定はこの repo の中で 1 本ずつ、`SERIAL_RUN_SCOPE=machine` ならマシン全体) に並んでから走る。dotfiles が無い機械では並ばずにそのまま走る。
外すときは `SERIAL_RUN_MAKE_DISABLE=1 make test`。

Swift のファイルを変えたら push の前に `make lint` も回す（CI の job `build-test` の step `Verify SwiftLint has no warnings…` と同じコマンドで、warning も落とす。
`make test` の build tool plugin の lint は `--strict` を渡さないので warning では止まらない。Xcode の無い Mac では
`TOOLCHAIN_DIR=/Library/Developer/CommandLineTools make lint`）。`make lint` は続けて `bin/ci/check-e2e-class-runners`（E2E のクラスが
どこかの runner の filter に名前を書かれているか）と `bin/ci/check-swift-version-pins`（workflow に直に書いた Swift のバージョンが
`.swift-version` と同じか）も回すので、test filter を持つ runner（`.github/workflows`・`bin/e2e`・`Makefile`）だけを変えた push と、
`.swift-version` を変える push の前にも回す。最後に `bin/ci/check-pipefail-early-exit`（シェルスクリプトと workflow の `run` で、パイプの後段に
`grep -q` / `grep -m` / `head` を置いていないか。issue 0317）も回す。シェルスクリプトか workflow の `run` だけを変えたときは、これを単独で回せば足りる
（1 秒かからない。新しいスクリプトは `git add` してから。直し方は `--help`）。custom rule を足す・regex や included / excluded を変えたら、
`test/swiftlint-custom-rules/` の fixture も直して `make test-lint-rules` を回す（lint の設定の自己テスト。`make lint` には入れず、CI の
job `build-test` が毎回回す）。`make lint-analyze` は別の検査で、片方では代えられない。

関数・型・import を置き換えたり消したりしたら（参照だけを消して宣言が未使用になったときも）`make lint-analyze` も回す（unused_declaration /
unused_import。`swift build` の lint plugin では走らない analyzer rules。CI では unused_declaration を Linux の job `swiftlint-analyze`、
unused_import を `build-test` が、同じ入口で回す。issue 328）。クリーン build は 1 回で、そのログを使って規則・ファイルの組を CPU の数の枠（`SMBEE_LINT_ANALYZE_JOBS`）で順に回す（issue 278）。
各組の一覧は `bin/ci/lint-analyze --list-units` で確認できる。

SMB 3.0.2 encrypted、SMB 3.1.1 signing、Samba 4.22 reparseの3プロファイルをまとめて検証し、
push 前ゲート用マーカーを作るには `bin/e2e/smoke-all`（または
`make smoke`）を実行する。初回だけ `make setup-hooks` でリポジトリ管理の pre-push フックを有効化する。
`make smoke`は進捗と結果だけを表示し、完全ログを`tmp/e2e-smoke-latest.log`へ保存する。
wire logを端末へ全量表示したい場合だけ`make smoke-verbose`を使う。
`SMBEE_SKIP_E2E_GATE=1 git push` は緊急時の明示的なスキップに使える。
マーカーは `Sources/SMBee` の subtree hash に紐づくため、docs / test だけの後続 commit では
無効化されない。ただし smoke は committed tree を証明するので **wire 変更は commit してから
smoke を回す**（`Sources/SMBee` が dirty だと smoke-all が拒否する。profile の filter と Samba のイメージを読む
`.github/workflows/e2e.yml` が dirty のときも拒否する。issue 312）。

`bin/e2e/container-samba.sh` は container 起動 → `smbcli probe` → `swift test --filter SMBeeE2ETests`
→ `smbcli` smoke → 後始末までを 1 発で回す。主な env（既定は SMB 3.0.2 encrypted-required profile）:

```sh
SMBEE_E2E_CONTAINER_NAME=smbee-e2e-2 SMBEE_E2E_PORT=1446 bin/e2e/container-samba.sh   # 別の run と同時に回す（2 つとも渡す）
SMBEE_E2E_KEEP_CONTAINER=1 bin/e2e/container-samba.sh                 # 失敗調査用に残す
# profile を替えるときは 2 つとも渡す（SMBEE_E2E_PROFILE が期待値・test filter・必須テストの一覧を決める）
SAMBA_CONFIG=test/e2e/smb/smb311-encrypted-required.conf \
  SMBEE_E2E_PROFILE=smb311-encrypted-required bin/e2e/container-samba.sh
```

profile の使い分け・SMB 3.1.1 だけ確認する起動例・wire trace は [docs/testing.md](docs/testing.md)
「ローカル実行 — Apple container / macOS」が正本。

Xcode の無い Mac (test の target を macOS で build できない) では、unit も E2E も `bin/linux-test unit` / `bin/linux-test e2e <profile>` /
`bin/linux-test smoke` で Linux の container に回させる。`smoke` は push 前ゲートのマーカーを書かない (macOS の暗号の経路を通らないため)。

> ⚠️ **この Mac に Docker Desktop / colima / podman は無い。探さない・入れない。**
> コンテナは常に Apple の `container` CLI (`brew install container`)。`docker` コマンドが
> 見つからないのは正常であり、Docker をインストールする方向に進まないこと (2026-07-17 指摘)。

### 変更したら「その箇所をどうカバーするか」を必ず検討する

コードを変更したら、**変更した箇所の退行を捕まえるテストを追加できないか**を毎回検討する。
機能追加・バグ修正だけで終わらせず、次のどれでカバーするか（または「不要」の理由）を明示する:

- **unit / regression test**: 変更したロジック・codec・境界の退行を synthetic に固定する
  （例: perf 契約は `SMBeePerformanceRegressionTests`、wire は fixture）。
- **E2E test**: 実サーバでしか出ない挙動（negotiate 結果・署名/暗号・実 status）は
  `Tests/SMBeeTests/SMBeeE2ETests.swift` に足し、`bin/e2e/container-samba.sh` で回す。
- 該当 profile が無ければ `test/e2e/smb/*.conf` を足すことも検討する。

「テストで守れない変更」だと判断したら、その理由を PR / commit に一行残す。

`#if DEBUG` と `…ForTesting` を触るとき: `Sources` の private でない宣言は `#if DEBUG` の外に置き、中身
(debug でだけ持つ storage を触る行) だけを `#if DEBUG` に入れて `#else` は `preconditionFailure` か何もしない形にする。テストには `#if DEBUG` も
`#if !DEBUG` も書かない。Performance はテストを `-c release` で build するので、debug でしか無い宣言をテストが呼ぶと `make test` が緑でも
push の後に落ちる。`SMBDebugOnlyDeclarationTests` と SwiftLint `no_debug_only_tests` が止める。Sources の `#if DEBUG` を
書き換えたら push の前に `swift build -c release` も回す (検査が見ない形がある)。詳細は
docs/testing.md「Performance はテストを Release で build する」。

### smoke が要る変更 / 要らない変更

- **要る**: CREATE/READ/WRITE/QUERY_*/SET_INFO 等の codec、署名（CMAC/GMAC）、暗号（CCM/GCM）、
  SESSION_SETUP / NTLM、transform header、negotiate、session/transport の挙動変更。依存の更新 (`Package.swift` の依存・
  `Package.resolved`。dependabot の swift の PR も含む): macOS の暗号の経路が実サーバと照合されるのは smoke だけ。smoke の印は
  `Sources/SMBee` の subtree の hash に結び付くので、`Package.resolved` だけを変えても古い印が有効なまま残る。手で回す (issue 231)。
- **要らない（unit で十分）**: test 追加のみ、docs、CI yaml、CLI の文言、コメント。
  例: perf-regression test（issue 003）は production 非変更なので smoke 不要。

## container の初回セットアップ（1 回だけ・対話）

ローカルは Apple の `container` CLI（`brew install container`）を使う。**初回だけ
`container system start` が kernel download を対話で聞いてくる**。非対話（エージェント）では
完了できないので、未セットアップなら人間が一度だけ実行する:

```sh
container system start   # 推奨 kernel の install に y と答える（初回のみ）
```

これを終える前は `bin/e2e/container-samba.sh` が
`container system start failed. Complete container first-run setup, then retry.` で止まる。

## CI とローカルの分担

- **ローカル**: Apple `container`（macOS / Apple silicon）。CI と同じ distro Samba・同じ順序を再現する。
- **CI**: Docker + Linux runner（`.github/workflows/`）。macOS runner では Docker を使わない。
  → SMBee が **Linux でビルド/実行できる**こと（`Network.framework` は `NWConnectionTransport` の
  `#if canImport(Network)` に閉じ込める）を壊さない。
- 実サーバ（macOS SMBX / Windows）に対する手動 smoke はリリース前の Tier 3。自発実行はビルドまで、
  実行はユーザーに委ねる。

## commit 粒度

このリポジトリは submodule。commit したら親（my-products）参照 bump 前に **submodule リモートへ push**
する運用（親側 `.claude/rules/submodule-workflow.md`）。1 マイルストーン = 1 commit。
