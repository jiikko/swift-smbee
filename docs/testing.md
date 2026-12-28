# SMBee — テスト戦略

SMBee のテストは 3 tier。**ⓥ = 実装/運用前に要確認**。

## Tier 1: unit（primitive / framing vector）— CI 必須・サーバ不要

純粋ロジックを既知ベクタで固める。実 SMB サーバに依存しない。

- **crypto primitive**: MD4（RFC1320）/ HMAC-MD5・HMAC-SHA256（RFC2104）/ NIST GCM・GMAC / SHA-512
- **NTLMv2**: MS-NLMP / RFC の既知ベクタ（NTOWFv2 / NTProofStr / MIC）
- **SMB framing**: SMB2 packet header・各 command 構造の encode/decode round-trip /
  3.1.1 preauth integrity transcript fixture / SP800-108 KDF vector /
  TRANSFORM_HEADER round-trip / signed packet 検証 /
  **packet-level fixture**（pcap or 既存実装由来。primitive が通っても framing が正しいとは限らない）

性能退行テストは wall-clock time を pass/fail 条件にしない。CI やローカル環境の負荷差で揺れやすいため、
`InMemoryTransport` と synthetic SMB2 frame を使い、command count / streaming callback count / byte count を
計算量 proxy として固定する。ログは `PERF_METRIC <name> actual=.. expected=..` 形式にし、時間を出す場合も
補助情報 `PERF_INFO` に留める。

issue 010 M3 の reader / send-gate unit は `ControlledReceiveTransport` と
`InMemoryTransportMode.sendGatedWaitUntilClosed` を使う。受信件数・送信完了・scripted frame の到着など
具体的な event を待ち、test-only barrier（`SMBContinuationCountBarrier.waitForCount(_:)`・
`waitUntilCallCount(atLeast:)`）は壁時計の 60 秒で timeout して欠落 event を red にする。誰も `fireNext` しない
`ManualSMBSleeper` で timeout を数えると上限が来ない（issue 013。lint `no_unfired_manual_sleeper_timeout`）。
barrier の cancel と reset は保留中の continuation を drain する。これらの回帰テストでは実時間の
polling や protocol deadline を使わない。`awaitWithTimeout` は test 自体の hang guard としてのみ使う。
hang guard は task group で書かない。group は抜ける前に子の終わりを待つので、取り消しに応じない待ち
（`Task.value`）の前では timeout の後も戻らない。子を置いて戻る `smbIssue102AwaitWithTimeout` に寄せる。
テストの transport・clock・race などの部品に、取り消しで resume する待ちを書くときの決まり。
continuation を待ち手として登録し、`onCancel` で外して resume する形なら、登録と同じ lock の中で `Task.isCancelled` を見る。task が既に取り消されていると、`onCancel` は本体より先に走る。
そのときは、後から登録した待ち手を誰も resume しない（issue 013）。
取り消し済みなら、登録せずにその場で resume する。見る順は待ちが元から持っていた順を変えない。
数や勝者を待つ 4 つは、条件が満たされたか（`waitForSendCount` は close 済みかも）を先に見る。
`send`・`receive`・clock の `sleep` は、lock の中では取り消しを最初に見る（`send` はその前にフレームの検査と注入したエラーを見る）。
throw する待ちは `CancellationError` を投げ、throw しない待ちは条件を満たさないまま戻る（戻った後に条件を見直すのは呼び出し側）。
取り消し済みの task から呼んで戻ることは `testFixtureWaitsStartedInAnAlreadyCancelledTaskReturn` に足して確かめる。
手本はこのテストが呼ぶ待ち。lock の外の `Task.checkCancellation()` だけでは、検査と登録の間に届いた取り消しを取りこぼす。
`SMBActivationEvent.wait` はこの形にしていない。取り消し済みの task から呼ぶと取り消しでは戻らず `signal()` を待つ。credit grant のフックの中でその挙動に頼るテストがある（変えると 18 件が落ちた）。
新しい待ちの手本にしない。取り消しを無視して止めておくゲートが要るなら `SMBActivationUncancelledGate` を使う。
送信などを止めておき、テストが `releaseBlockedSend()` のような関数で放す部品では、「止まった」という合図を、放すものを登録するのと同じ lock の中で出す。
先に合図すると、放す関数が登録より先に呼ばれて何も放さず、送信が止まったままになる（issue 013）。

テストのクラスは `SMBeeTestCase` を継承する（lint `no_direct_xctestcase_subclass`）。上限は単体 120 秒、Samba を使うクラスは 600 秒。
1 本のテストが上限を超えたら、`invokeTest()` の見張りが process を終わらせる。
その前にテスト名と全 thread のスタック（macOS は `sample`、Linux は `lldb`）を出す。上限は待ちの 60 秒の backstop より長い。
そのため、ラベルつきの red が先に出る。見張るのは `invokeTest()`（setUp・テスト・tearDown）の間だけ。
最初のテストの前と最後のテストの後の止まりは対象外で、CI の `sample` と step timeout が残る。network performance のハーネスは
古い commit へ写して比べるため `XCTestCase` を直接継承し、見張りを持たない。デバッガでテストを止めるときは
`SMBEE_TEST_HANG_WATCHDOG=off` で見張りを外す。
ローカルの一時 dir が要るテストは `SMBeeTestCase.makeScratchDirectory()` を使う（名前に UUID が入り、テストの終わりに消える。issue 241）。
既存の手組みの `temporaryDirectory.appendingPathComponent(...)` は、そのテストを触るときに移す。

テスト基盤（fake transport・hang guard・見張り）そのものを確かめるクラスは `SMBTest…Tests` と名付け、本物の `SMBSession` や client を通るテストは置かない。
CI の stress の step（test.yml「Cancel and teardown bounded stress」）はこの名前で外す。製品の cancel / teardown の interleaving を繰り返すための step で、基盤の自己テストを 20 回回しても何も増えないため（issue 252）。各回の最上位 XCTest 集計で、選択された件数から skip を引いた実行件数が 100 を下回ると落ちる（`bin/ci/require-xctest-executed`。filter と skip が当たりすぎ・当たらなさすぎで 0 件のまま 20 回通るのを止める。issue 200）。
製品を通るテストを `SMBTest…Tests` に置くと、stress から気づかれずに外れる。

