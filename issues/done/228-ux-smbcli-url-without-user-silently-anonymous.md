# 228 (ux): smbcli が user の無い URL を anonymous で扱うとき、利用者に知らせず、断る文が原因と合わない

起票日: 2026-12-05

## 概要

`smbcli` に user の無い URL (`smb://host/share/…`) を渡すと、`--anonymous` を付けていなくても anonymous で接続する。user を書き忘れた利用者は、サーバの認証の失敗か権限の失敗を受け取り、原因 (user を書いていない) が分からない。
環境変数 `SMB_PASSWORD` がある状態で user を書き忘れると、「Anonymous authentication cannot be combined with a username, password, or NT hash」と断られる。利用者は anonymous を指定していないので、文が原因と合わない。
「SMB URL must include a username」と断る `guard` は、届かない位置にある。

ux 監査 (2026-12-05。forge Minimum+) の発見。2 体が独立に報告し、クロスレビューが実装で確かめた。

**user の無い URL を anonymous で扱うこと自体は、既に決めた仕様** ([done/044](044-ci-guest-anonymous-profile-is-not-covered.md) が「CLI の username なしの URL」を保証の対象に挙げ、`test/e2e/smb/guest.conf` と `.github/workflows/e2e.yml` の guest の profile が `smbcli ls smb://…/public` を `--guest` なしで打っている)。この issue が扱うのは、知らせ方と断る文。重さは low。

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

[163](../163-chore-entry-parity-audit-low-findings-and-rejections.md) は「空の username を anonymous に読み替える判断が CLI にしか無い」ことを、条件つきの記録として持っている ([147](../147-chore-polymorphism-audit-findings-and-rejections.md) は資格情報の種別の表し方の記録で、条件の出どころ)。この issue は別の面 (利用者への知らせ方と、届かない `guard`) で、資格情報の作業のときに一緒に決める。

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

- [163-chore-entry-parity-audit-low-findings-and-rejections.md](../163-chore-entry-parity-audit-low-findings-and-rejections.md)
- [147-chore-polymorphism-audit-findings-and-rejections.md](../147-chore-polymorphism-audit-findings-and-rejections.md)
- [161-bug-smbcli-shares-drops-url-password.md](161-bug-smbcli-shares-drops-url-password.md)
- [done/044-ci-guest-anonymous-profile-is-not-covered.md](044-ci-guest-anonymous-profile-is-not-covered.md): user の無い URL を anonymous で扱う決定

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1 1 件を反映した: user の無い URL を anonymous で扱うのは done/044 で決めた仕様で、CI の E2E が `--guest` なしで打っている。題・重さ・案の表を直した。P2 1 件: 147 は username の読み替えの記録ではない。
崩せなかった主張: `makeCredential` の読み (nil の username が anonymous の枝に入る・`guard let username` の else に届かない)、`SMB_PASSWORD` があるときの文。

## 進捗

- 2026-12-05: [161](161-bug-smbcli-shares-drops-url-password.md) で解消 (smbcli shares は URL の password を使うようになった)。この issue は継続

- [x] 扱いの決定 (2026-12-09): b。下の「判断」
- [x] `guard` の分割とテスト (2026-12-09): `makeCredential` は `--anonymous` の断り (「--anonymous cannot be combined with …」) と、user の無い URL に秘密を添えた断り (「A password or NT hash was given, but the SMB URL has no username …」) を分けた。user の無い URL を `--anonymous` なしで打つと、anonymous で接続し、stderr に `Warning: the SMB URL has no username, so smbcli connects anonymously (pass --anonymous to say so)` を 1 行出す (`--json` でも同じ行。docs/smbcli-json.md の診断の扱い)。`--anonymous`・`--guest` を付けたときは出さない。届かなかった `guard let username` は、user の無い URL の枝に置き換えた。環境は引数 (`environment:`)、警告の出し先も引数 (`warn:`) にした
  - テスト: `SMBCLIHelperTests.testMakeCredentialOverUserAnonymousAndSecretSources` (user × `--anonymous` × 秘密の出どころ の 16 行)。変異: 警告の呼び出しを外す → user の無い 2 行が赤 (Linux container)
  - `--anonymous` の help に、user の無い URL も警告つきで anonymous になることを書いた
  - e2e.yml の guest の step (`smbcli ls smb://…/public`、`--guest` なし) は終了コードだけを見るので、増える 1 行で落ちない (反証レビューが読んだ。push の後の E2E で確かめる)

## 判断 (2026-12-09)

ユーザー許可 (2026-12-06) によりレビューの上で推奨を採った。opus の read-only サブエージェント 1 体に反証させ、崩せなかった: b を採る (done/044 の決定と、user の無い URL を打つ script を保つ)。レビューが付けた条件 2 つを入れた: 警告は `--anonymous` を付けていないときだけ出す、方針 2・3 (断りの分割・届かない guard) を b と一緒に入れる。

## 反証レビュー (2026-12-09、opus の read-only サブエージェント 1 体)

崩せなかった主張: 断りは user × `--anonymous` × 秘密の出どころの全部の組で前と同じ結論、警告は 1 回の実行で多くて 1 回 (`watch --reconnect` は資格情報を使い回す)。
- P3 (直した): `cp`・`mv` は資格情報を作ってから (警告を出してから) 同じ share かを検査していたので、`cp smb://h/s/a smb://u@h/s/b` が「user が無い」の警告を出した後に「同じ user でない」で断られた。`sameShareEndpoints` で先に検査してから資格情報を作る形にした。順番そのもの (`run()` の中の 2 行) はテストが無い (process を起こさないと警告の出し先を見られない)

