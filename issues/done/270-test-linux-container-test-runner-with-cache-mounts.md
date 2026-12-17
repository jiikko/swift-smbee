# 270 (test): 手元で Linux の container にテストを回させる道具を 1 本にし、SwiftPM の artifact の cache を mount する

起票日: 2026-12-17

## 概要

Xcode の無い Mac では、テストの target を macOS で build できない (XCTest が無い)。そのため unit と E2E の確認は、毎回 Apple `container` で
Linux の swift のイメージを起こし、`container run …` を手で組んで回している。組み方を覚えている人しか回せず、cache の mount を忘れると止まる。
1 本の道具 (`bin/` の下のスクリプトか Makefile の target) にまとめ、SwiftPM の artifact の cache の mount を入れる。

[266](266-retro-issue-batch-audit-follow-ups-2026-12-17.md) の 3 から切り出した (ユーザー指示 2026-12-17「3 は issue にして」)。
266 の 3 は unit の道具だったが、E2E も同じ問題 (artifact の download・container の IP へ届かない) を踏み、手組みのまま照合を落とした (下の「踏んだこと 5」) ので、ここで一緒に扱う。

## 詳細

### 今の組み方 (2026-12-17 の作業で使ったもの)

- unit:
  `container run --rm -m 8g -c 6 -v "$PWD:/workspace" -v "<cache>:/root/.cache/org.swift.swiftpm/artifacts" -w /workspace "$(bin/ci/swift-image)" bash -c "swift build --scratch-path /root/lb --build-tests && swift test --scratch-path /root/lb --skip-build --skip SMBeeE2ETests"`
- E2E: Samba の container (`test/e2e/launcher-common.sh` の `smbee_e2e_resolve_samba_config`・`smbee_e2e_load_container_init`) を起こし、
  その IP を `SMBEE_E2E_HOST` に渡して、Linux の swift の container で `swift test --filter E2ETests` を回す。
  `bin/e2e/container-samba.sh` はホストで `swift test` するので、この Mac では使えない。`make smoke` も同じ理由で通らない
- どちらも `tmp/` の下の使い捨てのスクリプトか、毎回の手組み

### 踏んだこと

1. **SwiftLint の artifact (約 75 MB) の download で止まった**。ネットワークが遅い日に 10 分以上で 1197 byte。ホストの
   `~/Library/Caches/org.swift.swiftpm/artifacts/` の同じ名前のファイルを入れた dir を、container の `/root/.cache/org.swift.swiftpm/artifacts` に mount すると取りに行かなくなった
2. **ホストの `.build` を container と共有すると、build の前に落ちる**。ホストで `make lint` (SwiftLint の plugin) を回すと
   `.build/artifacts/swiftlintplugins` がホストのパスで書き換わり、container の `swift build` が `ArtifactsArchive info.json not found` で止まる。
   container の中の scratch path (`--scratch-path /root/lb`) を使うと避けられるが、そのぶん毎回クリーン build になる
3. **ホストで build した client は Apple container の IP へ届かなかった** (EHOSTUNREACH。`nc` は届く。macOS のローカルネットワークの許可と見ているが未確認)。
   E2E の client も Linux の container の中で動かす必要がある
4. **E2E の最中に tree を書き換えると build が落ちる** (`input file … was modified during the build`)
5. **手組みの E2E は `bin/e2e/container-samba.sh` の工程の一部しか写していなかった**。`swift test --filter E2ETests` だけで、
   `smbcli probe`・profile ごとの suite の並び・`bin/ci/require-xctest-passed` による名前付きテストの照合 (`test/e2e/required-tests/<profile>.txt` と `supplemental.txt`)・
   smbcli の smoke を落としていた。`swift test` は filter が何も拾わなくても、全件が XCTSkip でも rc=0 で終わるので、照合の無い緑は偽の緑になりうる
   (2026-12-17 の run は、後からログを照合して両 profile とも必須のテストが passed だったと確かめた。probe と smbcli の smoke は回していない)

## 対応方針

- unit と E2E を 1 本の道具にする (例: `bin/dev/linux-test unit [--filter <f>]`・`bin/dev/linux-test e2e <profile>`)。名前と置き場所は作るときに決める
- **既にある部品の上に作る。写さない**:
  - 依存の resolve と artifact の cache は `bin/ci/swiftpm-resolve-then` / `bin/ci/prewarm-swiftpm-artifacts` を通す (再試行と purge の guard を持ち、
    cache の置き場は `SWIFTPM_ARTIFACTS_DIR`)。download の停止の対策もここに足す
  - E2E の工程 (probe・suite の並び・required-tests の照合・smbcli の smoke) は、`bin/e2e/container-samba.sh` から写さず、共有する
    (`test/e2e/launcher-common.sh` へ寄せた issue 087 の前例と同じ形)。container-samba.sh は Samba をホストの port に `-p` で出し、client をホストで動かす。
    この道具は Samba の container の IP へ Linux の container から繋ぐので、Samba を起こす処理と client を動かす処理を分け、どちらから呼べる形にするかを先に決める
  - `test/e2e/run-swift-in-container.sh` (CI の E2E の swift の container を起こす本体。Docker 専用で `--network host`) と寄せられるかも見る
- artifact の cache は、ホストの `~/Library/Caches/org.swift.swiftpm/artifacts/` を読み取りで mount できるか (container の SwiftPM が
  そのまま使える形か) を先に測る。使えなければ repo の `tmp/` の下に cache の dir を持つ
- build の最中に tree を書き換えると落ちる件は、道具が tree の写し (HEAD の `git worktree`・`git archive`) を mount する案を検討する。
  写しにすると、未 commit の変更を確かめたいときに使えない (CLAUDE.md の smoke は commit 済みの tree を証明する形なので、E2E は写しでよい見込み)
