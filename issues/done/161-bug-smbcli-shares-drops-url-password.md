# 161 bug: smbcli shares だけが URL の password を捨てる

起票日: 2026-12-05
関連: [163](../163-chore-entry-parity-audit-low-findings-and-rejections.md)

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

- [x] 修正とテスト
- [x] push と verify-agent-push (4233d83 で rc=0。2026-12-05)

## 結果 (2026-12-05)

commit `fix(smbcli): shares も URL の password を使う (issue 161)`:
- `makeServerEndpointAndCredential(url:auth:)` を `makeEndpointAndCredential` の隣 (`Sources/smbcli/SMBCLI.swift`) に置いた。`parseServerURL` の結果の `endpoint.password` を
  `makeCredential` に渡す。`Shares.run` はこれを呼ぶ (判定を `Shares.run` に写していない)
- 挙動の変化: URL の password と `SMB_NT_HASH` を同時に渡すと、ほかのサブコマンドと同じく断る。`smb://:pass@host` (空の user) は前は anonymous で通ったが、
  share の URL と同じく ValidationError になる (反証レビューの読み。実行しては確かめていない)

テスト (`SMBCLIHelperTests`):
- `testServerURLCredentialUsesTheURLPasswordLikeTheShareURL`: server の URL と share の URL で、同じ userinfo から同じ credential (user・password・domain) ができる
- `testSharesCommandUsesTheURLPassword`: 空の transport (`InMemoryTransport(mode: .eofWhenDrained)`) を `SMBTransportTestOverride.factory` で差し込み、`Shares.parse(["smb://user:pass@server"]).run()` が
  ValidationError で止まらず transport まで届くことを見る。`SMB_PASSWORD` / `SMB_NT_HASH` があるときと、stdin が端末のとき (退行すると password を聞いて待つ) は skip
- 変異 (mutate-verify): `Shares.run` を `password: nil` に戻すと `testSharesCommandUsesTheURLPassword` が red

`--anonymous` と URL の password の組は `makeCredential` を共有するので、ほかのサブコマンドと同じ扱いになる。対応方針 2 のこの組のテストは足していない (判定は共有した 1 つの関数にある)。CLI だけの変更で smoke は要らない。

反証レビュー (opus 1 周 + 指摘を直した commit の 2 周目):
- 壊せなかった: URL の password を捨てる入口は他に無い (credential は全部 `makeCredential` を通り、呼び出し元の 3 関数はどれも `endpoint.password` を渡す。`parseServerURL` を使うのは `Shares` と認証しない `Probe` だけ)。
  `Move` / `Copy` は destination の URL の password を見ないが、`validateSameShare` で同じ user を要求し、credential は source から作るので実害は無い
- 採った: P3「stdin が端末だと、退行が red ではなく password の入力待ちになる」→ commit `test: 読み取りだけの共有の E2E を smb302 の必須のテストに入れる (issue 177・161)` で skip の guard を足した
  (120 秒の `SMBTestHangWatchdog` で最後は失敗するので、緑にはならなかった)
