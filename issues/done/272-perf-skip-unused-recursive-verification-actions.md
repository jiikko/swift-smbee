# 272: 再帰転送で検証をしないときは、検証用の全ファイルのパスを保持しない

## 対象・発生条件・影響
- 対象: `f646f160ea3381f30bf9bef58422ad19738ed72f` の `Sources/smbcli/SMBCLI.swift`。Get (1109)、Put (1319)、Copy (1548)、RecursiveTransferVerifier (1924)。[前回監査](260-design-maximum-audit-smbee-2026-12-14.md)で静的な指摘のみに留めた項目。
- `get -r`、`put -r`、`cp -r` の既定・明示的な `--verify none`・許可される `--dry-run` で発生。単一ファイルや `mget` / `mput` は対象外。
- コードで確認: 各コマンドは結果表示や件数集計とは別に、検証用配列に転送・計画対象ファイルの action (path と relativePath を含む) を追加する。配列を読むのは size/hash の検証時だけ。検証なしでも転送終了までファイル数とパス総量に応じた記憶域を占める。終了後も解放されないリークではない。

## 観測事実と仮説
- macOS、Swift 6.4.2、`swiftc -O`。製品の action 型・記録クラス・呼出しを抜き出し、3種の合成 action を順に生成し、両パスの UTF-8 長を加算後に記録。個別プロセスで `getrusage(RUSAGE_SELF)` の最大 RSS を測定。旧実装は検証なしでも 1,000 件で 1,000 件保持、10万件で 10万件保持、最大 RSS 中央値はそれぞれ約 5.8 / 32.4 MiB (各20回)。
- 実転送、ネットワーク、一覧自体のメモリ、ディレクトリ個数、特定サーバーでの挙動はこの部分測定に含まない。多ファイル時のプロセス全体のピーク減少は仮説。データ損失や転送時間の短縮は主張しない。

## 修正案と維持する契約
- 記録クラスを検証モードから生成し、none では作成しない。3 コマンドとも同じ条件で記録と検証を行い、表示と集計は独立に毎回行う。
- size/hash では従来どおり download/upload/copy のみを順番どおり保持し、skip/mkdir/delete は検証しない。既存のエラー処理、再接続、検証時のパス、出力形式、終了値、SMBee の公開 API と通信は変更しない。

## 完了条件・次のアクション
- 既定・明示 none・dry-run で記録先を作らず、size/hash の検証対象と順序を維持する回帰テストを追加し、旧挙動を再導入して失敗を確認する。新旧の保持件数と最大 RSS を同条件で比較する。
- 手元の `make test`、`make lint`、Samba smoke と issue 規約の検査を実施する。push 後に最終 SHA で `bin/ci/verify-agent-push` の合格および性能比較を確認するまでは未完了。

## 修正後の比較 (ローカル部分測定)

同じ Mac 上で旧→新・新→旧の交互 20 対。各行ごとに新しいプロセスを使う。表は最大 RSS の中央値と最小〜最大 (MiB)。右欄は `bin/ci/compare-resource-performance` の paired_inference (対ごとの対数比の平均を戻した効果量と 95% bootstrap 区間、符号反転検定) と holm_adjust (4 比較) を同じ値に適用した結果。CI の性能ゲートではない。

| モード・件数 | 保持数 旧→新 | 旧 | 新 | 効果量 % [95% CI] / 補正後 p |
|---|---:|---:|---:|---:|
| none 1,000 | 1,000→0 | 5.797 (5.797〜5.828) | 5.500 (5.500〜5.531) | −5.12 [−5.22, −5.01] / 0.00000763 |
| none 100,000 | 100,000→0 | 32.359 (32.344〜32.406) | 5.500 (5.500〜5.531) | −83.00 [−83.01, −82.99] / 0.00000763 |
| size 100,000 | 100,000→100,000 | 32.352 (32.344〜32.391) | 32.344 (32.313〜32.406) | −0.017 [−0.051, 0.017] / 0.620 |
| hash 100,000 | 100,000→100,000 | 32.344 (32.344〜32.391) | 32.344 (32.344〜32.391) | 0.002 [−0.022, 0.029] / 0.891 |

再現条件: Swift の単体ドライバに両版から SMBRecursiveAction、TransferVerifyMode (ArgumentParser への準拠のみ外す)、RecursiveTransferVerifier、生成・記録の行をそれぞれ抽出。モードと件数を引数で渡し、0 から件数未満の i ごとに download / upload / copy を順に循環させる。合成の relativePath は `tree/folder-{i÷100}/nested/dummy-file-{i}.bin` (整数除算)、path はその先頭に `synthetic-root/` を付加。配列にはせず毎回 1 件だけ作り、長さ合計 (10 万件は 10,055,780) と保持数を出力。検証の実施自体は含まない。

負対照: `init?(mode:)` の none 判定を外すと `testRecursiveCommandsNeedNoActionBufferWithoutVerification` で 3 コマンド × 3 オプションの 9 assert が失敗。復元後は `swift test --filter SMBCLIVerificationFailureTests` 6 件成功。size と hash は転送対象を元の順で取り出す試験で確認。

## merge と検証 (2026-12-17)

- PR #10 を master へ rebase merge した (commit「perf(smbcli): 検証しない再帰転送でファイルごとの action を保持しない (issue 272)」)。merge の前に opus の read-only の反証レビューを通し、止める指摘は無かった
- PR 7 本 (#9〜#15) を積んだ木で、`make lint` (strict) は違反 0、Linux の全 unit は 1,351 件・skip 34・失敗 0。master で落ちていた
  `SMBTransferM4Tests.testProductionReadDrainTimerUsesTheFixedDeadlineAfterALateFailure` と
  `SMBWritePipelineTests.testSupplierWaitsForCreditBeforeChoosingTheNextWriteSize` も、このとき通った (#12 と #14 で直った)
- merge した後の master (51bedac) で、macOS の `swift build` と Linux の E2E 2 プロファイル (smb302-encrypted-required: 117 件・skip 12、
  smb311-signing-required: 99 件・skip 33、どちらも失敗 0) が通った。この Mac では `make smoke` が動かないので、この 2 つで代えた
  (smoke の印は書かない)
- PR の CI のうち macOS の job の一部は runner が付かずに取り消された (issue 278)。`bin/ci/verify-agent-push` は 278 を積んだ後の最終の tip で回す
- レビューの P3 (直していない): `testRecursiveCommandsNeedNoActionBufferWithoutVerification` は、`init?(mode: .none)` が nil を返すことと解析の結果しか見ないので、
  呼び出し元が verifier を無条件に作る形 (`RecursiveTransferVerifier(mode: .size)`) に戻しても緑になる。性能だけの変更なので受け入れた

## 完了 (2026-12-18)

- push した最終の先頭 75abe5b (master) の `bin/ci/verify-agent-push` が rc=0: Test run 50167964725・E2E run 50167964679・Performance run 50167964715 が success、
  性能の regression gate は PASS (監査のセッションが回した。run の結論は gh で確かめた)。この commit はこの issue の変更を含む