SMBSession の reader は、要求に MessageId を付けてから final を受けるまでの間だけ動き、idle 中は receive しない。
test transport は同時 receive 数、full-send gate、close 後の receive 解放を計測する。reader の受け渡しは
`SMBReaderTaskExitGate` と close の join の hook で順序を固定して検査する。Performance fixture
（`PerformanceInMemoryTransport`）は CI の regression gate で master と同じ条件で比べるため、master と同じ
同期 cursor のままにする。需要駆動の reader は、MessageId を付けた要求がある間だけ読むので、この fixture で先読みは起きない。
credit regression は READ を同時に発行して1 credit の grant だけで後続 request が1 credit charge / 64 KiB
payload に縮んで送信されることを wire bytes で確認する。送信後 cancel の tombstone が 80 件同時に残っても
接続が続き、最終応答の来ない tombstone は 1 件でも期限で session を閉じることを確認する。
先頭の読み取り（`readPrefix`・`withPrefixReadStream`）は、CLOSE の応答を待たずに戻る。戻った後に、送られた frame や要求を数えるテストは、
先に `waitForBackgroundClosesForTesting()` を待つ。待たないと、CLOSE が出る前に数えることがある。1 つの frame に CREATE と READ が入るので、
台本どおりに答えるサーバを書くときは、frame を `SMBTestWire.uncompounded` で要求に分ける（issue 067）。

## Tier 2: E2E（コンテナ上の SMB サーバ）— 本 repo のテスト範囲の主役

SMB サーバ（Samba）をコンテナで起動し、SMBee/`smbcli` でゴールデンパスを通す。
**「手動で macOS ファイル共有を立てる」依存を排し、E2E を再現可能にする。**

- **ローカル**: Apple container（macOS 26 の `container` CLI / Containerization framework, Apple silicon）
- **CI**: Docker（**Linux runner**。GHA: `.github/workflows/e2e.yml`、public repo で無料）

test code は共通（Samba を起動 → golden path）で、**起動手段だけ差し替える**。

> ⚠️ **CI(Docker/Linux) の前提**: Docker は Linux で動かす（macOS hosted runner では Docker 不可）。
> よって **SMBee が Linux でビルド/実行できる**必要がある。transport を渡さないと、macOS / Linux ともに
> `POSIXSocketTransport` を使う。macOS で `NWConnectionTransport` を使うには明示的に注入する
> （[architecture.md](architecture.md)）。`Network.framework` への依存は `#if canImport(Network)` で隔離する。

ゴールデンパス（probe → 認証 → 操作）:

```
probe   : NEGOTIATE 結果 (dialect/signing/contexts) が想定 (macOS mirror: 3.0.2 / signing required / contexts なし) か
shares  : IPC$ + SRVSVC NetrShareEnum で public share が列挙できるか（既存 SMBCredential による認証必須。
          guest/anonymous share discovery は未サポート）
ls      : QUERY_DIRECTORY
stat    : CREATE の応答の大きさと属性 (reparse point は tag の QUERY_INFO)
cat     : READ（full / range）。download sha256 を期待値と照合
put     : WRITE（streaming）
mkdir / rename / rm : SET_INFO / CREATE / disposition
```

E2E ハーネスの流れ（XCTest から driver 経由 ⓥ）:

1. `container run` で Samba イメージを起動（445 を expose、share + ユーザを用意）
2. 445 が listen するまで wait（probe で疎通確認）
3. ゴールデンパスを実行して assert
4. `container stop` / `rm` で確実に後始末（テスト失敗時も）

### ⚠️ サーバ実装差（重要・要確認 ⓥ）

- 対象サーバには **macOS SMBX / Windows SMB Server / Samba** を含めるが、自動 E2E は **Samba（Linux）**。各実装は別物。
- **signing/cipher の交渉差**: macOS SMBX は macOS 26.5.1 でも negotiated dialect が
  **0x0302 (SMB 3.0.2)** だった。SMB 3.0.2 は 3.1.1 negotiate contexts を返さず、
  signing/encryption は CMAC/CCM 系になる。
- PR/push E2E の `smb302-encrypted-required` は Samba を **SMB3_02 上限 + signing required + encryption required** に
  設定し、観測した SMBX 3.0.2 の交渉を模す。AES-CMAC / AES-128-CCM は通常、macOS では CommonCrypto、
  Linux では swift-crypto の CryptoExtras を使う（[architecture.md](architecture.md)）。
- PR/push E2E は 3.1.1 も検証する。CMAC の認証済み署名 smoke と、GCM での複数チャンクの暗号化 READ/WRITE を含む。
  CI の Samba (Ubuntu noble の 9.12 以降) は AES-128-GMAC の署名を外したので、3.1.1 の署名は CMAC で交渉される。GMAC は実サーバで通していない (issue 311)。
  `.github/workflows/samba-compat.yml` ではより広い互換 matrix を回す。Samba の 3.1.1 の成功は SMBX の 3.1.1 対応を示さない。
- したがって E2E（Samba）green ≠ macOS SMBX / Windows SMB Server 動作保証。**実サーバへの手動 smoke（Tier 3）を併用**する。

### CI 実行 — Docker / Linux runner

- CI は **`ubuntu-24.04-arm` + Docker で Samba を起動**して E2E（`.github/workflows/e2e.yml`、Swift 6.2）。
  ローカルは Apple container、CI は Docker、と起動手段を分ける。
- **前提（再掲）**: Linux で動かす以上、SMBee が Linux ビルド可能であること（上の transport 制約）。
- E2E テストは env gate（`SMBEE_E2E=1` + 接続情報 env）。未満足ならローカルの通常 `swift test` では skip。
- `.github/workflows/e2e.yml` は PR / push 用の代表 smoke。profile は
  `test/e2e/smb/smb302-encrypted-required.conf` を使い、macOS SMBX mirror として
  SMB 3.0.2 + signing mandatory + encryption required を維持する。