- 出力は repo の `tmp/<作業名>/` に置き、テストの集計 (`Executed N tests, with M failures`) と rc を最後に出す
- Samba の container は自分が起こしたものだけを名前で消す (`trap`)
- docs/testing.md の「ローカル実行 — Apple container / macOS」と CLAUDE.md の smoke の節から、この道具を指す (Xcode の無い Mac では `make smoke` の代わりにこれを使う、と書く)

## 受け入れ条件

- [x] unit を 1 コマンドで回せ、2 回目からは artifact を download しない。判定は、2 回目の前後で cache の dir の中身 (ファイルと mtime) が変わらないこと
  (`--scratch-path` が container の中なので、`.build/artifacts` への展開は毎回起きる。download と展開は分けて見る)
- [x] E2E を profile を指定して 1 コマンドで回せ、`bin/e2e/container-samba.sh` と同じ工程 (probe・suite の並び・required-tests の照合・smbcli の smoke) を通り、
  照合が落ちれば rc が 0 にならない。終わった後に自分が起こした container が残らない
- [x] ホストで `make lint` を回した直後に道具を回しても build の前で落ちない (この順で 1 回回して確かめる)
- [x] docs/testing.md と CLAUDE.md から辿れる

## 関連ファイル

- `bin/ci/swift-image` (イメージの名前)
- `bin/e2e/container-samba.sh`・`test/e2e/launcher-common.sh` (Samba の起こし方)
- `docs/testing.md`「ローカル実行 — Apple container / macOS」

## 進捗

- 2026-12-17: 起票。opus の read-only の反証レビュー 1 体を通した。採った指摘: E2E の工程の取りこぼしと偽の緑 (P1)・既にある部品 `swiftpm-resolve-then` / `prewarm-swiftpm-artifacts` / `run-swift-in-container.sh` (P1)・download の判定の仕方 (P2)・make lint の後の確かめ方 (P2)・Samba の起こし方の分け方 (P2)・tree の写しの案 (P2)・E2E まで広げた断り (P3)。
  採らなかった指摘: 「Apple の `container run` が `swift:<v>@sha256:…` を受けるかは未確認」は、2026-12-17 に `bin/ci/swift-image` の返す digest 指定のイメージで container が起動していた (`container ls` の IMAGE が `docker.io/library/swift@sha256:dd349c6d…`) ので、確認済み
- 2026-12-17: 266 は done になった (この issue は継続)
- 2026-12-17: `bin/linux-test` (unit / e2e <profile> / smoke / run) を足した。commit `test: Xcode の無い Mac で unit と E2E を Linux の container に回させる bin/linux-test を足す (issue 270)`・
  `docs: Xcode の無い Mac で unit と E2E を回す bin/linux-test を testing.md と CLAUDE.md から指す (issue 270)`・`test: bin/linux-test の unit がホストの resolve の失敗を飲まないようにし、反証レビューの指摘を直す (issue 270)`
  - 形: `container-samba.sh` の client の工程を `bin/e2e/client-steps.sh` に切り出し、`SMBEE_E2E_CLIENT=host|linux-container` で回す場所を選ぶ。Linux の client は
    Samba の container の IP (`container inspect` の `ipv4Address`) で繋ぐ。`smoke-all` は client を各 profile へ渡し、Linux の client ではマーカーを書かない
    (マーカーは macOS の client の暗号の経路を証明する。CLAUDE.md)。artifact の cache はホストで `bin/ci/swiftpm-resolve-then` を通して埋め、読み取り専用で mount する
  - 実測 (この Mac): ホストの cache を読み取り専用で mount すると container の resolve は `from cache` (17 秒)。unit の 2 回目の前後でホストの cache の dir (ファイルと mtime) は同じ。
    `make lint` の直後に `e2e smb311-signing-required` rc=0 (必須 3 件 passed・smbcli の smoke まで)、`e2e smb302-encrypted-required` rc=0 (必須 19 件)。
    filter を何も拾わない名前にすると照合で rc=1。どの run の後も container と XCTest の log の dir は残らない
  - 変異 (`bin/ci/test-e2e-launchers`、50 場面): 照合を外す・Linux の client で port を出す・Linux の client でマーカーを書く・XCTest の log のパスを読み替えない・
    smoke-all が client を渡さない・IP が取れないときの guard を外す、の 6 本がどれも狙った場面で赤
  - 反証レビュー (opus 1 体): P1 なし。採った: unit で resolve の失敗を飲んでいた (P2。別のプロセスにした)・`SMBCLI` の上書き (P3)・文書 4 点 (P3)
  - 記録して残すもの:
    - Samba の container の名前は固定 (`smbee-samba-container-e2e`) のままで、`make smoke` と `bin/linux-test e2e` を同時に回すと互いの Samba を消す (どちらかが落ちる。前からある形)
    - Ctrl-C が container の作成の直前に来ると、`--rm` の container が build を終えるまで残りうる (狭い窓)
    - `SMBEE_E2E_CLIENT=linux-container` が shell に残ったまま `make smoke` を回すと「passed」と出てマーカーは無い (pre-push が止めるので安全な側)
  - 採らなかった案:
    - tree の写し (worktree) を mount する案: `container-samba.sh` も今の tree で回すので揃え、未 commit の変更を確かめられる方を採った。build の最中に tree を書き換えると落ちることは docs と `--help` に書いた
    - `test/e2e/run-swift-in-container.sh` に寄せる案: Docker 専用 (`--network host`・`docker pull`) で、Apple container の起こし方と mount が違う

