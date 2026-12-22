# 0321 (cleanup): 実装と食い違うコメントと、届かない分岐・常に 0 を返すテスト用の口を直す

起票日: 2026-12-22

監査の記録: [0318](0318-design-audit-smbee-sources-tests-2026-12-22.md) の B1〜B7・B9・B22〜B25・B41〜B43 (comment-cleanup・dead-code。B23 と B22 が medium、ほかは low)

## 概要

読んだ人が誤った変更をするコメント・公開 API の説明と、動かないコードを直した。どれも compile もテストも通るので、読まないと気づけない。

| ID | 該当 | 何が違ったか |
|---|---|---|
| B1 | `SMBSession.noteUploadCleanup` | 「警告の経路が無い」とあるが、`warningHandler` へ出している (187 の後) |
| B2・B3・B25 | `verifyFinalSessionSetupResponse`・`treeIdentityForRequest`・`setClosePreparationHookForTesting` | 別の関数の説明が付いていた |
| B4・B5・B24 | `localReadChunkLimit`・`runActorRawReader`・`SMBDirectoryEntrySelection` | 今は無い仕組みや関数を根拠にしていた |
| B22 | `SMBee` の「Existing destinations」(公開) | 残った一時ファイルは debug と perf のログにしか出ないとあるが、`warningHandler` にも出る |
| B23 | `SMBCodecError.localDestination` に関わる説明 5 か所 (公開) | 投げる error が 303 の前のままだった |
| B41・B43 | `SMBError` の `operation` の説明 (公開)・DocC | `operation` に入る名前が実装と違い、child tree の `lookupSIDs` が一覧に無かった |
| B9 | `failAllPendingResponses` の中のコメント | 「受信の側が切断と決めた後にだけ来る」とあるが、送信の失敗・接続の失敗・session を閉じる処理からも来る (直す間に見つけた) |
| B6 | `orphanResponseCountForTesting` と、それを読むテストの 12 か所 | 常に 0 を返す |
| B7・B42 | `sendDidSucceed` の 2 つ目の分岐・`NTLM.parseChallenge` の三項 | 手前の検査で必ず抜けるので届かない |

## 対応 (2026-12-22)

- 全部直した。挙動は変えていない
- `operation` の説明は、反証レビューの指摘でもう一度直した (`connectionLost` は `SESSION` も入り、`treeUnavailable` は tree handle が断ったときも wire の名前が入ることがある)

## 検証

- unit 全体・strict lint・macOS の debug / release ビルドが通る。届かない分岐は、opus の反証レビューも到達する経路を見つけられなかった