- `.github/workflows/e2e.yml` の API E2E matrix は `smb302-encrypted-required` を full scope で回し、
  `smb311-signing-required` は authenticated fast smoke、`smb311-encrypted-required` は
  ECHO/list を含む 2MiB 超の encrypted large-I/O smoke で回す。これにより PR / push でも
  3.1.1 の signing-only path (CMAC) と GCM encrypted path を最低 1 本ずつ通す。
  `smb311-cmac-signing` と `smb311-ccm-encrypted` は issue 116 の 2 つの経路（3.1.1 の CMAC 署名、
  CCM の transform）を、`smb311-aes256-encrypted` / `smb311-aes256-ccm-encrypted` は issue 117 の AES-256（GCM / CCM）の transform を、
  `smb311-signing-optional` は issue 164・165 の署名を必須にしないサーバーとの session を通す。手元で 1 つの profile を回す
  `bin/e2e/container-samba.sh`・`bin/linux-test e2e <profile>` は、`SMBEE_E2E_TEST_FILTER`・`SAMBA_BASE_IMAGE` を渡さなければ、この matrix の
  その profile の行の `test_filter`・`samba_base_image` を使う（`bin/e2e/ci-profile-value` が読む。matrix に行の無い profile は `SMBeeE2ETests` と
  `ubuntu:24.04`。issue 312）。`bin/e2e/smoke-all` も同じ行から読んで明示的に渡す（シェルに残った値は marker に届かない）。ただし `smb311-signing-required` だけは
  行の fast smoke より広い `SMBeeE2ETests` の全体を回す。profile が必ず通すテストは、どの profile も
  `test/e2e/required-tests/<profile>.txt` に書き、どれも 1 回 passed で skip されていないことを `bin/ci/require-xctest-passed` で確かめる。
  CI の job `e2e-api` とローカルの `bin/e2e/container-samba.sh` は同じ `bin/e2e/client-steps.sh` で probe・各 profile の suite・この確認を回す
  （CI は一覧の無い profile を失敗にする `SMBEE_E2E_REQUIRE_PROFILE_LIST=1` を渡し、smbcli の smoke は job `e2e-cli` に任せる）。
  そのため `bin/e2e/smoke-all` の marker は名指しのテストが通ったときだけ書かれる（issue 198）。
  必須テストの一部しか含まない filter で絞って `container-samba.sh` を単独で回すときは、`SMBEE_E2E_SKIP_REQUIRED_TESTS=1` でこの確認を飛ばす
  （`smoke-all` は 0 を渡すので、シェルに残った値は marker に届かない）。
- API E2E と compatibility matrix は `SMBOperationalCoverageE2ETests` も実行し、実サーバの
  allocation size・単一 read deadline と、先頭の読み取り（`readPrefix`）が CREATE と READ を 1 つのフレームで送ること（issue 067）を検証する。
  smb302-encrypted-required と smb311-signing-required では、Samba の手前の proxy で
  再起動を演じ、watch の再接続も検証する（issue 189。proxy は `SMBE2ERestartingProxy`）。この 2 つでは、先頭の読み取りの handle が
  （取り消した後に届いたものも）閉じること・ロックされた範囲の読み取りが `lockConflict` になることも検証する。API E2E はどの profile でも
  `SMBUnicodePathE2ETests` で Unicode path を回帰検証する（`SMBEE_E2E_SKIP_EXTRA_API_TESTS=1` のときだけ追加の suite を全部飛ばす）。
  `smb311-signing-required` では `SMBPathSeparatorE2ETests` で、結合文字の前の区切りを含む名前の署名つき CREATE に Samba がどう答えるかを測る
  （暗号化しない profile が要る。issue 103・288）。PR / push の primary profile はさらに `SMBeeSharedSessionRangedReadE2ETests`・
  `SMBeeOperationDeadlineE2ETests` を実行し、cancel 後の同一 session 再利用・期限つきの再帰の入口を回帰検証する。lock CLI は CLI smoke で検証する。
  これら追加の filter のテストも primary profile の一覧と `test/e2e/required-tests/supplemental.txt`（どの profile でも通る 2 本）で、
  1 回 passed したことを確かめる（issue 183）。
- E2E のクラス（`SMBEE_E2E` を読むか `requireE2E…` を呼ぶファイルのクラス）を足したら、CI の workflow・`bin/e2e`・`Makefile` の
  どれかの test filter に名前を書く。`swift test --filter` は部分一致なので、どの filter にも当たらないクラスはどこでも走らず、
  unit の経路の XCTSkip で緑のまま残る。`bin/ci/check-e2e-class-runners` が `test.yml` の `test-registration-coverage` job で落とす。
  push の前の `make lint` も続けてこれを回す（issue 183・258。fixture のテストは `bin/ci/test-check-e2e-class-runners`）。
- `.github/workflows/samba-compat.yml` は重い互換性 matrix。`workflow_dispatch` と週次 schedule で、
  distro-provided Samba、Swift 6.2、`test/e2e/smb/*.conf` profile の代表組み合わせを回す。段は e2e-api と同じ `bin/e2e/client-steps.sh` で、
  filter はどの profile でも `SMBeeE2ETests`、必須テストの一覧は `test/e2e/required-tests/compat/` から matrix の `required_list` で選ぶ。smbcli の smoke は回さない。
  client-steps.sh に寄せたので、古い Samba (ubuntu:22.04・debian:12) でも Unicode・profile ごとの追加の suite が走る (必須にしているのは一覧の 1 件と supplemental だけ)。
- schedule で起動する `samba-compat.yml`・`wire-stress-e2e.yml`・`swiftlint-analyze.yml` は、自分の workflow の file を変えた master への push でも走る
  (issue 236)。`samba-compat.yml` は、段の中身の `bin/e2e/client-steps.sh` と `test/e2e/required-tests/compat/` を変えた push でも走る。
  `bin/ci/verify-agent-push` はこの run を待たないので、これらを変えたら `gh run list --workflow <file> --event push` で結果を見る。
- SwiftLint は、`test.yml` の job `build-test` の step「Verify SwiftLint has no warnings…」が `make lint` で warning まで落とす。
  analyzer の規則は `bin/ci/lint-analyze` が回す（クリーン build 1 回の後、規則とファイルの組を `SMBEE_LINT_ANALYZE_JOBS` の枠で順に回す。
  issue 278。組の分け方の自己テストは `bin/ci/test-lint-analyze-shards`）。push と pull request では規則ごとに job が違う（issue 328）。
  - unused_declaration: `test.yml` の job `swiftlint-analyze`（Linux の container）が全部のファイルに当てる。
  - unused_import: 同じ `build-test` の最後の step が、変わったファイルだけに当てる（pull request は base から、master への push は Test が最後に
    成功した push の commit から）。Linux では回さない。Swift 6.2.4 の Linux の sourcekitd がいくつかのテストのファイルで毎回落ちるため。
  - 毎日の schedule の `swiftlint-analyze.yml`（macOS）が、両方を全部のファイルに当てる。ほかのファイルの変更で使われなくなった import と、
    `#if canImport(Network)` のような macOS 専用のブランチの中の未使用の宣言、`#if os(Linux)` の中からしか使わない宣言（macOS では未使用に見える）は、ここで初めて見つかる。
    共有の宣言を macOS 専用のコードだけが使う形は、逆に Linux の job が未使用と報告する。
  `bin/ci/verify-agent-push` は schedule の run を待たないので、落ちたら `gh run list --workflow swiftlint-analyze.yml --event schedule` で見る。
