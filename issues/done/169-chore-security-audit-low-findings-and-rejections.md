# 169 chore: security 監査 (2026-12-05) の low の発見と、外した候補の記録

起票日: 2026-12-05
関連: [164](164-security-smb311-credentialed-connect-accepts-guest-or-null-session.md), [165](165-security-signed-session-accepts-unsigned-response-without-signing-required.md), [166](166-bug-fs-full-size-information-decode-traps-on-multiplication-overflow.md), [167](167-security-smbcli-text-output-prints-server-strings-with-control-characters.md), [168](168-security-negotiate-preauth-salt-is-all-zero.md), [063](../pending/063-api-credential-password-deprecation.md), [done/117](117-feat-aes256-cipher-negotiation.md), [121](../pending/121-refactor-smbsession-state-collaborators.md), [131](131-chore-design-audit-low-findings-and-rejections.md), [134](134-refactor-dfs-resolution-embedded-in-one-shot-client.md), [146](146-chore-duplication-audit-low-findings-and-rejections.md), [147](147-chore-polymorphism-audit-findings-and-rejections.md), [163](163-chore-entry-parity-audit-low-findings-and-rejections.md)

## 概要

2026-12-05 の security 監査 (audit skill → forge Minimum+。swift-language-expert・architecture-reviewer・swiftui-test-expert の調査 +
相互の反証 + 統合) の全数勘定と、個別の issue にしなかった発見・外した候補を記録する。
監査は 123〜163 と done/021・022・028・037・118 を読んだ上で回した。どの発見もコードを読んで導いたもので、実行では再現していない。
MS-SMB2 の条文はどの体も照合していない。
同日の反証レビュー (opus) が 164〜169 を実コードと突き合わせた。164 は「方針 1 だけでは偽のサーバの経路が閉じない」、165 は 3.1.1 の攻撃の成り立ち方
(中継ではなくなりすまし) と影響しない範囲の条件、E2E の profile の有無 (`guest.conf` は既にある)、下の記録 4・7 と件数を直した。

## 全数勘定

統合の出力: high 2 / medium 4 / low 10 / 外した候補 2 / 評価が割れた点 4 (164 の重要度・164 の方針・165 の重要度と方式・記録 1 の重要度。どれも行き先の issue・記録に書いた)。
下の「外した候補」は統合の 2 つに、過去の決定に当たった 1 つ (password の消去) を足した 3 項。

| 統合の項 | 行き先 |
|---|---|
| high: 3.1.1 で資格情報つきの接続が guest / null を受け入れる | 164 |
| high: 署名の鍵がある session が無署名の応答を受け入れる | 165 |
| medium: 3.1.1 の最後の SESSION_SETUP 応答の署名を検証していない | 164 (あわせて決めること) |
| medium: FullSizeInformation の掛け算の overflow | 166 |
| medium: 保護の要求の判断が散らばっている | 165 (構造の節) と 164 |
| medium: DFS の referral 先へ資格情報を送る・TTL の上限なし | 下の記録 1 |
| low: PREAUTH の Salt が 0 固定 | 168 (2026-12-10 に解消。connect と probe が NEGOTIATE のたびに乱数を送る) |
| low: smbcli の出力の制御文字 | 167 |
| low: `--nt-hash` と URL の password が argv に載る | 下の記録 2 |
| low: `SMBCredential` の description / Mirror が秘密を出す | 下の記録 3 (063) |
| low: 列挙の API が名前を検査せずに返す | 下の記録 4 |
| low: SwiftLint の build tool plugin が library の target に付いている | 下の記録 5 |
| low: `SMBSessionSecurityContext.init` の `try? prepareSigningContext()` | 下の記録 6 |
| low: `SMBSessionSecurityContext` を actor / class へ移すときの nonce | 下の記録 7 |
| low: 3.1.1 で guest に落ちる profile・鍵があり署名を必須にしない profile が無い (`guest.conf` は 3.0.2 までで匿名の smoke 用) | 164・165 のテストの節 |
| low: `docs/smb-protocol.md` の IS_GUEST の段落 | 164 のテストの節 |

## 記録 (個別の issue にしなかった発見)

