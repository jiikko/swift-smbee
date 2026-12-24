# 0335 (refactor): 診断の 3 つの値を `SMBSessionDiagnostics` にまとめる (0326 の候補 6)

起票日: 2026-12-23

## 概要

log と warning に使う `diagnosticSessionId`・`debugLogger`・`warningHandler` を、1 つの型 `SMBSessionDiagnostics` にまとめた (2026-12-24)。
親は [0326](../0326-refactor-extract-domains-from-large-types.md)。型の大きさの計測・候補を選んだ理由・共通の進め方と受け入れ条件は、親に書いてある。

単独で行うと得るものが小さいので、log か warning の出し方を次に変えるときまで待つとしていた。2026-12-24 のユーザー指示を受けて、待たずに行った。

## 前の形

- `SMBSession` の `init` と `warn` は、3 つの値を組で `emitWarning` に渡していた。`diagnosticSessionId` は log の行が、`warningHandler` は `noteUploadCleanup` が、単独でも読んでいた
- `[wire] <event> session=…` の行は、`SMBClient.swift` の 16 か所と `SMB2CreditWindow.swift` の 3 か所が、手で組んでいた。候補 10 で足した `wirePerfLine` は `SMBSession` のメソッドで、`SMB2CreditWindow.swift` からは呼べなかった

## 入れた変更

commit 2 本。warning・debug の log・性能の log に出る文字列は変えていない。

1. 「refactor: warning と log に使う 3 つの値を SMBSessionDiagnostics にまとめる (issue 0335)」
   - `SMBSession` が持つ値は、3 つから 1 つ (`diagnostics`) になった。`SMBClientSession` が同期で使うので、`nonisolated let` で持つ
   - 新しい型はセッションを参照しない。セッションが消えるときの transport の close も、これまでどおり利用者の handler へ warning を届ける
   - coverage の下限を 95% に置いた。測った値は 100.00% (2026-12-24)
2. 「refactor: 性能の log の [wire] の行を、1 つの関数で書く (issue 0335)」
   - 行の先頭 (名前とセッションの番号) は `SMBPerfLog.wire` が組む。セッションは `SMBSessionDiagnostics.wire` から呼び、credit の window は直に呼ぶ
   - `wirePerfLine` は消した

push の後に 1 つ直した。1 本目が足したテストに、使っていない `import Foundation` があり、CI の `build-test` の最後の step (`unused_import`) だけが落ちた。
「test: SMBSessionDiagnosticsTests の使っていない import を消す (issue 0335)」で消した。`unused_import` は、Xcode の無い Mac では確かめられない。

### 決めたこと

- `debugDump` は `SMBSession` に残した。暗号の鍵があるかも読むので、値は `diagnostics.debugLogger.dump` へ引数で渡す
- 利用者の callback を呼ぶ関数は動かしていない。[136](136-chore-responsibility-audit-low-findings-and-rejections.md) が、callback の契約を変えるときに契約の側へ移すと決めている
- 寄せなかった所が 2 つある。`SMBLocalCleanup.withoutSession()` と `SMBDfsResolver.reportFallback` で、どちらもセッションを持たない経路。行に書く番号が無い
- 195 は、warning の書式を次に変えるときに `error=` へ載せるものを絞ると決めている。今回は書式を変えない移動なので、当たらないと読んだ

## 検査

| 検査 | 結果 |
|---|---|
| Linux の全部のテスト (container) | 1 本目 1,580 本・2 本目 1,581 本。どちらも失敗 0、skip 66 |
| container Samba の E2E (`smb302-encrypted-required`・`smb311-signing-required`) | 2 本とも通った |
| macOS | `make lint` 0 件、lint の規則の自己テスト、debug と release の build |
| `unused_declaration` | 0 件 |
| CI (`b04f7bb`) | E2E と Performance は成功。Test は、上の `unused_import` だけが失敗した。import を消した次の push の run (51430486826) で、`build-test` も成功した |

わざと 24 通りに壊した。セッションの番号・warning の文・`[upload]` と `[wire]` の行・出す先 (handler と 2 つの log)・性能の log が無効のときに行を組むかを変えると、どれもテストが落ちた。
送る前に「送った」と log に書く形だけは、初めはどのテストも落ちなかった。認証の前と後で確かめる `testARequestThatCouldNotBeSentIsNotReportedAsSent` を足した。