- CI の docker image は最初の `docker run` の前に `bin/ci/docker-pull-retry` で取得する（registry の一時的な
  通信失敗を再試行する。既に在る image は取得しない）。新しく image を使う job / script を足したら同じ形で取得する。
- SwiftPM の依存（GitHub の release から取る SwiftLintBinary など）は、各 job / container の最初の swift コマンドの前に
  `bin/ci/swiftpm-resolve-then [command...]` で取得する（`bin/ci/prewarm-swiftpm-artifacts` を 15 秒おきに最大 3 回。キャッシュの
  ディレクトリを先に作る）。新しく swift を動かす job を足したら同じ形にする。resolve は `--force-resolved-versions` を付けて打つので、
  `Package.swift` を満たさない `Package.resolved` は書き直されずに落ちる（issue 231。`swift package resolve` を打って `Package.resolved` を commit する）。
- workflow の `run` で出力を `| tee` に通すなら、その step に `shell: bash` を書く（GitHub は `shell:` の無い step を pipefail の無い
  `bash -e` で起こすので、`swift test` の失敗が `tee` の終了コード 0 で消える）。`set +e` と `${PIPESTATUS[0]}` で取り出す step にも書く
  （`${PIPESTATUS[0]}` は直前の pipe しか守らず、後ろの `if ! grep … | tee -a …` は pipefail が無いと常に成功する）。
  `bin/ci/check-workflow-tee-status` が `test.yml` の `workflow-tee-status` job で落とす（issue 196。fixture のテストは `bin/ci/test-workflow-tee-status`）。
- シェルスクリプトと workflow の `run` では、パイプの後段に入力を読み切らずに終わるコマンド（`grep -q` / `--quiet` / `-m N`、`head`）を
  置かない。`set -o pipefail` の下では、前段が書いている途中なら SIGPIPE で死んでパイプ全体が rc 141 になり、出力がパイプのバッファを
  超えた日にだけ判定を誤る。`grep … >/dev/null`・`sed -n 1p` に置き換える。変数を流しているなら here-string（`grep -q … <<<"$v"`）で
  パイプを無くせるが、bash だけの構文で、末尾に改行を足す（変数が空のとき `-qv`・`-q '^$'` の判定が逆になる）。
  `bin/ci/check-pipefail-early-exit` が `make lint` と `test.yml` の `pipefail-early-exit` job で落とす（issue 0317。fixture のテストは
  `bin/ci/test-check-pipefail-early-exit`）。読むのは git が追跡するファイルで、pipefail の有無は問わない（source される lib と、後から
  `shell: bash` が付く step があるため）。シェルスクリプトか `run` を足す・変えるときに、`git add` してから単独で回せる。
  heredoc の本文（テストが書き出す fake のスクリプト）、`| { head -n 1; }` のような group・関数の中の後段、`sed q`・`awk … exit`・`read` は
  検出しない。workflow では、`shell:` が bash / sh でない step と、block scalar でも 1 行でもない `run:` を読まず、その行と件数を
  `not read` として出力する（一覧は `--help`）。
- Linux の Swift のバージョンは 2 通りで決まる。unit・ASan・coverage の job は `.swift-version` を読み、E2E・samba-compat・wire-stress・
  network の性能の job は workflow に `swift_version: "6.2"` / `SWIFT_VERSION: '6.2'` と直に書く。**`.swift-version` を上げるときは、直書きも
  同じ commit で上げる**。食い違うと `bin/ci/check-swift-version-pins` が `make lint` と `test.yml` の `workflow-swift-version` job で落とす
  （issue 232。fixture のテストは `bin/ci/test-check-swift-version-pins`）。image は tag（`swift:6.2`）で引き、digest で固定するのは
  resource の性能の計測（`bin/ci/swift-image`）だけ。tag の中の patch の更新はそのまま入る。
- `test.yml` で swift を build・test する macOS の job（`build-test`・`macos15-build-test`・`macos-tsan`）は、checkout の直後に
  `bin/ci/select-xcode-for-swift-version` を通す。runner の Swift が `.swift-version` を満たせば、何も切り替えない。
  満たさなければ、満たす Xcode のうち最も新しいもの（名前に beta・RC・release candidate を含むものを除く）を選ぶ。
  選んだ後に、切り替わったことを確かめる。
  unit test は `bin/ci/macos-unit-tests` で回す。`swift test --skip SMBeeE2ETests` に、480 秒の見張りとテストごとの上限
  （指定しなければ 4 秒）を付けたもの。最も遅いテストは macos-26 で 2.3 秒、macos-15 で 2.2 秒かかる。
  `macos15-build-test` は、宣言した最低バージョンの macOS 15 で build と unit test を回す。
  macOS 15 の OS の Concurrency runtime でだけ落ちる形が見つかったため（issue 245）。
  この job は `--same-minor` で `.swift-version` と同じ major.minor の Swift を選ぶ（image に新しい Xcode が入っても 6.2 系で build し続ける）。
  macOS 15 で落ちたテストを調べるときは `macos15-probe.yml` を dispatch する。`test_filter` で suite を絞り、`lldb_test` で 1 本を lldb の下で走らせてスタックを出す
  （`gh workflow run macos15-probe.yml --ref master -f lldb_test=SMBeeTests.<Class>/<test>`）。
- 資源の寿命（issue 094）は 4 つで見る。
  - 公開 API の `connect` から作った session と transport が、close・close なしの解放・取り消し・connect の失敗の後に解放されること:
    `SMBeeResourceLifecycleTests`（unit）。session や transport を捕まえる Task・closure を足したら、まずここを見る。
  - resume されずに捨てられた continuation: `bin/ci/check-no-leaked-continuation <swift test の log>`。テストは通ったまま runtime の警告が
    1 行出るだけなので、`bin/ci/macos-unit-tests` の最後と、`build-test` の取り消しの stress の各回でログを調べる。
  - 開いた `FileHandle` を次の行の `defer` で閉じること: SwiftLint `file_handle_closed_by_defer`。
  - `smbcli` の漏れ: `bin/e2e/smbcli-leak-smoke.sh`（Linux だけ）。ASan 付きの `smbcli` で `smbcli-smoke.sh` を流し、終了時の LeakSanitizer の
    報告を集める。CI では `e2e.yml` の `e2e-cli-leaks` job が `--advisory` で回し、漏れは run の warning の注記になる（job は緑のまま）。
    報告は漏れの一部しか拾わないので、報告が無いことを漏れが無い根拠にしない。unit を LeakSanitizer で回さないのは、
    Linux の XCTest 自身が残す分に埋もれるため。