1. **DFS の referral の向き先へ同じ資格情報で接続する。向き先を絞る口は無く、cache の TTL に上限が無い** (`SMBClient.resolveDFSPath` /
   `cachedDFSReferral`。`SMBClientAPI.swift`)。重要度は medium 1 / low 2 に割れた。low とした理由: 発火が DFS を辿る API を選んだ呼び出しに限られ、
   referral 先へ認証するのは DFS の client の普通の挙動 (Windows も同じかは未確認)。medium とした理由: 悪意のあるサーバが攻撃者のホストを
   向き先に返すと、そこへ NTLMv2 の応答が送られる (オフラインの解析・中継)。164 と 165 が直れば偽のサーバとして振る舞える範囲は狭まる。
   今すぐ採れるのは DocC に「referral 先へ同じ資格情報で接続する」と書くことと、TTL に上限を付けること。向き先の allowlist・承認の callback は
   利用者が選ぶ API に留める。条件: 131 の L8 (cache の鍵・リセットの口) か [134](134-refactor-dfs-resolution-embedded-in-one-shot-client.md) に着手するとき
   → 134 (2026-12-10) は解決を `SMBDfsResolver` に切り出しただけで、referral 先へ同じ資格情報で接続することも TTL の上限も変えていない (継続)。
     1 hop 目は `host` 引数へ問い合わせるようになった (180) ので、資格情報が UNC の server 名へ送られることは無くなった
   → 131 の L8 (2026-12-11) で TTL の上限 (30 分) と doc comment (`connectFollowingDFS`) を入れた。向き先の allowlist・承認の callback は 131 に残した (継続)。
2. **`--nt-hash` の値と URL の中の password が argv に載る** (`AuthOptions` / `makeCredential`、`SMBURLParser`)。`ps` や shell の履歴から読める。
   `--nt-hash` の help と README に書き、`SMB_NT_HASH` か stdin を勧める。`--nt-hash-stdin` を足すか・URL の password を受けたときに stderr へ
   警告を出すかは判断が要る。URL の password を断る変更は [161](161-bug-smbcli-shares-drops-url-password.md) の方向とぶつかるので採らない。
   条件: 147 の「D1: 資格情報の種別」・163 の「password の読み方」と同じ作業で
3. **`SMBCredential` を `String(describing:)` / `dump` / `Mirror` に渡すと `password` と `ntHash` が出る** (`NTLM.swift`。
   `CustomStringConvertible` / `CustomReflectable` の conformance は無い。main が grep で確かめた)。[063](../pending/063-api-credential-password-deprecation.md) が
   置き換えの型でこれを扱う。063 を待たずに今の型へ conformance を足す案もある (利用者が同じ conformance を足していると重複する)。063 に残す
4. **公開の列挙の API (`SMBClientSession.list(path:)`・`SMBee.list`・`SMBClient.list` など) は `SMBDirectoryEntry.name` を検査せずに返す**。
   `SMBPath.validateDirectoryEntryName` (`package static func`) を呼ぶのは 4 か所: `SMBSession+Operations.swift` の `copyDirectory` と `deleteRecursively`・
   `SMBClientAPI.swift` の `downloadDirectoryRecursive`・`BatchCommands.swift` の `validateRemoteEntryName`。利用者が名前でローカルのパスを組むと、`..` や区切りを含む名前で外へ出うる。案: 列挙の decode の段で検査して
   検査済みの名前だけを返す (正規の名前を断らないかの実測が要る) / 検査の関数を public にして DocC に「名前はサーバ由来」と書く。
   obaket が list の名前でローカルのパスを組んでいるかは未確認。条件: 144 (名前の検査の規則) か 146 の「奇数長の UTF-16」と同じ decode を触るとき
5. **`SwiftLintBuildToolPlugin` が library の target (`Package.swift`) に付いている**。依存する側のビルドで plugin が走るか・Xcode の
   「Trust & Enable」の確認が要るかは未確認 (SwiftPM が依存先の target の plugin をどう扱うかを実測していない)。走るなら、lint を `make lint` と CI に
   寄せて target から外す。外すときは CI の lint の gate が実際に走ることを確かめる。条件: obaket の側で plugin の確認・ビルド時間が問題になったとき、または dependency の監査
6. **`SMBSessionSecurityContext.init` が `try? prepareSigningContext()` で失敗を捨て、ログも出さない** (`SMBSessionCrypto.swift`)。
   後の `prepareSigningContext()` が同じ失敗を投げる経路があるので保護は外れない。error-handling の監査で扱う
7. **`SMBSessionSecurityContext` は struct で、nonce の読み出しと加算は `seal` の中で同期に行われる**。今は nonce の再利用は起きない。
   [121](../pending/121-refactor-smbsession-state-collaborators.md) は「actor・protocol・別の executor は足さない」と決めて struct として切り出した (済み)。
   将来この型を参照型・actor に変えるなら、読み出しと加算の間に `await` を入れないこと

## 外した候補 (再提起の条件つき)

- **別のホストへの referral では、その hop で暗号化を必須にする**: 暗号化を使わない正規の DFS の構成を一律に壊す。`requireEncryption` を全部の hop に
  伝える形で足りる。再提起するなら: 暗号化の無い referral 先で実害が出た例を添える
