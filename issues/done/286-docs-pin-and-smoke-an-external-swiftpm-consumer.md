# 286 (docs): 外部 SwiftPM アプリが同じリビジョンから導入できる例を用意する

起票日: 2026-12-17

対象: `master` の `9a59bc4844e6a176ce6a388a73a435d2aa18f904`。

## 現状と理由

[README](../../README.md) は機能一覧とリポジトリ内部の説明が中心で、外部 SwiftPM パッケージからライブラリを利用し始める最小のマニフェスト例がない。[API 方針](../../docs/api-stability.md) (冒頭の節) には「0.1 は公開 API の契約名で、リリースタグではない」「ソースを特定の revision で利用する」とある。[GitHub Releases](https://github.com/jiikko/swift-smbee/releases) に公開 release はない（2026-12-17 確認）。`from: "0.1.0"` で実際に導入できるようには読ませない。

既存の Obaket 利用は [067](../067-perf-partial-read-api-for-thumbnails.md) に記録されており、GUI での利用がないという指摘ではない。README の「後段で GUI から利用する」はこの利用実績と読み合わせて更新する。一方で、他の利用者が独立した package で解決・ビルドする手順は、既存アプリ内の組み込みと別に確認できる。比較した [AMSMB2](https://github.com/amosavian/AMSMB2/releases) と [SwiftSMB](https://github.com/RuiNelson/SwiftSMB/releases/tag/v5.4.0) はタグ付き release を公開している。機能の多さや成熟度を release 数だけで比較する意図ではない。

## 修正案

- README から辿れる短い導入例に、`Package.swift` の dependency と実際の product `SMBee`、`import SMBee`、検証時点で固定した完全 SHA を載せる。ライブラリを追加する方法と `smbcli` をソースから使う方法を区別する。
- リポジトリ外の最小パッケージで依存を解決し、公開 API だけを参照して build する smoke を用意する。使った Swift と OS、consumer 側の `Package.resolved` に記録された推移依存のバージョン／revision、lint plugin の承認が必要だったかを記録する。SMBee 自身の SHA 固定だけで consumer の推移依存まで固定されたとは扱わない。[233](233-chore-dependency-audit-low-findings-and-rejections.md) の依存構成はこの issue では変更しない。
- サーバーに接続する例を添えるなら、認証値は掲載しない。macOS 最低版・arm64 Linux の根拠は現行マニフェストと CI に合わせる。未実行の iOS、別 CPU、Windows/SMBX/NAS を検証済みにしない。

## 完了条件・次のアクション

- 検証した revision を固定した README の例を別のパッケージにコピーして、依存解決と `import SMBee` を含む build が再現する。macOS と Linux arm64 は個別に実行結果を記録し、未実行は未実行と書く。
- テスト対象は外部 SwiftPM からの導入であり、既存アプリの依存更新、tag 作成、バイナリ配布、新 OS や新サーバーへの対応は行わない。

## 検証記録（2026-12-18）

- [外部パッケージ](../../Examples/PinnedConsumer/Package.swift)は公開済み commit `049edc06d60c5fdb4eed8fc8b761ab26a5c0bd12` のソースに依存。SMBee 自体の manifest や依存は変更していない。通常の clone 内の unit test ではなく、各 OS でリポジトリの外の新規ディレクトリに manifest と Sources だけをコピーし、lockfile なしから `swift package resolve` と `swift run -j 3 Consumer`（Mac は `-j 4`）を実行した。
- macOS 27.2.1 arm64 / Apple Swift 6.4.2: 解決・ビルド・リンク・実行が成功。標準出力は `Encryption required`。
- Linux aarch64 / Swift 6.2.4（repo の `swift:6.2@sha256:dd349c6dfc3cd3040910a84ab3e5bd5d08efdd547e5fb9f77b765abed16fe5ff`）: 同じ手順・同じ出力で成功。いずれも SwiftPM CLI でプラグイン承認の対話を必要としなかった。Xcode GUI の承認状態、macOS 15 実機、その他の OS/CPU、サーバー接続・認証・転送は試していない。
- 両方の consumer の lockfile に観測した推移依存は次のとおり（SMBee リポジトリの lockfile の転記ではない）。将来新規 resolve した場合の結果は保証しない。

| Package | Version | Git revision |
| --- | --- | --- |
| swift-argument-parser | 1.8.2 | `6a52f3251125d74daf04fcbd5e6f08a75d074382` |
| swift-asn1 | 1.8.1 | `298eca20ac3bff311aea140d21ee221f1cc04460` |
| swift-crypto | 5.4.0 | `df01f95c89b1e93435419ed15ffd51c9d98293db` |
| SwiftLintPlugins | 0.65.1 | `ef7d692fc6706e8f5628e26bcafaefa445c58a97` |

## merge の前の反証レビュー (2026-12-18、opus、PR #30)

- P2 (受け入れた): CI は `Examples/PinnedConsumer` をビルドしない。公開 API が変わっても README の例は緑のまま古くなる。完了条件は手での再現の記録
  (macOS と Linux) なので満たしている。CI で回すなら別の issue にする
- P3 (受け入れた): 固定した revision (049edc0) は master が進んでも古いことを誰も知らせない。Swift 6.2 の macOS と macOS 15 は試していない (本文のとおり)
- squash で merge (a269fbb)