- テストクラスを新しい基底クラスに載せる（`SMBeeTestCase` を継承しない中間の基底を足す）なら、`scripts/check-test-discovery.sh` の
  `TEST_CLASS_BASES` に足す。足さないと、そのクラスのファイルは「テストメソッドがあるのにテストクラスが無い」で
  `test.yml` の `test-registration-coverage` job が落ちる（issue 197）。スクリプトを変えたら `bin/ci/test-check-test-discovery`
  （一覧を `LIST_INPUT` で渡す fixture のテスト。同じ job の最初の step）を回す。

### ローカル実行 — Apple container / macOS

macOS で CI の E2E に近い条件を再現する場合は Apple の `container` CLI を使う。
この repo では `bin/e2e/container-samba.sh` が次をまとめて実行する。
コンテナ内の init 本文の正本は `test/e2e/container-init.sh` で、CI (`test/e2e/start-samba-ci.sh`) とローカルの両方がこれを読み込む。
2 本の launcher が同じに実装していた host 側の処理 (config path の解決、init の読み込みと guard、readiness の retry envelope) は
`test/e2e/launcher-common.sh` にあり、両方が source する。readiness の判定条件・teardown・起動コマンドは runtime ごとに違うので各 launcher に残す。
launcher か必須のテストの一覧 (`test/e2e/required-tests/`) を変えたら `bin/ci/test-e2e-launchers` (fake runtime の回帰テスト。CI では `test.yml` の `e2e-launchers` job) を回す。
CI の full scope は `bin/ci/require-xctest-passed` で `testReadRangesAround4GiBBoundary` が 1 回 passed したことまで確かめる
(`swift test` は XCTSkip や filter の空振りでも exit 0 になるため)。

1. `ubuntu:24.04` コンテナを起動し、`apt-get install samba` で CI と同じ distro Samba を入れる。
2. `test/e2e/smb/smb302-encrypted-required.conf` を `/etc/samba/smb.conf` に配置する。
3. `127.0.0.1:1445 -> container:445` で Samba を公開する。
4. CI と同じ順序で `smbcli probe`、primary API suite、operational / Unicode / shared-session
   cancellation suite、`smbcli` smoke を実行する。
5. 成功/失敗にかかわらずコンテナを削除する。

初回だけ `container system start` が kernel download / setup の確認を出すことがある。
対話セットアップを終えた後、以下を実行する。

```sh
bin/e2e/container-samba.sh
```

主な環境変数:

```sh
SMBEE_E2E_PORT=1446 bin/e2e/container-samba.sh
SMBEE_E2E_KEEP_CONTAINER=1 bin/e2e/container-samba.sh
SAMBA_CONFIG=test/e2e/smb/smb311-encrypted-required.conf \
  SMBEE_E2E_PROFILE=smb311-encrypted-required bin/e2e/container-samba.sh
```

同じ Mac で 2 本を同時に回すときは、片方に `SMBEE_E2E_CONTAINER_NAME` と `SMBEE_E2E_PORT` を 2 つとも渡す
(`SMBEE_E2E_CLIENT=linux-container` は container の IP につなぐので、名前だけでよい)。

```sh
SMBEE_E2E_CONTAINER_NAME=smbee-e2e-2 SMBEE_E2E_PORT=1446 bin/e2e/container-samba.sh
```

名前が同じなら、後から起こした run は、先の run の pid を出して止まる。port だけが同じなら、`container run` が `Address already in use` で止まる。
run は始めに名前を取り、終わるまで持つ (`bin/e2e/container-name.sh`)。`bin/e2e/smoke-all` は、3 つの profile が終わるまで持つ。
どの run も持っていない名前の container は、前の run の残りとして、次の run が消してから始める。
出た pid のプロセスが居ないのに止まるときは、その run の launcher か client が残っている。`lsof ~/Library/Caches/smbee-e2e/<名前>.lock` で、残っているプロセスが分かる。
同じ checkout で `make smoke` を 2 本回すなら、log のファイルも `SMBEE_SMOKE_LOG` で分ける。

SMB 3.1.1 の NEGOTIATE だけをローカルで確認する場合:

```sh
SAMBA_CONFIG=test/e2e/smb/smb311-encrypted-required.conf \
SMBEE_E2E_PROFILE=smb311-encrypted-required \
SMBEE_E2E_TEST_FILTER=SMBeeE2ETests.testProbeNegotiatesExpectedProfile \
SMBEE_E2E_SKIP_EXTRA_API_TESTS=1 \
SMBEE_E2E_SKIP_CLI_SMOKE=1 \
bin/e2e/container-samba.sh
```

SMB 3.1.1 の authenticated fast smoke をローカルで確認する場合:

```sh
SAMBA_CONFIG=test/e2e/smb/smb311-encrypted-required.conf \
SMBEE_E2E_PROFILE=smb311-encrypted-required \
SMBEE_E2E_TEST_FILTER=SMBeeE2ETests.testAuthenticatedFastSmoke \
SMBEE_E2E_SKIP_CLI_SMOKE=1 \
bin/e2e/container-samba.sh
```

#### Xcode の無い Mac では `bin/linux-test` で回す

Xcode が無い (Command Line Tools だけの) Mac では、test の target を macOS で build できない (XCTest が無い)。
unit と E2E は `bin/linux-test` で Linux の swift の container (`bin/ci/swift-image`) に回させる (issue 270)。使い方は `bin/linux-test --help`。

```sh
bin/linux-test unit                                   # 全部 (E2E は SMBEE_E2E が無いと自分で skip。--skip は付けない: issue 316)
bin/linux-test unit --filter SMBWatchReconnectBackoffTests
bin/linux-test e2e smb311-signing-required            # container-samba.sh の工程を Linux の client で (filter は e2e-api の行の fast smoke)
bin/linux-test smoke                                  # smoke-all の 3 profile を Linux の client で (マーカーは書かない)
bin/linux-test instructions origin/master             # READ と WRITE の命令の数を比べる (下の「命令の数を commit どうしで比べる」)
```

