# 262: 通知コールバックの失敗を監視接続の切断として扱う

**優先度**: MEDIUM  
**作成日**: 2026-12-14  
**監査**: [#260](260-design-maximum-audit-smbee-2026-12-14.md)

## 確認箇所

Sources/SMBee/SMBClientSession.swift の withChangeNotifications / isReconnectable、SMBSession+Operations の handle cleanup、SMBDebug の callback executor。

## 症状と確認結果

正常なファイル変更通知を受けた利用側コールバックが別処理の一時通信エラーを返すと、監視ループの catch が型だけで再接続を選び、正常な監視接続を閉じる可能性がある。合成overflowのcallbackは同じcatchの外にあり、同種の失敗の扱いが異なる。静的確認。接続テストは未実行。

## 改善案・受け入れ条件

利用側callbackが投げたエラーと監視接続自身のエラーを区別する。前者では元の失敗を返し、新しい接続や偽のoverflow通知を作らない。実際の監視切断に対する再接続は維持する。

## 進捗

- [x] 確かめた (2026-12-16): `withChangeNotifications` の catch は、`onChange` が投げた error と監視の接続の error を区別せず、`SMBFailureKind` で `.connectionLost` などに分類されれば再接続していた。`SMBSession.changeNotify` も `withOpenedHandle` も error を変換せずに通す
- [x] 直した: `onChange` を `SMBWatchCallbackFailure` で包んで渡し、watch の catch の先頭で包みを解いて元の error をそのまま投げる (再接続も、合成の overflow の通知もしない)。再接続の後の合成の overflow の callback は、前から catch の外で投げていたので、どちらの callback の error も投げたまま返る形に揃った。DocC (`autoReconnect`) に書いた
- [x] テスト `SMBClientCloseReconnectRaceTests.testConnectionErrorThrownByChangeCallbackPropagatesWithoutReconnecting`: callback が `SMBError.connectionLost` を投げると、watch はその error を返し、新しい transport を作らない (`makeCount == 0`)
- 実サーバでの確認はしていない (wire は変わらないので smoke は対象外。CHANGE_NOTIFY の要求の列は同じ)
- 敵対的レビュー (opus 1 体、2026-12-16): P2 は同じ仕組みが one-shot の `withSession` と session の stream の読み出しに残ること → [265](../265-bug-one-shot-and-stream-read-user-callback-error-as-connection-loss.md) に起こした。P3 (直した): close の後に callback が投げた error を、前は黙って返していたのに投げるようになっていた → 包みを解いた後も `guard !isClosed else { return }` を通す。崩せなかった主張: 包みが watch 自身の error (`changeNotifyOnce`・CREATE/CLOSE・取り消し) を包むこと、再接続の後の合成の overflow の扱い
- 2026-12-17: f97bb5a の CI で macos-15 の所要の上限 (1 本 4 秒) に当たった: このテストが 5.1 秒 (Linux でも 5.0 秒)。最後の `client.close()` が、fake が応答しない TREE_DISCONNECT を cleanup の時間切れまで待っていた。close の間に TREE_DISCONNECT へ応答する形にし、Linux で 3 回とも 0.003 秒

## 検証 (2026-12-17)

- 手元: Linux の container の unit 全体 (1335 本・0 failures) と、Apple container の Samba 4.19 (smb311-signing-required) に当てた `SMBeeE2ETests` (29 本・0 failures)。新しいテストは、直す前の形に戻す変異で赤になることを Linux で確かめた (256 のテストは macOS だけなので CI で通ったことだけを確かめた)
- CI: f97bb5a の Test の run (49839263237) は macos-15 で 1359 本・0 failures (所要の上限の検査だけが赤で、beaa9db で直した)、E2E・Performance・Issues は success。beaa9db の run は (49848684769 ほか) で Test・E2E・Performance・Issues が success (Test は runner が割り当てられず 15 分で cancelled になった job を 2 回再実行した)。Performance の regression gate は PASS で、read_stream・write_stream の throughput と CPU はどれも within noise

→ 265 (2026-12-17) で `SMBWatchCallbackFailure` を `SMBCallerCallbackError` に置き換えた (one-shot と stream の callback と共通の包み)。挙動は同じで、このテストはそのまま通る。
