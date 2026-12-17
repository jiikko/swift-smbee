# 304 (ux): 共通の dialect が無い NEGOTIATE の STATUS_NOT_SUPPORTED が「対応づけていない status」になる

起票日: 2026-12-18

## 概要

288 の G6 (ux) の検出 (G6D-01)。connect は `minimumDialect` 以上の 3.x だけを提示する。MS-SMB2 3.3.5.4 では、共通の dialect が無いサーバは NEGOTIATE を STATUS_NOT_SUPPORTED で断る。
その status は `SMBNegotiateCodec.decodeResponse` の `throwIfFailure` で `SMBError.unsupported(status: 0xC00000BB, operation: "NEGOTIATE")` になり、
文は "The server returned a status SMBee does not map (NEGOTIATE: 0xC00000BB STATUS_NOT_SUPPORTED)"、smbcli の終了コードは 1 になる。

## 詳細

- 発火条件: (a) SMB 3.0.2 までのサーバに `SMBSecurityPolicy(minimumDialect: .smb311)` で connect する。(b) SMB 2.1 までの NAS に connect する。
- 説明のある経路 (`securityPolicyNotMet` と `authenticatedUnsupportedMessage` の "SMB 2.0.2/2.1 are probe-only") は、提示していない dialect を選んだ非準拠の応答でしか通らない。
- DocC と食い違う: SessionsAndTrees は「dialect が下限より下の接続を断る」、ErrorsAndCancellation は `securityPolicyNotMet` を「policy を満たさなかった」と説明する。
  docs/coverage.md は「SMB 2.0.2/2.1 には authenticated connect が診断つきの `protocolError` を返す」と書くが、準拠したサーバでは成り立たない。
- 既存のテストは非準拠の応答だけを試す (`SMBNegotiateValidationTests.testMinimumDialectNarrowsTheOfferAndRejectsALowerSelection` は 3.0 を選ぶ応答、`SMBSessionSetupSecurityTests` は 2.1 を選ぶ応答)。
- 未実測: Samba・Windows が実際に STATUS_NOT_SUPPORTED を返すか。根拠は MS-SMB2 3.3.5.4 の記述だけ。

## 対応方針

1. 先に実測する: test/e2e/smb/guest.conf (`server max protocol = SMB3_02`) の profile に `minimumDialect: .smb311` で connect する形と、SMB 2.x だけのサーバに connect する形の 2 通りで、返る status を記録する。
   STATUS_NOT_SUPPORTED を他の理由で返す実装もありうるので、読み替えは「提示した dialect が全部断られた」と言える範囲に限る。
2. connect の中で NEGOTIATE の STATUS_NOT_SUPPORTED を読み替える。下限が SMB 3.0 より上なら `securityPolicyNotMet`、そうでなければ `protocolError(authenticatedUnsupportedMessage)`。
   公開の error の値が変わるので、api-stability の Breaking changes に行を足す。
3. テスト: header の status を 0xC00000BB にした NEGOTIATE の応答を `InMemoryTransport` に置いて connect の error を assert する。wire の扱いが変わるので smoke も回す。

(下限を下回る dialect を選んだ非準拠の応答の文は、288 の G6 で直した: 選ばれた dialect と下限を名指しする。)

## 関連

147 (dialect の比較)・118 (security policy)・201・288 (監査の記録。G6)

## 進捗

- 実測 (2026-12-18, Linux の container の Samba, profile smb302-encrypted-required = `server max protocol = SMB3_02`): `minimumDialect: .smb311` の connect (3.1.1 だけを申告) に、
  Samba は NEGOTIATE を `0xC00000BB STATUS_NOT_SUPPORTED` で返し、SMBee は `SMBError.unsupported(status: 3221225659, operation: "NEGOTIATE")` を投げていた。
- [x] commit「fix: 申告したどの dialect も話さないサーバへの connect を、最低の dialect の方針で断る (issue 304)」。NEGOTIATE の STATUS_NOT_SUPPORTED を、
  minimum が 3.0 より上なら `securityPolicyNotMet`、3.0 なら `protocolError` (SMB 3 を要るという文) にする。api-stability の Breaking changes に行を足した。smbcli の終了コードは 1 のまま。
- テスト: unit `testANegotiateThatSharesNoOfferedDialectNamesThePolicyOrTheMissingSMB3` (3 つの minimum。直す前は 3 つとも `unsupported` で red)、
  E2E `testConnectRequiringSMB311FromAnSMB302ServerFailsTheSecurityPolicy` (smb302-encrypted-required の required。直す前は red、直した後は 1 回 passed)。
- 反証 (opus, 2026-12-18): P1 なし。P3 を 3 件。
  - P3-1 (採った): DFS の resolver (`SMBDfsResolver.resolve` の `isReadAsNotDFS`) は hop の connect の `unsupported(0xC00000BB)` を「DFS でない」と読んで warning を出し、同じ失敗をもう 1 回していた。
    minimum が 3.0 より上ならその失敗で呼び出しが終わる。api-stability の行に書いた。
  - P3-2 (採った): minimum 3.0 の枝の `protocolError` は "The server's reply broke the protocol" の前置きが付き、status も落ちる。3.1.1 の申告を断る NOT_SUPPORTED は仕様どおりで壊れていない。
    commit「fix: minimum が SMB 3.0 の NEGOTIATE の STATUS_NOT_SUPPORTED は unsupported のまま投げる (issue 304)」で元の `unsupported` に戻した。
  - P3-3 (記録): `SMBProbe` は 2.0.2〜3.1.1 を申告し、方針を持たないので、NOT_SUPPORTED は `unsupported(0xC00000BB, "NEGOTIATE")` のまま。connect と揃えない。
  - 未確認: NEGOTIATE の 0xC00000BB が「共通の dialect が無い」以外の理由で返る実装 (NAS など) は読んでいない。MS-SMB2 3.3.5.4 はこの用途でだけ使う。
