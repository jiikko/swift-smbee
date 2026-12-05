# 228 (ux): smbcli が user の無い URL を anonymous で扱うとき、利用者に知らせず、断る文が原因と合わない

起票日: 2026-12-05

## 概要

`smbcli` に user の無い URL (`smb://host/share/…`) を渡すと、`--anonymous` を付けていなくても anonymous で接続する。user を書き忘れた利用者は、サーバの認証の失敗か権限の失敗を受け取り、原因 (user を書いていない) が分からない。
環境変数 `SMB_PASSWORD` がある状態で user を書き忘れると、「Anonymous authentication cannot be combined with a username, password, or NT hash」と断られる。利用者は anonymous を指定していないので、文が原因と合わない。
「SMB URL must include a username」と断る `guard` は、届かない位置にある。

ux 監査 (2026-12-05。forge Minimum+) の発見。2 体が独立に報告し、クロスレビューが実装で確かめた。

**user の無い URL を anonymous で扱うこと自体は、既に決めた仕様** ([done/044](done/044-ci-guest-anonymous-profile-is-not-covered.md) が「CLI の username なしの URL」を保証の対象に挙げ、`test/e2e/smb/guest.conf` と `.github/workflows/e2e.yml` の guest の profile が `smbcli ls smb://…/public` を `--guest` なしで打っている)。この issue が扱うのは、知らせ方と断る文。重さは low。

## 詳細

### 該当箇所

`Sources/smbcli/SMBCLI.swift` の `makeCredential(username:password:auth:)`:

- 最初の `if auth.usesAnonymousAuthentication || username?.isEmpty != false`: username が nil か空なら、`--anonymous` が無くても中に入る。中の `guard` (URL の password・NT hash・`--password-stdin`・`SMB_PASSWORD`・`SMB_NT_HASH` がどれも無いこと) を通れば `.anonymous` を返し、通らなければ上の「Anonymous authentication cannot be combined…」を投げる
- その後の `guard let username else { throw ValidationError("SMB URL must include a username") }`: ここへ来るのは username が nil でも空でもないときだけなので、else には入らない
- `SMB_PASSWORD`・`SMB_NT_HASH` を `ProcessInfo.processInfo.environment` から直接読むので、テストから環境を渡せない

### 発火条件

- `smbcli ls smb://nas/share` (user の書き忘れ): anonymous で接続し、サーバが拒めば `logonFailure` か `accessDenied` (exit 3)。anonymous を許すサーバでは、意図しない権限で操作が進む
- `SMB_PASSWORD=… smbcli ls smb://nas/share`: 「Anonymous authentication cannot be combined…」(exit 2)

### 既にある記録との関係

[163](163-chore-entry-parity-audit-low-findings-and-rejections.md) は「空の username を anonymous に読み替える判断が CLI にしか無い」ことを、条件つきの記録として持っている ([147](147-chore-polymorphism-audit-findings-and-rejections.md) は資格情報の種別の表し方の記録で、条件の出どころ)。この issue は別の面 (利用者への知らせ方と、届かない `guard`) で、資格情報の作業のときに一緒に決める。

## 対応方針

1. user の無い URL の扱いを決める (ユーザー判断):

| 案 | 何が起きるか | 今から失われるもの |
|---|---|---|
| a. `--anonymous` (か alias の `--guest`) が無ければ断る (「SMB URL must include a username (smb://user@host/share), or pass --anonymous」) | 書き忘れがすぐ分かる | done/044 の決定を改める。user の無い URL で anonymous に接続している script が、`--anonymous` を足すまで exit 2 で止まる (例: 公開の share を `smbcli ls smb://nas/pub` で見ている script)。CI の E2E の guest の step も同じ変更で直さないと落ちる |
| b. 今のまま接続し、stderr に「anonymous で接続する」と 1 行出す | done/044 の決定と script はそのまま | 書き忘れは、サーバの失敗を受けてから 1 行を読んで気づく形のまま。stderr を読んでいる script には 1 行増える |

2. 中の `guard` を原因ごとに分ける: `--anonymous` と username・password の併用と、user の無い URL と password の併用は、別の文で断る
3. 届かない `guard let username` は、1 の結果に合わせて届く形にするか消す
4. 環境の値を引数で渡す形にして、(username の有無 × `--anonymous` × password の出どころ) の表のテストを置く

`Sources/smbcli` だけの変更。`make test` を回す。a を採るなら、user の無い URL を打っている `.github/workflows/e2e.yml` の guest の step と `test/e2e/smb/guest.conf` の手順を同じ変更で直す。

## 関連

- [163-chore-entry-parity-audit-low-findings-and-rejections.md](163-chore-entry-parity-audit-low-findings-and-rejections.md)
- [147-chore-polymorphism-audit-findings-and-rejections.md](147-chore-polymorphism-audit-findings-and-rejections.md)
- [161-bug-smbcli-shares-drops-url-password.md](done/161-bug-smbcli-shares-drops-url-password.md)
- [done/044-ci-guest-anonymous-profile-is-not-covered.md](done/044-ci-guest-anonymous-profile-is-not-covered.md): user の無い URL を anonymous で扱う決定

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 1 件を反映した: user の無い URL を anonymous で扱うのは done/044 で決めた仕様で、CI の E2E が `--guest` なしで打っている。題・重さ・案の表を直した。P2 1 件: 147 は username の読み替えの記録ではない。
崩せなかった主張: `makeCredential` の読み (nil の username が anonymous の枝に入る・`guard let username` の else に届かない)、`SMB_PASSWORD` があるときの文。

## 進捗

- 2026-12-05: [161](done/161-bug-smbcli-shares-drops-url-password.md) で解消 (smbcli shares は URL の password を使うようになった)。この issue は継続

- [ ] 扱いの決定 (ユーザー判断)
- [ ] `guard` の分割とテスト