既にあるテストで変えたのは、呼ぶ名前 (`warn` → `diagnostics.warn`) と、log を受ける補助の関数の置き場所。
ほかに 2 本を、どのセッションの番号かまで比べる形に強めた (`SMBTransportWarningTests`・`SMBWireDiagnosticsTests`)。

### 性能

命令の数は、署名だけの転送の 64 KiB あたり。macOS は 15 回ずつ交互に測った中央値。

| 変更 | macOS (READ / WRITE) | Linux (READ / WRITE) |
|---|---|---|
| 1 本目 (121 の S1c との差) | −0.054% / +0.026% | −0.006% / −0.002% |
| 2 本目 (macOS は S1c との差、Linux は 1 本目との差) | −0.046% / +0.017% | −0.019% / −0.024% |

CI の 20 組では、2 本を合わせたもの (`b04f7bb`) とその前の S1c (`28fb8e7`) を比べた。1 回目に幅の外の値が 2 つ出たので、同じ組を 2 回測り直した。

| 値 | 1 回目 (run 51406284051) | 2 回目 (51411144989) | 3 回目 (51415960263) | コードが同じ run の幅 |
|---|---|---|---|---|
| READ の速さ | −1.31% | +0.53% | −0.84% | ±3.45% |
| READ の user CPU | +1.10% | −0.16% | +1.07% | ±3.74% |
| READ の system CPU | +1.03% | −2.53% | −0.10% | ±5.11% |
| WRITE の速さ | **−3.30%** | −0.81% | +0.32% | ±2.43% |
| WRITE の user CPU | +2.21% | +0.95% | −0.21% | ±4.29% |
| WRITE の system CPU | **+6.82%** | +1.41% | −0.59% | ±3.97% |

- 1 回目の WRITE の速さは 353.530 → 344.694 MiB/s (95% 信頼区間 −6.07%〜−1.29%、Holm で補正した p=0.0131)
- 1 回目の WRITE の system CPU は 113.456 → 116.904 ms (+1.55%〜+15.79%、p=0.0379)
- 測り直す前に、3 回のうち 2 回以上で同じ向きに幅の外へ出たら変更のせいとみなす、と決めた。幅の外に出たのは 1 回目だけなので、runner の揺れとみなして変更を残した
- 2 回目と 3 回目の補正した p は、6 つの値とも 1

## 反証

opus のサブエージェント 1 体に、前の形と比べて動きが変わる入力を探させた。P1 と P2 は 0 件、P3 は 4 件で、動きの違いは見つからなかった。

直したもの:

- P3 の 4 件。coverage の下限が無い・消えた `SMBSession.warn` を指すコメント・`sessionId` の説明の範囲が広すぎる・テストの log にほかのセッションの行が混じりうる
- 番号を乱数や UUID にしない理由は、移したときに消えていた。`sessionId` の説明に戻した
- テストが見ていない壊し方 5 つのうち 2 つ。transport の warning と credit の window の行が、自分のセッションの番号を持つことを足した

残りの 3 つにはテストを足していない。どれも、頼っている所が無い。

- 番号が作った順に増えること
- `sender_wake`・`sender_exit`・`request_timeout`・`victim_credit_waiters` の行の中身。読むのは人だけで、プログラムで読む所が無い (`queued` は 2026-12-24 から計測のテスト `SMBeeWireStressE2ETests` が読む)
- 1 つの warning を出す順 (handler・debug の log・性能の log)

取り下げられた疑い:

- `SMBClient.swift` を文字列で読むテストが、何も見なくなる: 変わった関数や行を目印に使うテストは無い
- transport に渡す warning の経路がセッションを強く持っても、テストは落ちない: `testTheCloseOfASessionThatIsGoneStillReportsToItsHandler` が落ちる
- 206 の記録 6 (無効な log の行も先に組む) に当たる: 触るときに直すという条件は無く、先に組む形も前と同じ
- `sent` の時刻を読む位置が変わった: 前後とも、送った後で、log に書く前
- `[upload]` の `error=` に本物の error が入ることは、どのテストも見ていない: `testCleanupThatGetsNoAnswerIsCancelledAtTheCleanupTimeout` が見る

## 受け入れ条件

[0326](../0326-refactor-extract-domains-from-large-types.md) の「受け入れ条件」にある共通の 3 つと、次の条件を当てた。

- [x] 共通の 3 つ。既にあるテストで変えた所は「検査」に書いた
- [x] 3 つの値を組で渡す呼び出しが無い
