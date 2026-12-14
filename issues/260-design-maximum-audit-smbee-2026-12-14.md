# 260: swift-smbee Maximum コード監査（2026-12-14）

**優先度**: MEDIUM  
**対象**: `fa793eec46b50e612253e62d235de7fda0109131`

## 対象と方法

572 blobを照合。Sources 61ファイル、Tests 122ファイル、lintルール用fixture 10件。既存257件のIssueを棚卸しし、関連39件を照合。 dotfilesのaudit Maximum相当の全観点を対象とし、直接の静的調査、隔離した機能確認、別担当の反証で候補を絞った。専用Forgeランナーの実行ではない。実装変更は含めない。

## 新規課題

- [#261 再帰 put と cp の既存スキップが上書き優先になる](./261-bug-recursive-skip-existing-can-overwrite.md) (HIGH)
- [#262 通知コールバックの失敗を監視接続の切断として扱う](./262-bug-watch-callback-error-triggers-reconnect.md) (MEDIUM)
- [#263 有効なダウンロード名が一時ファイル名の上限を超える](./263-bug-long-local-name-exceeds-staging-name-limit.md) (MEDIUM)
- [#264 stdoutの出力待ちで割り込みの終了期限を登録できない](./264-bug-interrupt-exit-timer-blocked-by-output-lock.md) (MEDIUM)

## 監査観点

- `general`: 実装と利用上の契約、既存課題との重複
- `design`: 状態・エラー伝播・転送境界
- `architecture`: モジュール境界、ビルド・実行時構成
- `resource-leaks`: 解除・破棄、ストリーム・接続の寿命
- `performance`: I/O、繰り返し処理、計算量
- `memory`: 全件保持、キャッシュ・バッファの上限
- `concurrency`: 並行処理、キャンセル、再入
- `error-handling`: 成功・失敗・スキップの区別
- `logging`: 診断の粒度、出力の成功判定
- `security`: アクセス制御と入力境界の静的確認のみ
- `privacy`: ログ・外部送信・秘密情報の扱いの静的確認
- `dependencies`: 宣言・ロック・ビルド時依存
- `reliability`: リトライ・復旧・エラー時のデータ保持
- `correctness`: 結果・状態・公開契約の一致
- `configuration`: 環境差、構成の初期値
- `dead-code`: 使われていない分岐とテスト
- `duplication`: 近接した処理の異常系・分岐重複
- `maintainability`: 責務、変更時の影響、テスト可能性
- `docs`: 利用案内と実装の整合
- `test`: 通常・境界条件のアサーション
- `test-cleanup`: 旧試験と現在の検証経路の重複
- `test-helpers`: テストダブル、収集条件、誤合格
- `ci`: ワークフローの差分判定・検証範囲

## 検証と制約

Swift 6.4.3 Linuxで `swift package dump-package` に成功。OS上のファイル名上限と、ローカルの標準出力待ちを分離したモデルのみ別途実測。実SMBサーバ・macOSのNetwork.framework・macOS向けフルCIは未検証。

## 起票を見送った候補

検証を無効にしてもアクションを保持する経路は静的確認のみで実測なし。DocCと履歴の不整合は本監査ログに記録するに留めた。