- E2E は `bin/e2e/container-samba.sh` に `SMBEE_E2E_CLIENT=linux-container` を渡したものと同じで、client の工程 (`bin/e2e/client-steps.sh`) を container の中で回す。
  Samba はホストの port に出さず、container の IP で繋ぐ (ホストで build した client は Apple container の IP へ届かない)
- `smoke` はマーカーを書かない。マーカーは macOS の client の暗号の経路が実サーバと照合されたことを証明するもので、Linux の client はその経路を通らない。
  マーカーを作れるのは macOS の client で回す `bin/e2e/smoke-all` (`make smoke`) だけ。マーカーが無いと、`Sources/SMBee` を変えた push は
  pre-push のゲートが止める (止めずに push する指定は CLAUDE.md の `SMBEE_SKIP_E2E_GATE=1`)
- 依存はホストで resolve してホストの artifact の cache を埋め、container には読み取り専用で mount する (SwiftLint の artifact を取り直さない)。
  build は container の中の scratch path で毎回クリーン build。build の最中に tree を書き換えると落ちる
- `unit`・`e2e`・`smoke`・`instructions` の出力は `tmp/linux-test/` に残り、最後に `swift test` ごとの集計 (`instructions` には無い)・rc・log のパスを出す
- `e2e smb422-reparse` は、`bin/e2e/smoke-all` がこの profile に渡す値 (image・filter・skip) を環境変数で渡す。渡さないと必須のテストの照合で落ちる

`SMBEE_E2E_KEEP_CONTAINER=1` で残した container は、次の run が消すので、片付けなくてよい。先に消すなら、同じ名前の run が
動いていないとき (`lsof` が何も出さない) だけにする:

```sh
lsof ~/Library/Caches/smbee-e2e/smbee-samba-container-e2e.lock || container rm -f smbee-samba-container-e2e
```

wire を細かく見る場合:

```sh
SMBEE_TRACE_WIRE=1 SMBEE_TRACE_WIRE_FULL=1 \
  SMB_PASSWORD=smbee .build/debug/smbcli shares smb://smbee@127.0.0.1:1445
```

### GitHub Actions での container CLI

GitHub Actions の E2E は引き続き `ubuntu-24.04-arm` + Docker を使う。
Apple `container` CLI は macOS 上で Linux container を動かす仕組みだが、GitHub-hosted macOS runner で
常に使える CI 前提にはしていない。

- runner image に `container` CLI がプリインストールされている保証がない。
- `brew install container` できても、初回の `container system start` は kernel download / system service setup を伴う。
- GitHub-hosted macOS runner は仮想化された環境で、Linux container 用 runtime を安定して動かす前提にしにくい。
- public repo では Samba E2E は Linux runner + Docker のほうが速く、安定し、ログも取りやすい。

そのため Apple container はローカル再現用、CI は Docker/Linux runner という分担にする。

Samba profile:

- `smb302-encrypted-required`: PR 必須代表。SMB 3.0.2 / signing mandatory / encryption required。同じ directory を `read only = yes` で出す `[readonly]` share も持つ（書き込み権限を求めない操作の E2E。issue 177）。
- `smb302-signing-required`: SMB 3.0.2 / signing mandatory / encryption off。AES-CMAC signing-only 経路の検証用（issue 097 の実転送計測でも使う）。
- `smb302-max-trans-32k`: `smb302-encrypted-required` に `smb2 max trans = 32768` を足したもの。QUERY_DIRECTORY / QUERY_INFO / CHANGE_NOTIFY の出力の長さを交渉した MaxTransactSize に収めることの検証用（Samba は超えた要求を `INVALID_PARAMETER` で断る。issue 179）。
- `smb311-signing-required`: SMB 3.1.1 / signing mandatory / encryption off。signing-only 経路の検証用 (Samba が GMAC を外したので CMAC。issue 311)。
- `smb311-encrypted-required`: SMB 3.1.1 / signing mandatory / encryption required。GCM transform 経路の検証用。
- `smb311-cmac-signing`: SMB 3.1.1 / signing mandatory / encryption off / `server smb3 signing algorithms = AES-128-CMAC`（Samba 4.15 以降）。3.1.1 の CMAC 署名を実サーバーで検証する（暗号化した応答は署名を検証しないので暗号化は off）。署名の context を返さないサーバーは Samba では作れない（共通の署名アルゴリズムが無いと Samba 4.19 は NEGOTIATE を `INVALID_PARAMETER` で拒否する）ので、その経路は unit だけで見ている。
  `aio read size = 0` で READ を同期に読ませているので、1 つのフレームで送った CREATE と READ に 1 つのフレームで答える（ほかの profile は 2 つに分けて答える。issue 067）。
- `smb311-ccm-encrypted`: SMB 3.1.1 / signing mandatory / encryption required / `server smb3 encryption algorithms = AES-128-CCM`（Samba 4.15 以降）。3.1.1 の CCM transform 経路の検証用。上と同じ `aio read size = 0` を持つ。
- `smb311-aes256-encrypted`: SMB 3.1.1 / signing mandatory / encryption required / `server smb3 encryption algorithms = AES-256-GCM`（Samba 4.15 以降）。32 byte の鍵（KDF の L=256）で Samba と鍵が一致することの検証用。
- `smb311-aes256-ccm-encrypted`: 上と同じで、cipher を `AES-256-CCM` だけにしたもの。32 byte の鍵と 11 byte の nonce の CCM を実サーバと照合する。
- `smb311-signing-optional`: SMB 3.1.1 / signing auto（要求しない）/ encryption off / `map to guest = Bad User`。
  署名した要求への応答を Samba が SIGNING_REQUIRED なしでも署名すること（issue 165）と、未知のユーザーを guest に
  写した接続を 3.1.1 でも断ること（issue 164）を `SMBSessionProtectionE2ETests` で確かめる。`.anonymous` は
  `[guest]` share に 3.1.1 で入れることも同じクラスで見る。`guest` profile（3.0.2、signing auto）でも、guest の断りと、
  資格情報つきの鍵のある session で応答が全部署名されること（ECHO・エラーの status・LOCK を含む）を同じテストで回す。
- `guest`: SMB 3.0.2 / signing auto / encryption off / `map to guest = Bad User`。匿名の session は鍵を持たず署名できないので、署名を必須にしない。
  `SMBeeE2ETests.testGuestAnonymousSmoke` と `SMBSessionProtectionE2ETests` を回す。
