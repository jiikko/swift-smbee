# 0355 (feat): サーバにゲストとして扱われて断った接続を、型で見分けられるようにする

起票日: 2026-12-29

## 概要

名前とパスワードを渡した接続を、サーバがゲスト (か null session) として受け入れると、SMBee は接続を断る ([164](done/164-security-smb311-credentialed-connect-accepts-guest-or-null-session.md))。
そのとき投げるのは `SMBError.protocolError` で、壊れた応答を受けたときと同じ型になる。違うのは中の英語の文だけで、`docs/api-stability.md` は文を解析しないよう求めている。
利用側は「名前とパスワードを確かめるか、ゲストとして接続してください」と案内したくても、ほかの失敗と見分けられない。`smbcli` の文と終了コードも、パスワードの誤りと食い違う。

実装はまだしない。案を決めてから入れる。

## 詳細

### 今の見え方

`smbcli ls` で測った (2026-12-29、SMB 3.1.1、Samba 4.19.5+dfsg-4ubuntu9.12)。ゲストを許す共有と許さない共有を置き、結果は 2 つの共有で同じだった。

| `map to guest` | `smb encrypt` | 誤ったもの | 終了コード | 文 |
|---|---|---|---|---|
| Never | 書かない | 名前・パスワードのどちらでも | 3 | `The server rejected the user name or password (SESSION_SETUP: 0xC000006D STATUS_LOGON_FAILURE)` |
| Bad User | どれでも | パスワード | 3 | 1 行目と同じ |
| Bad User | 書かない | 名前 | **1** | `The server's reply broke the protocol: credentials were mapped to a guest or null session (a server can map an unknown user or a wrong password to guest)` |
| Bad Password | 書かない | 名前・パスワードのどちらでも | **1** | 3 行目と同じ |
| Bad User | desired | 名前 | **1** | `The server's reply broke the protocol: SESSION_SETUP requires encryption but no SMB encryption key was negotiated` |
| Bad User | required | 名前 | 3 | `Access was denied (SESSION_SETUP: 0xC0000022 STATUS_ACCESS_DENIED)` |

- **珍しい設定ではない**。Samba のパッケージに付く `smb.conf` は、Ubuntu 24.04 (4.19.5+dfsg-4ubuntu9.12) でも Debian 13 (4.22.11+dfsg-0+deb13u3) でも `map to guest = bad user` だった。Ubuntu のパッケージの `smb.conf` を変えずに起こしたサーバでも、名前を打ち間違えると 3 行目と同じ結果になった
- **文が事実と違う**。サーバの応答は規約に反していない。MS-SMB2 の [Handling a New Authentication](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-smb2/7fd079ca-17e6-4f02-8449-46b606ea289c) は、client の RejectGuestAccess が TRUE なら、IS_GUEST の応答を「SESSION_SETUP failure」とみなして接続を終えると書く。IS_GUEST を断るのはこの規定のとおりで、null session には同じ規定が無い
- **暗号化を望むサーバ (`smb encrypt = desired`) では、別の文になる**。Samba はゲストの応答にも ENCRYPT_DATA を立て、SMBee は「暗号化を求められたのに鍵が無い」の検査を、ゲストの断りより先に行う
- **利用側で起きること**。`SMBError` の case を 1 つずつ自分の error に写す利用側は、この断りを壊れた応答と同じに扱うしかない。ゲスト用の共有に適当な名前で入っていた人は、164 (2026-12-05) より前の SMBee なら SMB 3.1.1 でつながったが、それより後ではこの文で断られる

### 既に決めたこと

- 断ること自体は変えない (164 のユーザー決定、2026-12-05)。名前とパスワードを渡した接続のゲスト扱いを許す指定を足す案 (164 の方針 2) は採られなかった。ゲストで接続する利用側は `SMBCredential.anonymous` を渡す
- `requireEncryption` を渡した接続は `securityPolicyNotMet` のままにする ([118](done/118-feat-security-policy-and-negotiated-state-api.md) の P3-3。DocC の SessionsAndTrees もそう約束している)。その利用側は、この issue の後も、暗号化に対応しないサーバとゲスト扱いを見分けられない
- [201](done/201-design-verify-final-session-setup-and-settle-protection-tier-once.md) の「ユーザー決定」の節 (2026-12-06) に、「資格情報つきで IS_GUEST が来たときの検査の順は、164 の判定 (`protocolError` / `securityPolicyNotMet`) を先に置き、error の型を変えない」とある。署名の検査を足すときに、ゲストの断りの error を変えないための条件と読める。
  この issue は `protocolError` の方の型を変える提案なので、**採るならこの条件を改める**。署名の検査より先に断る順は変えない

