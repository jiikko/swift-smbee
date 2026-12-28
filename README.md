# SMBee 🐝

[![Test](https://github.com/jiikko/swift-smbee/actions/workflows/test.yml/badge.svg)](https://github.com/jiikko/swift-smbee/actions/workflows/test.yml)
[![E2E](https://github.com/jiikko/swift-smbee/actions/workflows/e2e.yml/badge.svg)](https://github.com/jiikko/swift-smbee/actions/workflows/e2e.yml)

A pure-Swift SMB2/3 client.

## 対応環境

- macOS 15 以降。macOS 13/14 はこの package version の deployment target 外です。
- Linux（arm64）with Swift 6.2 or later.
- iOS は対象外。`Package.swift` に宣言が無く、CI でも build していない（issue 245）。
- x86_64 Linux はサポートを段階的に外している。既存のコードはそのまま残すが、CI では確認せず、x86_64 のための新しい実装・修正はしない（2026-10-14。性能 gate を含む CI は arm64 の runner で回す）。

SMB のプロトコル / framing / NTLMv2 フロー / SMB3 の crypto framing は本ライブラリで
**自作**し、AES-CMAC / AES-GCM / HMAC / SHA などの暗号プリミティブの計算は
CommonCrypto（Apple platform）、[swift-crypto](https://github.com/apple/swift-crypto)（Linuxを含む）、
および検証用のin-repo pure-Swift実装に委ねる
（`libsmb2` のような vendored C 依存は持たない）。

## スコープ (MVP)

- 対象サーバ: **SMB 3.x サーバ**（macOS SMBX / Windows SMB Server / Samba）。現時点の自動 E2E は Samba、Windows 実機 smoke は未追加。
- dialect: authenticated operations are **SMB 3.x only**: **SMB 3.0 / 3.0.2 / 3.1.1**
  （サーバとの NEGOTIATE 結果に従う。probe は SMB 2.0.2 / 2.1 も表示できるが、SMB 2.1 以下への
  authenticated fallback は非対応。macOS 26.5.1 の SMBX では 3.0.2 を観測し、Samba では 3.1.1 profile も検証。
  Windows SMB Server は実機 smoke 未追加）
- signing / encryption: SMB 3.0.x は AES-CMAC / AES-128-CCM。SMB 3.1.1 は
  AES-CMAC で署名し (AES-GMAC は CVE-2026-126983 を受けて提示しない)、交渉結果に応じて AES-128 / AES-256 の GCM または CCM で暗号化する。
  検証した組み合わせは [互換性表](docs/compatibility-matrix.md) を参照。
- 認証: **NTLMv2**（Kerberos は対象外）
- CLI (`smbcli`) と、Obaket のような GUI アプリから使うライブラリ (`SMBee`) は同じパッケージの別 product。

## SwiftPM からライブラリを使う

[外部アプリの最小 Package.swift](Examples/PinnedConsumer/Package.swift) は依存を検証済みの完全な Git revision で固定し、
`.product(name: "SMBee", package: "swift-smbee")` を実行可能ターゲットに追加する。
[main.swift](Examples/PinnedConsumer/Sources/Consumer/main.swift) では `import SMBee` して公開 API を呼ぶ。CLI のインストールも SMB サーバーへの接続も不要。
「0.1」は [API の契約名](docs/api-stability.md) であり、この例は `from: "0.1.0"` や開発ブランチの先頭を使わない。

リポジトリのルートで次を実行すると、別のディレクトリにある新規 consumer として確認できる。SwiftPM が GitHub から依存と SwiftLint の artifact を取得するので、初回はネットワーク接続が必要。

```sh
(
  set -eu
  consumer="$(mktemp -d)"
  trap 'rm -rf "$consumer"' EXIT
  cp -R Examples/PinnedConsumer/Package.swift Examples/PinnedConsumer/Sources "$consumer/"
  cd "$consumer"
  swift package resolve
  result="$(swift run Consumer)"
  test "$result" = "Encryption required"
  printf '%s\n' "$result"
)
```

推移依存は **consumer 側** の `Package.resolved` で決まる。この smoke は一時ディレクトリごと削除する。自分のアプリに組み込む場合は、アプリの lockfile を保管・コミットする。検証した Swift・OS・依存の組み合わせは [検証記録](issues/done/286-docs-pin-and-smoke-an-external-swiftpm-consumer.md) を参照。

## 構成

- `SMBee` — ライブラリ本体
- `smbcli` — CLI（`smbcli probe smb://host` で交渉結果を表示、など）
- `SMBClientSession.upload(path:overwrite:atomicReplace:totalBytes:nextChunk:onProgress:)` — credit-aware async chunk supplier upload。`atomicReplace: true` は一時ファイルに書いてから rename で宛先を入れ替える

## ドキュメント

- [docs/smb-protocol.md](docs/smb-protocol.md) — 実装する SMB wire 仕様と一次ソース（MS-SMB2 / MS-NLMP / NIST 等）
- [docs/architecture.md](docs/architecture.md) — 内部構成と transport 抽象（既定は全プラットフォームで POSIX socket。NWConnection は明示 injection の opt-in）
- [SMBTransport requirements](Sources/SMBee/SMBee.docc/TransportRequirements.md) — custom transport の executor / non-blocking I/O / close contract
- [docs/testing.md](docs/testing.md) — テスト戦略（unit vector / コンテナ Samba で E2E: ローカル=Apple container・CI=Docker / 実サーバ smoke）
- [docs/coverage.md](docs/coverage.md) — SMBee が実装済み・未検証・未対応の SMB surface とテスト状況
- [docs/api-stability.md](docs/api-stability.md) — 0.1 public API freeze、error / concurrency / credential migration 方針
- [docs/compatibility-matrix.md](docs/compatibility-matrix.md) — Samba / macOS SMBX / Windows / NAS の実サーバ smoke 記録
- [docs/smbcli-json.md](docs/smbcli-json.md) — `smbcli --json` の出力の形（stdout / stderr の分け方・誤りの JSON）
- [docs/smbcli-exit-codes.md](docs/smbcli-exit-codes.md) — `smbcli` の終了コードと、どの誤りがどの番号になるか
- [docs/performance-resource-baseline.md](docs/performance-resource-baseline.md) — Performance の CI の基準 run と資源の測り方
- [docs/agent-performance-verification.md](docs/agent-performance-verification.md) — agent が push した後に回す CI の確認 (`bin/ci/verify-agent-push`)
- [todo2.md](todo2.md) — 現在の実装・互換性 backlog
- [issues/done/todo.md](issues/done/todo.md) — 完了済みの旧実装 TODO

## 現時点の制限

- 認証済み操作は SMB 3.x only。SMB 2.0.2 / 2.1 は probe-only で、接続時は診断付きエラーにする。
- Kerberos / GSS は未対応。現状は NTLMv2 password / NT hash / anonymous を対象にする。
- Windows SMB Server / NAS の実サーバ smoke は未完了。Samba と一部 macOS SMBX の確認が中心。
- durable handle / lease / oplock は未対応。byte-range lock はライブラリ API (`SMBClientSession.withFileLock`) と `smbcli lock` に対応するが、resilient/durable reconnect は未対応。
- CHANGE_NOTIFY の `--reconnect` は再接続後、再購読を試みる前に `overflow` を通知する。変更を取りこぼす可能性があるため、受信側で一覧を取り直す必要がある（`watch` 自体は再一覧しない）。
- DFS referral は metadata取得に加え、multi-hop auto-follow、loop detection、bounded TTL cache、path suffix rewriteに対応する。Samba msdfs E2Eは実施済みで、Windows DFSはpending。
- reparse point / symlink / mount point / LX symlink の target は `readlink` API で扱える。recursive download/copyと`smbcli mget` (`-r` の有無によらず) はreparse entryをskipし、recursive deleteはサーバがreparse pointとして見せるlinkをfollowせずlink自体を削除する (サーバが自分で辿るsymlinkは、指す先として扱う。CREATE の応答からは見分けられない)。DFS/NFS の reparse data は MS-FSCC 上 opaque (client 解釈対象外) で、DFS link の解決は `smbcli dfs` (FSCTL_DFS_GET_REFERRALS)。ライブラリの readlink は Samba 4.22 の実サーバー E2E で検証済み。macOS SMBX / Windows / NAS での手動確認は未完了。
- single-file download/upload の byte-level resume と `--verify size|hash` (SHA-256 read-back) は対応済み。sparse file は `smbcli sparse` (SET_SPARSE / hole punch / allocated-range query) と `stat`/JSON の `allocationSize` に対応 (FS 依存)。通常の get/put/copy は file size と byte content を保証する logical-content policy であり、転送時の hole topology preservation は未対応。
- keepalive は authenticated ECHO が取消以外で失敗すると、その接続の transport を閉じる。取消では接続を閉じずに keepalive を終了し、どちらの場合も keepalive 自体は再接続しない。同じセッションで `withChangeNotifications(autoReconnect: true)` が再接続に成功すると、keepalive は新しい接続で ECHO を続ける。通常の list/read/write がそのセッションを自動で再接続するわけではない。
- macOS の転送は data fork only。resource fork、Finder metadata、extended attribute、SMB alternate data stream は保存・列挙せず、Finder 相当コピーを保証しない。
- サムネイル生成などの「多数ファイルの先頭だけ読む」用途向けに `SMBClientSession.readPrefix` / `withPrefixReadStream` がある。QUERY_INFO は発行しない。`maxLength` が 64 KiB までなら、CREATE と READ を 1 つのフレームで送り、CLOSE の応答を待たないので、1 往復で返る（サーバが 2 つを 1 つのフレームで受け取らなければ、別々に送って 2 往復になる）。EOF / short success は正常終了として取れた分だけ返す best-effort で、offset 0 専用。static facade には未公開で、persistent session からのみ呼べる。`maxLength` はどちらも 64 MiB まで（それより大きい読みは `withReadStream(range:)`）。
- `SMBEE_PERF=1` で wire 診断（`[wire]` prefix・session ID 付きの first fault / victim / credit 待ち等の構造化イベント）を stderr に出せる。opt-in の開発用診断で常設ログではない。
- read・withReadStream・download、単一/再帰 upload、単一の copy、recursive download/copy/delete は、`SMBee` と `SMBClient` のどちらでも credential / credential-provider の両方で `operationTimeout` による操作全体の deadline を指定できる (transport を注入する `SMBClient` の呼び出しも同じ)。provider 版では、既存の非escaping呼び出しとのソース互換性を保つため `operationTimeout` を明示した overload を使う。`timeout` は socket I/O、`perFileTimeout` は再帰転送の各ファイルに適用され、deadline 超過は `SMBTransportError.timedOut` になる。deadline はクライアント側taskへcooperativeなキャンセルを要求し、そのtaskの終了を待ってから返るため、実際のreturnは指定時間を超える場合がある。hard wall-clock deadlineではなく、既に完了したlocal/remoteの変更もrollbackしない (例外: resume でない upload / copy が新しく作った宛先は、失敗のときに消す。`SMBee` の "Existing destinations")。mutating operationを再試行する前にdestination stateを確認すること。
- SMB1 / NetBIOS port 139 / printer share / SMB Direct(RDMA) / SMB over QUIC / multichannel / compression は未対応。

## 開発状況

設計・実装の進行中。
