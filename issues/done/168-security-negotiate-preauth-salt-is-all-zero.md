# 168 security: NEGOTIATE の PREAUTH_INTEGRITY の Salt が 0 固定

起票日: 2026-12-05
関連: [164](164-security-smb311-credentialed-connect-accepts-guest-or-null-session.md), [169](../169-chore-security-audit-low-findings-and-rejections.md)

## 概要

security 監査 (2026-12-05。forge Minimum+) の発見 (3 体が一致。重要度は low)。
`SMBSession.connect` (`Sources/SMBee/SMBClient.swift`) は NEGOTIATE の `SMB2_PREAUTH_INTEGRITY_CAPABILITIES` の Salt に
`Array(repeating: 0, count: 32)` を渡す。`SMBNegotiateCodec.encodeRequest` (`Sources/SMBee/SMBNegotiate.swift`) の 2 つの overload も、
`salt` を省くと 32 byte の 0 が入る。

MS-SMB2 3.2.4.2.2.2 は「Salt buffer SHOULD<134> be initialized to an implementation-specific number of bytes generated for this request by a cryptographically secure pseudo-random number generator」と定める (2026-12-10 に repo の `docs/references/ms-smb2.pdf` で照合。脚注 <134>: Windows 10 / Server 2016 以降は 32 byte)。2.2.3.1.1 は Salt の形式の定義。今は毎回同じ値を送る。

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

- 2026-12-05: [164](164-security-smb311-credentialed-connect-accepts-guest-or-null-session.md) は done (資格情報つきの接続が guest / null になったら dialect に関わらず断る)。
  この issue の Salt の扱いには影響しないので継続
- 244 で継続 (2026-12-07): 移行の記録先にした `docs/api-stability.md` の「Breaking changes」の表は 244 で置いた。この issue の Salt の扱いは変わらない
- 2026-12-10: 対応した。commit は 2 つ。
  - `fix(security): NEGOTIATE の PREAUTH の Salt を接続ごとの乱数にする (issue 168)`
  - `test: probe の Salt も検査し、doc コメントを offeredDialects に戻す (issue 168 の反証レビュー)`
  - `SMBNegotiateCodec.makePreauthSalt()` は、NEGOTIATE のたびに 32 byte の乱数を作る。`connect` と `SMBProbe.probe` はこれを渡す。
    再接続は新しい session の `connect()` を通るので、毎回新しい値になる
  - `encodeRequest` の 2 つの overload から、`salt` の省略時の値を外した。`docs/api-stability.md` の「Breaking changes」の表に書いた
  - NTLM の private な `randomBytes` を `SMBRandom.bytes` に移し、NTLM と Salt の両方がこれを使う (`SystemRandomNumberGenerator`)
  - 固定の wire を期待する fixture のうち、Salt の 0 を前提にしたものは無かった。`SMBNegotiateCodecTests` は元から `0xaa` を明示している
- 受け入れ:
  - [x] connect と probe の Salt が、32 byte・0 でない・2 回で違う: `testEachConnectSendsAFreshNonZeroPreauthSalt` と
    `testEachProbeSendsAFreshNonZeroPreauthSalt`
  - [x] 変異で赤を確かめた (Linux)。テストは変異ごとに狙ったものだけが赤になった
    - s1: connect の salt を 0 に戻す
    - s2: Salt を `static let` で使い回す
    - p1: probe の salt を 0 に戻す
  - [x] unit 全体 (Linux): 1231 本・skipped 32・失敗 0
  - [x] `make lint`: 違反 0
  - [x] macOS の `swift build` (CommandLineTools) が通った
  - [x] E2E (Linux container の Samba): `SMBeeE2ETests` が緑
    - smb302-encrypted-required: 27 本・skip 3
    - smb311-signing-required: 27 本・skip 11
    - `make smoke` はこの Mac では動かないので、これで代えた
- 反証レビュー (opus): P1・P2 は無し。P3 が 2 件で、どちらも 2 つ目の commit で直した
  - P3-1: doc コメントの位置ずれ
  - P3-2: probe の Salt を検査するテストが無かった
  - 壊せなかった観点:
    - 0 や固定の Salt が残る経路は無い。`encodeRequest` を本番で呼ぶのは connect と probe の 2 か所だけ
    - preauth hash と送る bytes は食い違わない。`sendPreauthRequest` が、送る配列をそのまま hash に入れる
    - 公開面と条番号は合っている
  - 乱数の質 (CSPRNG か) はテストでは確かめられない。旧実装の `UInt8.random` も `SystemRandomNumberGenerator` を使っていたので、後退はしていない