- `msdfs`: SMB 3.0.2 / signing mandatory / encryption required / `host msdfs = yes` と `msdfs root = yes` の `[dfsroot]` share。
  DFS の referral を `SMBDfsReferralE2ETests` で確かめる。
- `smb422-reparse`: SMB 3.0.2 / signing mandatory / encryption required。Samba 4.22 の reparse point を返すため、Samba の image を
  `debian:13-slim`（`SAMBA_BASE_IMAGE`）にする。`SMBReparsePointE2ETests` を回す。

## Tier 3: 手動 smoke（実サーバ）— リリース前

**macOS のファイル共有（SMBX）** と **Windows SMB Server** に対し `smbcli probe` + ゴールデンパスを
手動で 1 周。Tier 2 の Samba では拾えない実サーバ固有挙動（交渉値・quirk）を確認する。
「自発実行はビルドまで、実行はユーザー」運用に乗せる。

共通の手動 smoke は `bin/e2e/smoke-real-server.sh` を使う。

```sh
swift build --product smbcli
SMB_PASSWORD='...' bin/e2e/smoke-real-server.sh smb://user@host/share
```

結果は [compatibility-matrix.md](compatibility-matrix.md) に記録する。smoke は基本的な
file operation に加えて、authenticated ECHO、byte-range lock、CHANGE_NOTIFY で作成した
ファイル名が10秒以内に通知されることも確認する。`SMBEE_SMOKE_REPORT` を指定すると、
成功・失敗、終了コード、最終step、client/server metadata、NEGOTIATE JSONをMarkdownへ
保存できる。passwordはreportへ保存しない。
GitHub Actions の `windows-latest` は将来 Windows SMB Server host として使える候補だが、
現状の SMBee client は POSIX/Darwin/Linux transport 前提なので、Windows runner 上で直接 client E2E を
回すには Windows transport 対応を先に入れる。

## Push 後の performance regression 確認

`Performance` workflow はcurrentと直前のsuccessful masterを同じjob・同じrunner上で交互に20ペア
（current 20回 + reference 20回）測定する。ペア内の実行順もAB/BAと交互にする。時間経過によるrunner負荷のdriftを片側だけに寄せず、中央値、
MAD / min-maxに加えて、ペアごとの比率の幾何平均、deterministic bootstrap 95%信頼区間、両側sign-flip
permutation testのHolm補正p値をjob summaryへ出す。これによりhosted runner間のCPU世代差と、連続した
片側測定による時間順序のbiasをperformance差として誤検出しにくくする。

- read/write throughput: 15%超の低下
- user CPU: 25%超の増加
- system CPU: hosted-runnerでの揺れが大きいためobserve-only

gateは実用上の閾値を超え、かつ10ペア以上でHolm補正後 `p < 0.05` の退行をfailureにする。10ペア未満の
manual runでは統計的検出力が不足するため、従来の実用閾値だけを使うsafeguardへfallbackする。測った回数が両側で違うか、
値に0があってペアごとの効果を計算できないときも、同じsafeguardを使う。有意差だけで
改善と判断せず、effect sizeと95% CIを必ず併記する。

p 値を読む前に、表の右端の `Same code` を見る。測るコードが両側で同じだった過去の run の、効果の大きさの最大を出している。
その run でも 16 本のうち 6 本に `p < 0.05` の行があり、読み取りの速さは最大で 3.45% 動いた（2026-12-17〜12-23）。
p 値は 1 つの run の中の揺れから計算する。コードが同じでも run ごとに片側へ偏るので、p 値はその偏りも差に数える
（偏りの原因は分かっていない。issue 0329）。

- `inside`: 変更のせいとは言えない。無関係とも言えないので、速さと user CPU を確かめたいときは次の節の命令の数で比べる
- `outside`: 変更の証拠にはまだならない。記録が 16 本なら、コードが同じ run でも、1 つの行では 17 回に 1 回、6 行のどこかでは
  3 回に 1 回ほど出る。速さと user CPU は、命令の数で比べる。system CPU の差は命令の数に出ないので、
  `reference_sha` を渡した dispatch で測り直す
- `no record`: 比べられる記録が無い。workload か組の数を変えたなら、`bin/ci/record-same-code-performance` で run を記録し直す
  （使い方は `--help`）。変えていないなら、値に 0 があるか、測った回数が両側で違うか、記録のファイルを読めていない
  （読めない理由は stderr に出る）

メモリは前の master と比べない（issue 0331）。測っている `max_rss_kb` は、`swift test` が計測のプロセスを起こした時点までの `swift test` の
最大値（約 130 MiB）から始まる。計測のプロセスが使うのは多くて 90 MiB ほどで、130 MiB を超えるまで値は動かない。
転送のメモリは、malloc が貸し出している量を読む次の 2 つで見る。

- Test の job の `SMBTransferMemoryTests`: 署名つきの 64 MiB の READ (`withReadStream`) と WRITE (chunk を渡す `upload`) を、1 MiB ずつ流す。
  転送の間の増え方が 32 MiB に届くか、転送の後、session がまだある間に 4 MiB 以上残っていると落ちる。配列を渡す `upload` は、転送の後だけを見る
- Performance の job の計測: 署名つきの READ (`withReadStream`) を 200 回、WRITE (`upload(path:data:)`) を 70 回流した後に、
  計測の前より 4 MiB 以上多く残っていると落ちる。1 回ごとに session を作り直すので、session より長く残る漏れと、手放すのが遅れて重なった session が見える。
  log に出るのは、最後の session の後片付けを待つ前の量

どちらも、暗号化・ソケット・手元のファイルを扱うコードは通らない。

記録は `bin/ci/same-code-performance.jsonl` にある。gate の判定には使わない。

artifactにはcurrent/reference双方のraw logとJSONLを
保存し、同じpaired analysisを後から再現可能にする。

reference の build は SwiftPM の build の cache から戻し、前の run が同じ reference の commit を build していたら
`bin/ci/performance-build-marker` の印でそれを写して build を飛ばす（issue 287）。

Swift image、runner OS/arch、CPU model/count、workloadが一致しない場合は誤判定を避けるためgateをskipし、
summaryに理由を表示する。この場合、performance-sensitiveな修正は比較可能なrunを取り直すまで改善確認済みと
扱わない。まとまった修正やtransport / codec / crypto / read-write pathの変更では、push後にworkflowの完了、
job summary、20ペアの中央値、effect size、95% CI、spreadを確認し、run URLとbefore/afterを作業結果へ記録する。

