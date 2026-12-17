# 063: Deprecate direct `SMBCredential.password` access before 1.0

## Problem

`SMBCredential` must retain password material until authentication completes, but its
mutable public `password` property lets consumers read and replace that material. This
widens the accidental API surface and makes secret lifetime harder to reason about.

Removing or restricting the property immediately would break pre-1.0 source users.

## Migration plan

1. Keep `SMBCredential(username:password:domain:)` and credential-provider APIs as the
   supported ways to supply a password during the 0.1 series.
2. Add a replacement credential representation whose secret storage is not publicly
   readable. It must continue to support password, NT hash, and anonymous credentials
   without exposing plaintext through reflection-oriented descriptions or debug output.
3. Deprecate direct reads and writes of `SMBCredential.password` only after that
   replacement ships, with a compiler message naming the migration API.
4. Remove the public property at 1.0 at the earliest. Keep initializer/provider source
   migration documented in the "Breaking changes" table of `docs/api-stability.md` (issue 244).
5. Retain the regression that an authenticated session releases its credential material
   after setup, and keep debug/wire output redaction tests green.

## Compatibility decision

The property is frozen for 0.1 source compatibility but is not part of the intended 1.0
surface. A deprecation attribute without a usable replacement is explicitly disallowed.

## Progress

- 244 で継続 (2026-12-07): the "Breaking changes" table in `docs/api-stability.md` now exists (added in 244). This issue's migration is still open.
- 201 で継続 (2026-12-10): connect は `isAnonymous` が true で username・password・NT hash を持つ資格情報を断るようになった。匿名と名前・秘密を同時に持てない表し方は、この issue の手順 2 で作る。

## 記録の監査から移したもの (2026-12-10)

- [169](../done/169-chore-security-audit-low-findings-and-rejections.md) の記録 3: 今の `SMBCredential` を `String(describing:)`・`dump`・`Mirror` に渡すと `password` と `ntHash` が出る (`NTLM.swift`。`CustomStringConvertible`・`CustomReflectable` の conformance は無い)。
  置き換えの型で扱う。今の型へ conformance を先に足す案は、利用者が同じ conformance を足していると重複するので採っていない
- 147 から移した (2026-12-17。147 を閉じるため。手順 2 で資格情報の種別を作るときに一緒に扱う):
  - [163](../done/163-chore-entry-parity-audit-low-findings-and-rejections.md): password の読み方が入口で違う。stdin は前後の CR / LF を落とし、env は落とさない。TTY の `getpass` は長い入力を切り詰めうる (macOS で未実測)。
    正規化を 1 つの関数にする。`getpass` を自前の termios に替える案は、シグナルで抜けたときに echo を戻す後始末が要るので、`readpassphrase(3)` と比べてから
  - 163: 空の username を anonymous に読み替える判断が CLI の `makeCredential` にしか無い。実サーバが空の username をどう扱うかは未確認
  - [169](../done/169-chore-security-audit-low-findings-and-rejections.md) の記録 2: `--nt-hash` の値と URL の中の password が argv に載り、`ps` や shell の履歴から読める (`AuthOptions` / `makeCredential`、`SMBURLParser`)。
    `--nt-hash` の help と README に書き、`SMB_NT_HASH` か stdin を勧める。`--nt-hash-stdin` を足すか・URL の password を受けたときに stderr へ警告を出すかは判断が要る。
    URL の password を断る変更は done/161 の方向とぶつかるので採らない
  - 147 の資格情報の種別: `SMBCredential` は種別を `isAnonymous`・`ntHash` の組で表し、使う所で anonymous → ntHash → password の順に読む。手順 2 の型に internal の `Kind` を持たせる (順は今と同じ)。条件はコード (`NTLM.swift` の `SMBCredential` の直前のコメント) にも書いた
- 2026-12-17: 置き換えの型を作るのは 1.0 の直前まで保留 (ユーザー決定 2026-12-17: 「1.0 の直前まで保留」)。それまで `SMBCredential` の `password`・`ntHash` は
  `String(describing:)`・`dump`・`Mirror` に出たまま (上の 169 の記録 3)。再開の trigger: 1.0 の公開 API を固める作業を始めるとき