## 対応方針

| 案 | 何が起きるか | 失うもの・懸念 |
|---|---|---|
| a. `SMBError` に case を足す (`credentialsMappedToGuest`、関連値なし) | 利用側が `catch` と `switch` で見分けられる。文から「応答が規約に反した」が消える。`SMBFailureKind` を `.authentication` にすれば、`smbcli` の終了コードもパスワードの誤りと同じ 3 になる | 今 `protocolError` を catch している所には来なくなる。網羅の `switch` は case を割り当てるまで compile が止まり、素の `default:` を持つ `switch` では警告も出ずにそこへ移る。終了コード 1 を見ている script は 3 を受け取る |
| b. `logonFailure` を投げる | `logonFailure` を扱っている利用側は、何も変えずに「名前かパスワードが違う」と出せる。終了コードは 3 になる | ゲストで接続する案内を出し分けられず、この issue の目的を満たさない。サーバの status は成功なので、関連値の `status` に入れる値が無い |
| c. `protocolError` のまま、見分けるための property を `SMBError` に足す | 今の `catch` と `switch` は何も変わらない。201 の条件を改めずに済むのはこの案だけ | property の中が文の比較になる。「応答が規約に反した」という文と終了コード 1 は、別に直さないと残る |
| d. `securityPolicyNotMet` を、ポリシーを渡していない接続にも使う | case が増えず、網羅の `switch` はそのままでよい。ポリシーを渡さない利用側は見分けられる | ポリシーを渡す利用側は見分けられない。「渡したポリシーを満たさない」という意味が広がり、渡していない人に「security policy」の文が出る。終了コードは 1 のまま |
| e. 断った理由を関連値に持つ case を足す | 「範囲外」に挙げた断りを後から足しても、`SMBError` の case は増えない | 見分ける用があるのは今のところゲストだけで、公開の型が 1 つ増える |

推奨は a。

- session の断りを `SMBError` の case にした前例は、118 の `securityPolicyNotMet`。ローカルの失敗を `SMBError` に入れなかった理由 (`SMBError` の分類に収まらない。[303](done/303-design-local-destination-failure-types.md)) は、session の断りには当たらない
- [209](done/209-bug-with-file-lock-returns-success-after-session-closed-during-body.md) は case を足さずに済ませたが、それは同じ形の失敗を表す `cleanupFailed` が既にあったから。この断りを表せる case は無い
- `docs/api-stability.md` が case を足してよいと書くのは 0.x の間なので、1.0 の前に決める

a を採るときに決めること (先頭が推奨):

- **null session**: 同じ case にする。利用者の次の操作は同じなので、どちらだったかは持たせない
- **応答に ENCRYPT_DATA も立っているとき** (表の `desired` の行):
  1. 「暗号化を求められたのに鍵が無い」の検査 (`requireEncryptionKeyIfDemanded` の 2 つ目の `if`) を、ゲストと null session の断りの後へ移し、これも新しい case にする。どちらの順でも接続は断られ、ポリシーの断りが先なのも変わらない。今の順を固定しているテストは `SMBSessionHandshakeTests.testAMissingEncryptionKeyIsReportedBeforeTheGuestMapping`
  2. 順を変えず、この組み合わせは `protocolError` のままにする。この設定のサーバでは、名前の誤りが「暗号化を求められたのに鍵が無い」と出続ける
- **文**: 次のどれか
  1. `The server logged on a guest or null session instead of this user: check the user name and password, or connect anonymously`
  2. `The server mapped the user name and password to a guest or null session (a server can do this for an unknown user or a wrong password)` (今の文から前置きを外した形)

### 直す所 (a の場合)

