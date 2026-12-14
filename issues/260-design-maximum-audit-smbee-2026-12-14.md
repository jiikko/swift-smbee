# 260: swift-smbee Maximum コード監査（2026-12-14）

**優先度**: MEDIUM  
**対象**: `fa793eec46b50e612253e62d235de7fda0109131`

## 対象と方法

572 blobを照合。Sources 61ファイル、Tests 122ファイル、lintルール用fixture 10件。既存257件のIssueを棚卸しし、関連39件を照合。 dotfilesのaudit Maximum相当の全観点を対象とし、直接の静的調査、隔離した機能確認、別担当の反証で候補を絞った。専用Forgeランナーの実行ではない。実装変更は含めない。

## 新規課題

- [#261 再帰 put と cp の既存スキップが上書き優先になる](./done/261-bug-recursive-skip-existing-can-overwrite.md) (HIGH)
- [#262 通知コールバックの失敗を監視接続の切断として扱う](./262-bug-watch-callback-error-triggers-reconnect.md) (MEDIUM)
- [#263 有効なダウンロード名が一時ファイル名の上限を超える](./263-bug-long-local-name-exceeds-staging-name-limit.md) (MEDIUM)
- [#264 stdoutの出力待ちで割り込みの終了期限を登録できない](./264-bug-interrupt-exit-timer-blocked-by-output-lock.md) (MEDIUM)

## 監査観点

- `design`: 設計と契約
- `responsibility`: 境界と責務
- `duplication`: 重複処理と既存Issue
- `polymorphism`: 型別・経路別処理
- `leaky-abstraction`: サービス境界
- `encapsulation`: 状態の所有
- `entry-parity`: 入口ごとの差
- `ui-components`: UI部品（CLIのみなら対象外）
- `ux`: 利用者から見た結果
- `security`: 入力境界の静的確認のみ
- `resource-leaks`: リソース寿命
- `broken-code`: 確認された不具合
- `dead-code`: 不要または到達不能な分岐
- `error-handling`: 失敗の伝播
- `false-green`: 検証と誤合格
- `performance`: 計算量とI/O
- `concurrency`: 並列・キャンセル
- `test-cleanup`: 旧テストの扱い
- `test-helpers`: fixture・テストヘルパー
- `dependency`: 依存とツール
- `ci`: ワークフロー
- `lint-from-done`: 完了Issueとの照合
- `general`: 製品契約と残課題

## 検証と制約

Swift 6.4.3 Linuxで `swift package dump-package` に成功。OS上のファイル名上限と、ローカルの標準出力待ちを分離したモデルのみ別途実測。実SMBサーバ・macOSのNetwork.framework・macOS向けフルCIは未検証。

## 起票を見送った候補

検証を無効にしてもアクションを保持する経路は静的確認のみで実測なし。DocCと履歴の不整合は本監査ログに記録するに留めた。