### 命令の数を commit どうしで比べる

`bin/linux-test instructions <比べる commit>` は、今の作業ツリーと指定の commit を Release で build し、READ と WRITE の転送が
実行した命令の数を valgrind で数えて比べる。差の大きい関数も出す（issue 0329）。10〜15 分かかる。

- 使う場面: 転送の 1 回ごとに通るコードを変えたとき（値の置き場・型・呼び出しの段数を含む）。push の前に比べる
- 数えるのは、Performance の resource 計測が時間を測る区間だけ（SMB 3.0.2・署名あり・暗号化なし・メモリ上の transport）。
  暗号化・ソケット・手元のファイルのコードを変えたときは、差が無くても影響が無いとは言えない
- 同じコードを 3 回 build して数えた差は、最大で READ 0.003%・WRITE 0.007% だった（2026-12-23）。所要は数 % 動くので、
  小さな増え方は所要の比較では見えない
- 命令の数が増えても、その割合だけ遅くなるとは限らない。減っても、速くなった証拠にはならない。速さは Performance の run の所要で言う

### Performance はテストを Release で build する

Performance の 2 つの計測はテストの target 全体を Release で build する。resource 計測は
`bin/ci/resource-performance-container` の `swift test -c release`、network 計測は `performance.yml` の
`swift test -c release --filter SMBeeNetworkPerformanceE2ETests`。`make test`・Test workflow・E2E は debug だけを
build する。`#if DEBUG` の中にしか無い production の関数 (`…ForTesting` の一部) をテストが guard 無しで
呼ぶと、Performance だけが compile error で落ちる。`make test` と Test は緑のまま通る (done/106 の 988bcba、
188 の dece707)。そのため次の形にしている (255):

- `Sources` の private / fileprivate でない宣言は `#if DEBUG` の外に置く。debug でだけ持つ storage (hook・数え上げ) を触る
  行だけを宣言の中で `#if DEBUG` に入れ、`#else` は `preconditionFailure` か何もしない形にする。`#if DEBUG` と `#else` に
  同じ宣言を 1 つずつ置く形も採らない (字面で対を照合すると、属性・型・`async` の違いを取りこぼす)。
  `SMBDebugOnlyDeclarationTests` が `Sources/*` の `#if DEBUG` の中を読み、private でない宣言を挙げて落ちる
- テストには `#if DEBUG` も `#if !DEBUG` も書かない (SwiftLint `no_debug_only_tests`。`#if !DEBUG` の `#else` は debug でだけ
  compile される)。build の構成で分けたいテストは `_isDebugAssertConfiguration()` を読む
- テストの target は Release で compile できるが、Release で全部が通るとは限らない。debug でだけ持つ hook・数え上げの中身は
  Release では `preconditionFailure` で止まり、`setExecutionObserverForTesting` などは何もしない (observer を待つテストは
  Release では時間切れで落ちる)。Performance の suite からは呼ばない
- 検査が見ないもの: 関数の中の `#if DEBUG` で宣言した local を外で使う形と、同じファイルの private な debug 専用の宣言を
  `#if DEBUG` の外で使う形、`DEBUG` 以外の `-D` の条件。前の 2 つは Sources を `swift build -c release` すると
  compile error になるが、push の前の検査 (`make test`・pre-push) はこれを回さない。**Sources の `#if DEBUG` を書き換えたら、
  push の前に macOS で `swift build -c release` を回す** (XCTest は要らない。回さなければ今までどおり push の後の Performance で
  落ちる)。`#if !DEBUG` の中 (Release にだけ在る) の private でない宣言も同じく挙げる。読めない形 (`DEBUG` を他の条件と
  組み合わせた `#if`・行の途中の `#if` / `#else` / `#endif`・`#if` の分岐をまたいで開いたままの括弧・一部の build にしか無い
  属性や修飾子 (`@inline` など compile のしかただけを変える属性は除く)・宣言と結び付けられない `{` の中の `#if DEBUG`・
  閉じないコメントや文字列・regex literal・改行の無い `\r`) は推測せず `unsupported` として落ちる。`/…/` の regex literal は
  文字列やコメントの始まりと読み違えることがあり、拾えない形が残る (issue 255「検出しないもの」)
- scanner そのもののテスト (`SMBDebugOnlyDeclarationScannerSelfTests`) は `make test` が外し、`make test-self` と
  Test workflow が回す。scanner を変えたら `make test-self` も回す
- 手元で確かめるときは repo の root から Linux container で回す。filter に関係なくテストの target 全体が
  Release で build される (`<suite>` は `SMBeePerformanceRegressionTests` など):

  ```sh
  container run --rm -m 8G -c 8 -v "$PWD:/workspace" -w /workspace "$(bin/ci/swift-image)" \
    bash -c "swift test -c release --scratch-path /tmp/rel --filter <suite>"
  ```

  build だけなら `swift build -c release --build-tests -Xswiftc -enable-testing`。`-enable-testing` が無いと
  `@testable import` が「not compiled for testing」で通らない

## Test workflow の手動起動（red の実証）

`Test` workflow は `workflow_dispatch` を持つので、テストが本当に赤くなることを実証したいときに
**意図的に赤い commit を master へ push する必要はない**。

```sh
gh workflow run test.yml --ref <ref>
gh run list --workflow test.yml --event workflow_dispatch --limit 5 \
  --json url,headBranch,status,conclusion
```

`--ref` に指定する **ref 側の `test.yml` にも `workflow_dispatch` が要る**。実測 2026-09-08:
`workflow_dispatch` を持たない既存 branch を指定すると
`HTTP 422: Workflow does not have 'workflow_dispatch' trigger` で拒否された。赤の実証用の
ブランチは `workflow_dispatch` を持つ master から切ること。

`concurrency` group は `test-${{ github.ref }}` なので、**master へ dispatch すると進行中の
push run を cancel する**。push 直後に `bin/ci/verify-agent-push` で検証している最中は master へ
dispatch しない。

## まとめ

| Tier | 対象 | CI | 役割 |
|------|------|----|----|
| 1 unit | なし（vector/fixture） | ✅ 必須 | ロジック・framing の正しさ |
| 2 E2E | Samba コンテナ（ローカル=Apple container / CI=Docker on Linux） | ✅（e2e.yml。master への push と PR） | 再現可能なゴールデンパス回帰 |
| 3 smoke | 実 macOS SMBX / Windows SMB Server | 手動 | 実サーバの最終確認 |
