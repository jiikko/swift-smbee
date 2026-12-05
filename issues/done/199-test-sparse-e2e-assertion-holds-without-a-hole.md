# 199 (test): sparse の E2E の assert が、穴が開かなくても成り立つ

起票日: 2026-12-05

## 概要

`SMBeeE2ETests.testSparseFileZeroRangeAndAllocatedRanges` は、256 KiB のファイルの中ほど 64 KiB を `zeroRange` で穴にし、割り当て済みの範囲の合計を assert する。
assert は `XCTAssertLessThanOrEqual(allocated, 256 * 1024)` で、ファイル全体が割り当て済みのまま (穴が開いていない) でも成り立つ。
`zeroRange` が何もしなくなっても、`allocatedRanges` が全体を 1 つの範囲で返しても、このテストは通る。
さらに、FSCTL の encode が壊れてサーバが要求を拒んだときは、失敗ではなく XCTSkip で終わる (下の「skip の範囲」)。

false-green 監査 (forge Minimum+。2026-12-05) の発見。分類は F1 (判定できないものを合格にする)。あわせて、実サーバ向けの smoke の sparse の段の同じ形を書く。

## 詳細

### E2E のテスト

該当: `Tests/SMBeeTests/SMBeeE2ETests.swift` の `testSparseFileZeroRangeAndAllocatedRanges`

- 直前のコメントは「穴にした領域が、全部割り当て済みと報告されてはならない: 割り当て済みの byte が全体より少ないか、穴が範囲を分ける」と書いている。assert はそのどちらも確かめていない (`<=` なので全体と同じ値でも通る)
- **skip の範囲**: テストは `SMBError.unsupported` を catch して XCTSkip にする。`SMBErrorMapper.map` (`Sources/SMBee/SMBError.swift`) は、対応表に無い NTSTATUS を全部 `.unsupported` にする (`default:`)。
  FSCTL の encode の退行でサーバが `STATUS_INVALID_PARAMETER` などを返しても `.unsupported` になり、テストは skip で終わる。コメントが想定しているのは `STATUS_INVALID_DEVICE_REQUEST` (backend が対応していない) だけ
- CI はこのテストの skip を見ていない (`required_test` は 4GiB の境界の 1 件だけ)。今は run 47453876994 の smb302 の full の job で passed (反証レビューがログで確かめた)
- 名指ししている退行: `setSparse`・`zeroRange`・`allocatedRanges` の FSCTL の codec と、穴の範囲の読み取りの退行
- 発火条件: (a) `zeroRange` の offset / length の encode が壊れて別の範囲を 0 にする・何もしない。または `allocatedRanges` の decode が範囲を取り違える。どちらも合計は 256 KiB 以下になり、通る
  (b) 3 つの FSCTL のどれかの encode が壊れ、サーバが対応表に無い status で拒む。skip で終わり、job は成功する
- その退行を当てたら red になるか: 未確認 (式を読んだ結果。壊した実装で E2E を回してはいない)。red になるのは、decode が throw する・対応表にある status (アクセス拒否 など) で落ちる・合計が 256 KiB を超える、のどれかだけ

### 実サーバ向けの smoke

該当: `bin/e2e/smoke-real-server.sh` の `smoke_step="sparse capability"` の段

- `smbcli sparse --set-sparse --query` が 0 以外で終わると、理由を見ずに `unsupported by server/filesystem (non-fatal)` と記録して先へ進む
- 接続の失敗・認証の失敗・codec の退行による失敗も「サーバが対応していない」として記録される
- このスクリプトは手で回す Tier 3 の smoke (CLAUDE.md「CI とローカルの分担」) で、CI の関門ではない。記録の正しさの問題として low

## 対応方針

1. E2E: CI の profile でサーバが穴を返すことを先に 1 回実測する (`SMBEE_DEBUG=1` のログか、テストに一時的に範囲を出させる)
   - 返すなら、返った範囲が穴の区間 [64 KiB, 128 KiB) と交わらないこと、か `allocated < 256 * 1024` を assert する
   - 返さない (Samba の backend が穴を報告しない) なら、その profile ではこのテストが確かめられるのは「FSCTL が成功する」までだとコメントに書き、assert をそれに合わせる。
     「穴が報告されなければ XCTSkip」にはしない (codec の退行と、サーバが報告しないことを同じ skip にしてしまう)
   - skip にするのを、backend が対応していないことを表す status (`STATUS_INVALID_DEVICE_REQUEST`・`STATUS_NOT_SUPPORTED`) に絞る。それ以外の `.unsupported` は失敗にする。
     CI の profile では通ると分かっているので、`e2e.yml` の「通ることを要求するテスト」に入れる案もある ([183](../183-test-operation-deadline-e2e-class-never-runs.md) の追記)
2. smoke: `docs/smbcli-exit-codes.md` には「対応していない」だけを表す終了コードが無い (`unsupported` は 1 で、`protocolError` などと同じ。分かれているのは認証 3・未検出 4・接続 5)。
   終了コードが 3・4・5 のときは失敗にし、1 のときだけ unsupported と記録する (1 の中の区別は付かないままになる)。区別まで要るなら、smbcli の出力の status で判定するか、専用の終了コードを足す
3. 直した後に、`zeroRange` を何もしない形に壊して E2E が red になることを確かめる (ユーザーか、E2E を回せる環境で)

## テスト

- 上の 1 の assert そのものが回帰テスト。変異は 3
- `allocatedRanges` の decode は unit の fixture でも固定できる (既にあるかは未確認)

production は変えない。E2E のテストを変えるので、`bin/e2e/container-samba.sh` で 1 回回す。

## 関連ファイル

- `Tests/SMBeeTests/SMBeeE2ETests.swift`
- `bin/e2e/smoke-real-server.sh`・`docs/smbcli-exit-codes.md`
- [done/076](076-refactor-e2e-sentinel-constants-single-source.md) (「sparse 性が assert されていない」と記録しているのは 4GiB の fixture の話で、このテストとは別)

## 進捗

- [x] CI の profile で穴が返るかの実測: container の Samba (smb302-encrypted-required、2026-12-06) で `testSparseFileZeroRangeAndAllocatedRanges` が通り、返った範囲は `[[0, 64 KiB], [128 KiB, 128 KiB]]` と一致した
- [x] assert を、返った範囲が `[[0, 64 KiB], [128 KiB, 128 KiB]]` と一致する形にする (zeroRange の範囲の取り違え・何もしない・allocatedRanges の decode の取り違えで変わる)
- [x] skip にする status を `STATUS_INVALID_DEVICE_REQUEST`・`STATUS_NOT_SUPPORTED` に絞る (ほかの `.unsupported` は失敗)。`e2e.yml` の smb302 の required_test に入れた
- [x] smoke の sparse の段: 終了コード 3・4・5 は失敗にし、1 だけを「対応していない、か終了コード 1 の別の失敗」と記録する (最後の行を添える)
- [x] zeroRange を何もしない形に壊して E2E が red になることを確かめた (`mutate-verify`。`SMBClientSession.zeroRange` の `setZeroData` を消すと `[[0, 262144]]` が返って赤)
- [x] push と verify-agent-push: verify-agent-push 43c2af9 rc=0 (Test・E2E・Performance 成功。ca9e4a3 の analyzer の失敗は 43c2af9 で直した)
