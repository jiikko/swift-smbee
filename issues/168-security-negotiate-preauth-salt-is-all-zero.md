# 168 security: NEGOTIATE の PREAUTH_INTEGRITY の Salt が 0 固定

起票日: 2026-12-05
関連: [164](done/164-security-smb311-credentialed-connect-accepts-guest-or-null-session.md), [169](169-chore-security-audit-low-findings-and-rejections.md)

## 概要

security 監査 (2026-12-05。forge Minimum+) の発見 (3 体が一致。重要度は low)。
`SMBSession.connect` (`Sources/SMBee/SMBClient.swift`) は NEGOTIATE の `SMB2_PREAUTH_INTEGRITY_CAPABILITIES` の Salt に
`Array(repeating: 0, count: 32)` を渡す。`SMBNegotiateCodec.encodeRequest` (`Sources/SMBee/SMBNegotiate.swift`) の 2 つの overload も、
`salt` を省くと 32 byte の 0 が入る。

MS-SMB2 は Salt を乱数で埋めると定めるはずだが (2.2.3.1.1 / 3.2.4.2.2.2。**条文は未照合**)、今は毎回同じ値を送る。

## 影響 (示せている範囲)

- Salt は preauth hash の入力の一部で、hash の事前計算を難しくするためのもの。**0 固定で鍵が予測できるようになる攻撃の経路は、監査では示せていない**
  (鍵の導出には NTLM の session key が入る)。仕様からの逸脱として low に置く
- NEGOTIATE の bytes は、`connect` が `clientGuid: UUID().smbWireBytes` を毎回作るので、Salt が固定でも接続ごとに違う (反証レビューが確かめた)。
  「bytes が同じになる」ことによる影響は無く、残るのは 0 の Salt という値そのものが client の実装を見分ける手がかりになることだけ

## 対応方針

- `connect` で `SystemRandomNumberGenerator` から 32 byte を取って渡す。preauth hash は送った bytes から計算するので、整合は保たれる
- `encodeRequest` の `salt` の省いたときの値 (0) を外し、呼び出し側が必ず渡す形にする (省くと弱い値が入る引数を残さない)。
  `SMBNegotiateCodec.encodeRequest(clientGuid:messageId:salt:offeredDialects:)` は `public` なので、省いて呼んでいる利用者の source が壊れる
  (`docs/api-stability.md` では provisional な低レベルの API)。`docs/api-stability.md` の「Breaking changes」の表に書く (CHANGELOG は置かないと 244 で決めた)。
  `SMBProbe` の呼び出しと、テストの呼び出し (`grep -rn 'salt:' Tests` は 3 件。省いている呼び出しは `SMBNegotiateValidationTests` に 1 件と `SMBProbe`) を直す。テストは固定の Salt を明示で渡す
- 再接続・再試行のたびに新しい Salt を取ること (1 回取った値を使い回さない) をテストで固定する: 2 回の `connect` の NEGOTIATE の bytes から Salt を取り出し、違うこと

## テスト

- 固定の wire を期待する fixture (NEGOTIATE の要求の形を確かめるテスト) が Salt の 0 を前提にしていないかを先に挙げる
- wire を変えるので `make test` → `bin/e2e/container-samba.sh` (3.1.1 の profile を含む) → `make smoke` が要る

## 進捗

- 2026-12-05: [164](done/164-security-smb311-credentialed-connect-accepts-guest-or-null-session.md) は done (資格情報つきの接続が guest / null になったら dialect に関わらず断る)。
  この issue の Salt の扱いには影響しないので継続
- 244 で継続 (2026-12-07): 移行の記録先にした `docs/api-stability.md` の「Breaking changes」の表は 244 で置いた。この issue の Salt の扱いは変わらない
