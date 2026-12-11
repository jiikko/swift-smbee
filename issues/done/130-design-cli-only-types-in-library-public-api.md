# 130 design: CLI 専用の型がライブラリの public API に入っている

起票日: 2026-12-04
関連: [../docs/api-stability.md](../../docs/api-stability.md)

## 概要

smbcli でしか使わない型が、ライブラリ (`SMBee` target) の public API になっている: `SMBCLIOutput` / `SMBCLIExitCode` (`SMBCLIOutput.swift`)、`SMBTransferVerification` (`SMBTransferVerification.swift`)、`SMBURLParser` (`SMBProbe.swift`)。
smbcli target へ移すかを決める。**公開 API の削除になりうるので、ユーザーの判断が要る。**

2026-12-04 の design 監査 (forge Minimum+) の発見。重さの評価は割れた (medium 1・low 2)。

## 詳細

- 4 つの型を `Sources` の中で使うのは `Sources/smbcli` だけ (監査のエージェントが `grep -rl` で数えた。着手のときに数え直す)
- ただしテストは公開 API として使っている: `SMBeePublicAPITests.testURLValidationExposesPublicCodecError` は `@testable` を付けない `import SMBee` で `SMBURLParser.parseReadURL` を呼ぶ。`SMBTransferVerification` は `SMBDownloadTests` が使う (反証レビューの指摘。main が `grep -rl` で 6 つのテストファイルを確かめた)。
  `SMBURLParser` は公開 API として固定するテストがあるので、CLI 専用とは言い切れない。移す対象から外す候補
- docs/api-stability.md の 0.1 の契約の一覧にも、provisional な低レベル API の一覧にも載っていない
- ライブラリの consumer (obaket) にも、CLI の JSON の形と終了コードの表が公開面として見える
- `SMBCLIExitCode.code(for:)` は `SMBError` を `default` の無い switch で終了コードへ写す。`SMBError` に case を足すと、ライブラリの中の CLI のコードを直すことになる。
  この強制は、型を smbcli へ移しても残る (smbcli の build が止まる)。移して得られるのは、公開面が狭くなることだけ

### 発火条件

CLI の JSON の形 (docs/smbcli-json.md) や終了コードを変えると、それがライブラリの公開 API の変更になる。

## 決めること

| 選択肢 | 起きること | 失うもの |
|---|---|---|
| smbcli target へ移す | ライブラリの公開面から CLI の契約が外れる | consumer がこれらの型を使っていれば、その build が壊れる (obaket が使っているかは未確認) |
| 残して、docs/api-stability.md の「保証しない」側に明記する | コードは動かさない。契約の外だと文書で分かる | 公開面には残るので、使い始める consumer を止められない |

## 移す場合に先に確かめること

1. obaket などの consumer がこれらの型を使っていないか (この repo の外。未確認)
2. `SMBCLIOutputTests` は `@testable import SMBee` を使っている。`@testable import smbcli` に変えたとき、Linux の CI で executable target を `@testable import` できるかを実測する
3. docs/coverage.md の対象ファイルの列を更新する
4. smbcli の `DirectoryEntryCollector` (`SMBCLI.swift`) はライブラリ内部の `SMBDirectoryEntryCollector` の写し (監査のエージェントの指摘。未確認)。移すときに 1 つにまとめられるかを見る

## 進捗

- [x] ユーザーの判断 (2026-12-11、ユーザーの指示「codex に相談して推奨で進めて」): **残して docs/api-stability.md に保証しないと明記する**。codex (gpt-6-luna) の推奨と根拠:
  - repo の本番コードで 4 つの型を使うのは `Sources/smbcli` だけだが、`SMBURLParser` は `SMBeePublicAPITests` が公開 API として固定し、`SMBTransferVerification` も複数のテストが使う。4 つをまとめて移すと、CLI の外でも使われうる API まで消す
  - obaket など repo の外の利用は、この repo からは確かめられない
  - 失うもの: 公開面に残る限り、新しく使い始める consumer は止められない。`SMBCLIExitCode` が `SMBError` に追随する制約も残る
  - 採らなかった案: smbcli へ移す (上の理由で、使われうる API まで消す)
- [x] docs/api-stability.md の「Not currently guaranteed」に 4 つの型を書いた (2026-12-11)
- [x] 下の追記の `parseProbeURL` は消した (2026-12-11)。呼び出しは Sources・Tests・docs に 0 件 (`grep -rn parseProbeURL`)。docs/api-stability.md の Breaking changes に書いた。obaket での利用は確かめられない (このマシンに checkout が無い。`find ~ -maxdepth 4 -iname "obaket*"` で 0 件)。使っていれば build が止まり、Breaking changes の行が `parseServerURL` への移し方を書いている

## 追記 (2026-12-05。dead-code 監査)

- public の `SMBURLParser.parseProbeURL` (`SMBProbe.swift`) は Sources・Tests・docs のどこからも参照されない (宣言の 1 件だけ。b48b265 で `grep -rnw`)。
  この issue の公開の面の整理と同じ作業で、消すか deprecated を付ける。詳細は [186](../186-chore-dead-code-audit-low-findings-and-rejections.md) の記録 1