- `Sources/SMBee`: `SMBError.swift` (case と DocC)・`SMBSessionHandshake.swift` の `establish`・`SMBErrorDescription.swift`・`SMBFailureKind.swift`。後の 2 つは網羅の `switch` なので、書き漏らすと compile が止まる
- `SMBFailureKind` を `.operationFailed` から `.authentication` に変えて答えが変わるのは、終了コードだけ (process の終了コード・`--json` の `exitCode`・公開の `SMBCLIExitCode.code(for:)`)。再接続・再試行・後片付け・再帰の中断の判断は変わらない (`SMBFailureKind` を読む `switch` 8 か所と `==` 2 か所を読んで確かめた。2026-12-29)
- テスト: `SMBNegotiateValidationTests` の 3 本 (`testCredentialMappedToGuestOrNullFailsOnEveryDialect`・`testASessionWhoseConnectWasRefusedSendsNoTreeConnect`・`testSMB311GuestMappingIsRefusedAsGuestBeforeTheSignedCheck`)、上に挙げた `SMBSessionHandshakeTests` の 1 本、E2E の `SMBSessionProtectionE2ETests.testCredentialsMappedToGuestAreRefused`、case の写しを持つ `SMBFailureKindTests` と `SMBErrorDescriptionTests`、`SMBCLIOutputTests.testSMBErrorExitCodeMapping`
- 文書: `docs/smb-protocol.md`・DocC の SessionsAndTrees と ErrorsAndCancellation・`docs/api-stability.md` の「Error contract」・`docs/smbcli-exit-codes.md` の 3 の行
- `docs/api-stability.md` の「Breaking changes」: case の追加はこの表に書かない決まりなので、書くのは次の 2 つ。この表は 2026-12-07 の変更から始まり、164 の変更は載っていないので、「SMB 3.1.1 では、164 より前はゲストとして接続できた」も添える
  - 名前とパスワードを渡した接続が、`protocolError` の代わりに新しい case を投げる
  - `SMBCLIExitCode.code(for:)` が、この断りに 1 でなく 3 を返す

### 受け入れ条件

- [ ] 名前とパスワードを渡した接続がゲスト・null session にされたとき、3.0・3.0.2・3.1.1 のどれでも新しい case で断られる (応答に ENCRYPT_DATA も立つときは、上で決めたとおり)
- [ ] `requireEncryption` を渡した接続は `securityPolicyNotMet` のまま
- [ ] 3.1.1 の署名の旗の検査より先に断る順 (201) は変わらない
- [ ] 実サーバで新しい case になる: `bin/linux-test e2e guest` (3.0.2) と `bin/linux-test e2e smb311-signing-optional` の `testCredentialsMappedToGuestAreRefused`。smoke の 3 プロファイルはどれも `map to guest = never` で、この断りを通らない
- [ ] `smbcli` の終了コードが 3 になり、文に「broke the protocol」が出ない。今の E2E は知らない名前で `smbcli` を起こさないので、`bin/e2e/client-steps.sh` の guest の段に足す
- [ ] 上の文書を直した

送るものは変わらないが、`Sources/SMBee` を変えるので `make test` と E2E の smoke も回す。

## 範囲外

- connect の途中で `protocolError` になるほかの断り (サーバが SMB 2.x を選んだ・ゲストでない接続で、暗号化を求められたのに鍵が無い・3.1.1 の最後の応答に署名の旗が無い)。見分けたい利用側がいるかは調べていない
- 匿名の接続が `smb encrypt = desired` のサーバで断られること。鍵の無い session で暗号化を求められたら断ると、[098](done/098-ci-samba-compat-guest-job-fails-every-run.md) で決めている。`smbclient -N` (4.19.5) も、同じサーバの共有を一覧できなかった (`NT_STATUS_INVALID_PARAMETER_MIX`、2026-12-29)

## 関連ファイル

- `Sources/SMBee/SMBSessionHandshake.swift`: `Authenticated.establish(security:)` の `.mappedToGuestOrNull` と `requireEncryptionKeyIfDemanded`
- [223](done/223-bug-unmapped-ntstatus-reported-as-unsupported.md): 口座の状態の status を `.authentication` (終了コード 3) に入れた前例
- [304](done/304-ux-negotiate-not-supported-explains-dialect.md): 規約どおりの断りに「broke the protocol」の前置きが付くのを避けた前例

## 進捗

- [x] 反証レビュー (opus、2026-12-29): P1 は 0 件、P2 が 5 件、P3 が 8 件。推奨の a を覆す指摘は無かった。13 件とも本文に反映した。ENCRYPT_DATA も立つ応答は、指摘を受けて実サーバで測り、表に足した
- [ ] 案を決める (201 の条件を改めるので、ユーザーに確認する)
- [ ] 実装
