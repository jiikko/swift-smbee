# 161 bug: smbcli shares だけが URL の password を捨てる

起票日: 2026-12-05
関連: [163](163-chore-entry-parity-audit-low-findings-and-rejections.md)

## 概要

`smbcli shares` (`Shares.run`) は `makeCredential(username: endpoint.username, password: nil, auth: auth)` を呼ぶ。URL に書いた password (`smb://user:pass@host`) を使わない。
ほかのサブコマンドは `makeEndpointAndCredential` を通り、`endpoint.password` を渡す。

2026-12-05 の entry-parity 監査 (forge Minimum+) の発見 (N2)。2 体が同じ行を報告した。main が `Shares.run` と `makeEndpointAndCredential` を読んで確かめた。
`SMBURLParser.ServerURL` は `password` を持ち、`parseServerURL` は URL の password を decode して入れる (反証レビューの読み。main は型の `public var password: String?` を確かめた)。値はあるのに渡していない。
`parseServerURL` を使うサブコマンドはほかに `probe` だけで、`probe` は認証しない。

## 詳細

### 発火条件

`smbcli shares smb://user:pass@host`。password が無いものとして扱われ、`SMB_NT_HASH`・`--nt-hash` → `--password-stdin` → env の `SMB_PASSWORD` → TTY の `getpass` の順に探し、どれも無ければ ValidationError になる (反証レビューの読み)。同じ URL で `ls` は通る。
URL の password と `SMB_NT_HASH` を同時に渡すと、ほかのサブコマンドは断るが、`shares` は断らずに NT hash を使う。
`bin/e2e/smoke-real-server.sh` は userinfo を残した `SERVER_TARGET` を `shares` に渡す。`SMB_PASSWORD` を付けずに URL だけで認証を渡すと、shares の段で止まる (TTY ならプロンプトが出る)。

## 対応方針

1. server の URL を受けて (endpoint, credential) を返す関数を `makeEndpointAndCredential` の隣に置き、server の URL を受ける入口が呼ぶ (判定を `Shares.run` に写さない)
2. テスト: URL の password を使うこと、`--anonymous` と URL の password の組の扱いがほかのサブコマンドと同じことを確かめる

CLI だけの変更。smoke は要らない。

## 進捗

- [ ] 修正とテスト