- **decoder の中の算術 (`*` と `+`) を lint で拾う**: オフセットの `+` が大量にあり誤検出で埋まる。サーバの値どうしの掛け算は 166 の 1 関数だけ。
  再提起するなら: 同じ形の trap がもう 1 件見つかったとき
- **`password: String` をメモリから消す**: Swift では保証できない。done/037 の判断のまま

## 攻めたが見つからなかった範囲

(swift-language-expert の報告から。main は数え直していない)

- ハードコードされた秘密: `Sources` を password・secret・token・apikey の代入で引いて 0 件
- shell の実行 (`Process`・`posix_spawn`・`system`・`popen`) 0 件。正規表現の注入 (`NSRegularExpression`・`Regex`) 0 件 (glob は `fnmatch` だけ)
- transform の nonce (session ごとの counter。失敗しても消費する)・transform の検証 (flags・SessionId・OriginalMessageSize・tag の定数時間の比較)・
  暗号化した要求への平文の応答の拒否
- 応答の照合 (done/026 以降は command・session・tree も見る)・`STATUS_PENDING` の数の上限・compound の `NextCommand` の範囲・Direct-TCP の frame 長の上限
- NTLM: v1 に落ちる経路なし。乱数は `SystemRandomNumberGenerator`
- 3.0.x: VALIDATE_NEGOTIATE が署名か AEAD を必須にし、guest / null を断る
- debug のログ: 指定しなければ伏せる。暗号化した session の平文は `SMBEE_TRACE_WIRE` でも出さない
- 依存: swift-crypto・argument-parser・SwiftLintPlugins は `Package.resolved` が revision で固定 (この repo のビルドに限る。`Package.swift` は `from:` の範囲の指定で、
  依存する側は自分の resolved を使う)

## 進捗

- 2026-12-05: [161](161-bug-smbcli-shares-drops-url-password.md) で解消 (smbcli shares は URL の password を使うようになった)。この issue は継続
- 2026-12-05: [166](166-bug-fs-full-size-information-decode-traps-on-multiplication-overflow.md) で解消 (FILE_FS_FULL_SIZE_INFORMATION の溢れと負の単位数を断るようになった)。この issue は継続

- 2026-12-05: 164・165 は done (`fix(security): 資格情報つきの guest / null を全 dialect で断り、署名した要求の応答に署名を求める (issue 164・165)`)。
  上の表で 164・165 に送った medium 2 件 (3.1.1 の最後の SESSION_SETUP 応答の署名・保護の要求の判断が散らばっている) は
  [201](201-design-verify-final-session-setup-and-settle-protection-tier-once.md) へ移した。low の profile の件は smb311-signing-optional を足して解消
  → 201 は 2026-12-10 に done (残りの構造は 121 へ)

## 決着 (2026-12-10)

記録 7 項と外した候補を、今直す・行き先の issue・コードのコメントへ振り分けた。この issue に残る作業は無いので done へ移す。

| 記録 | 行き先 |
|---|---|
| 1 DFS の referral 先へ同じ資格情報・TTL の上限なし | 131 の L8 (cache の鍵・リセットの口) へ移した。134 は 2026-12-10 に done で、この点は変えていない。外した候補 (referral の hop の暗号化) も一緒に移した |
| 2 `--nt-hash` と URL の password が argv に載る | 147 の D1 (資格情報の種別) へ移した。163 の password の読み方と同じ作業 |
| 3 `SMBCredential` の description / Mirror | 063 へ移した (063 の受け入れ条件が reflection の出力を扱う) |
| 4 列挙の API が名前を検査せずに返す | 144 へ移した |
| 5 library の target の SwiftLint の plugin | 233 が持つ (依存する側でも plugin が走ることは done/064 が既に観測していた。外すかはユーザー判断)。`Package.swift` の plugin の行の直前に 064 と 233 を指すコメントを書いた |
| 6 `try? prepareSigningContext()` | 決着済み。`SMBSessionSecurityContext.init` の doc と行のコメントに理由 (`connect` が同じ失敗を投げる) があり、`unused_try_optional` の disable も理由を指す |
| 7 struct を参照型・actor に変えるときの nonce | `SMBSessionSecurityContext` の doc に「`seal` の読み出しと加算の間に `await` を入れない」を書いた |
| 外した候補: decoder の算術の lint・password の消去 | この issue に条件ごと残す (再提起の条件は上の節) |

- commit: `fix: sparse の片方だけの範囲の指定を --query でも断り、setacl --force の help から empty を外す (issue 163・169 の記録)` (記録 7 のコメント。記録 5 のコメントは done へ送る commit で 233 に合わせて直した)
- 表の 167 は 2026-12-10 に done (smbcli の stdout と stderr で制御文字を `\uXXXX` に置き換える)
