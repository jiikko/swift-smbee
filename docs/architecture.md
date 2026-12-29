# SMBee — 内部アーキテクチャ

## transport 抽象（決定 2026-06-29）

SMB のプロトコル/framing/session コードは **transport に依存しない**。バイト列を運ぶ層を
**protocol で抽象化**し、プラットフォームで実装を差し替える。

```
SMBSession / NEGOTIATE / SESSION_SETUP / TREE_CONNECT / CREATE / READ / WRITE ...
        │  (依存するのは下の protocol だけ)
        ▼
protocol SMBTransport            // TCP 445 上の双方向バイトストリーム
  - connect(host:port:) async throws
  - send(_ bytes:) async throws
  - receive(maxLength:) async throws -> [UInt8]   // or AsyncStream
  - close()
        ▲                         ▲
        │                         │
 NWConnectionTransport      POSIXSocketTransport
 (opt-in / 明示 injection)   (既定。macOS 本番 / Linux CI / E2E 共通)
```

### なぜ抽象化するか

- **既定の transport は全プラットフォームで `POSIXSocketTransport`**
  （`SMBClient.resolvedTransportFactory` が OS 分岐なしで返す）。macOS の本番 consumer
  （obaket）も `makeTransport` を渡さないため POSIX を使っている（2026-07-29 の issue 072
  調査で確定した実態。かつて本ドキュメントは「macOS 本番は NWConnection」と書いていたが、
  それは実装されなかった構想であり実態と乖離していたため訂正した）。
- **CI の E2E** は **Linux runner + Docker の Samba** で回す（無料・再現可能）。Linux では
  `Network.framework` が無いため POSIX 一択。
- 両者を `SMBTransport` protocol の差し替えで吸収する。SMB の本体ロジックは
  一切プラットフォーム分岐を持たない。`NWConnection` へ切り替えたい場合は
  `makeTransport` で明示的に注入する（省電力・接続管理を優先したい場合の opt-in）。

### 実装方針

- `SMBTransport` は SMB に固有の概念を持たない（純粋に「接続して send/receive」だけ）。
  direct-TCP の **4 byte length framing** は `DirectTCPFraming` としてtransportの外側に実装済み。
  protocol 契約として「同時 send 可・各 send の byte 列は非交錯・同時 send 間の順序は未規定」を
  明文化してある（issue 072）。
- `NWConnectionTransport`: `#if canImport(Network)` でガード。既定では使われない（明示 injection）。
- `POSIXSocketTransport`: Linux + macOS 両対応の**既定実装**。SwiftNIO依存は採用していない。
  送信は serial executor で frame 単位に直列化し（issue 072）、fd の physical close は
  descriptor lease が drain した後に一度だけ行う（issue 073）。`close()` は「terminal 化と
  blocking I/O interrupt の開始」であり、同一 instance の再接続は不可（one-shot）。
- テスト（unit）は transport を **in-memory fake / loopback** に差し替えて framing を検証できる。
  POSIX の writer / reader / lifecycle hook は internal injection seam を持ち、送信交錯・
  lease・poison の決定論的テストに使う。

### session の reader（issue 010 M3）

- `SMBSession` は一つの transport lifetime に一つの generation と reader handle を所有する。
  同じ wire session を再接続することはない。one-shot の再試行や永続セッションの watch 再接続は新しい
  `SMBSession` と transport を作る。
- reader は需要駆動で、MessageId を付けた要求のうち、final をまだ受けていないもの（送信中のものと、取消後の
  final 待ちも含む）がある間だけ受信する。最後の応答待ちが無くなったことは dispatch 後に同期で確認し、
  reader を dormant に戻す。dormant 中に着いた frame は、次に reader が起きるまで transport に残る。
- reader の受信ループは session actor に隔離され、reader Task は session を強参照する。framing、復号、
  generation の確認と応答の照合は同じ actor で行う。1 frame の検証から相関状態の確定までは await を挟まず、
  credit の付与はその後で行う。credit window に待機者がいるなど同期の付与ができない場合は await する。
  応答待ちのまま session を手放すと reader が session を保持し続けるため、中断には明示の close が要る。
- reader は自分が現在の reader (generation と handle) か確かめてから受信する。dormant にした後で
  古い Task が戻りきる前に次の reader が起きても、close はすべての reader Task を join する。
- 要求を送るのは session に 1 つの sender loop だけ。NEGOTIATE・SESSION_SETUP も SMB CANCEL もここから送る。
  送るのを待つ要求と CANCEL は `SMBSendQueue` にあり、CANCEL が先に出る。
- close は generation を terminal にしてから transport を閉じ、reader、sender loop、
  connect と credit waiter の終了を待つ。graceful disconnect は、取り消した要求の最終応答と、応答を待たずに送った
  CLOSE の応答がそろってから TREE_DISCONNECT / LOGOFF を送り、その response を受け取ってから close する。reader が受信中に起きた fault / EOF は pending 件数に関係なく
  wire を terminal にし、transport を閉じる。dormant 中は受信しないので、idle 中の EOF は次の request の
  送信または受信で見つかる。
- `SMBTransport.close()` は未完了 connect / send / receive を相手側の応答待ちなしで終了させ、
  以後の I/O を拒否する契約を持つ。外部 conformer がこの要件を守らない場合、session teardown
  の join はその conformer の operation 完了に依存する。
- full-send の完了通知より先に来た正当な final は、その要求の記録に保持する。応答の受理と caller への
  完了通知は別で、後者は送信側の完了も待つ。未送信または対応する要求がない応答は後の要求のために保持せず、
  credit の付与にも使わない。
- 可変長の READ / WRITE は残高 snapshot から長さと charge を決めず、credit window が実際に予約した
  charge を受け取ってから payload 長と MessageId 範囲を確定する。credit が0なら待ち、1〜N 個あれば
  その範囲に request を縮めて送るため、並行要求の stale な multi-credit 見積もりで waiter が止まらない。
  固定長コマンドは従来どおり要求 charge 全量を予約する。
- 通常 request の cancel tombstone は遅着応答との相関に残す。件数に上限は無く、1 件ごとの期限
  （`wireDrainGrace`、60 秒）までに最終応答が来なければ、共有 wire を terminal にして全 pending / credit waiter を
  解放する。後始末（CLOSE・TREE_DISCONNECT）は、soft の期限までに終わらなかったものと断られたものだけを
  数え、64 件あると次の後始末が接続を閉じる。期限の残っている要求は、どちらの場合も数えない（同時に動く
  操作の数だけあり、サーバの異常を表さない。issue 0353）。close は sender loop を cancel
  して join し、close 後に遅れて戻る connect が transport candidate を公開しても再 close する。

### 転送ごとの READ window（M2）

- 各 `withReadStream` 転送は、呼び出し側の Task が drive する独立した window を持つ。session actor は
  window の slot、MessageId 採番、pending 登録、response 完了、停止理由、drain 状態を記録し、共有 reader は
  これまでどおり応答を相関する。
- window は最大4 slot を持ち、各 READ は最大1 MiB。request offset は commit 時に進み、completion の順序に
  関係なく `onChunk` は offset 順に一度だけ呼ぶ。利用者の callback は session の serial executor 上、
  集約した progress 通知とファイル I/O はそれぞれ別の queue 上で実行する。
- credit は各 request の実予約 charge から payload 長を決める。転送に committed slot があれば予約を待たずに
  試し、取れない場合はその転送の slot 変化を待つ。committed slot がない場合は credit 予約を待てるため、
  1 credit の接続では従来と同じ逐次 READ になる。
- short READ / EOF は新規 commit を止める。short data を手前まで配送し、送信済み request の final と send owner
  の完了を drain してから、受信長分だけ進んだ offset で次の epoch を始める。EOF と空成功は rebase せず失敗する。
- cancel、callback error、operation deadline、通常の READ error は新規 commit を止め、送信済み request の final
  を待つ。転送 owner が window の drain deadline までに drain できないときは session を閉じて reader / send を join
  する。READ pipelining は SMB CANCEL や transfer 専用 tombstone を作らない。

### CREATE と READ を 1 つのフレームで送る要求（issue 067）

- ファイルの先頭を読む API だけが使う（送る形と応答の扱いは [smb-protocol.md](smb-protocol.md)）。長さが 64 KiB かサーバの上限を
  超えるとき、2 つ分の credit をその場で予約できないとき、その接続のサーバが断ったとき（`SMBCompoundedReadSupport` が覚える）は、
  CREATE と READ を別々に送る。credit を待たないのは、credit を 1 つずつしか渡さないサーバでは 2 つがそろわないため。
- 送る直前までは、CREATE の記録 1 つ・credit の予約 1 つ・`SMBSendQueue` の 1 項目として扱う。MessageId を割り当てるときに READ の
  記録を足し、その先の応答の照合・期限・credit の受け取り・CANCEL は 1 つずつ行う。待つ呼び出し元は 1 つで、両方の最終応答が
  そろったときに戻る（`SMBCompoundedRead`）。
- 呼び出し元が取り消された後に CREATE が成功したら、session がその handle を閉じる。別々に送った CREATE の handle は閉じず、
  session の終わりまで残る（issue 192）。
- CLOSE が `SMBSendQueue` に入ったら、応答を待たずに呼び出し元へ戻る（`closeWithoutWaiting`）。入るまで待つのは、呼び出し元が次に
  送る要求（同じファイルの delete など）が CLOSE より先に出るのを防ぐため。CLOSE の失敗は warning にだけ出る。

### プラットフォーム条件

- `SMBSession` / protocol / crypto / auth は **Linux でもビルド可能**に保つ（swift-crypto は
  Linux 対応）。`Network.framework` 依存は `NWConnectionTransport` の中だけに閉じ込め、
  `#if canImport(Network)` で囲う。これを破ると CI(Linux) の E2E が動かなくなる。

## レイヤリング（repo 内）

`Sources/SMBee` はディレクトリを分けずに平置きで、層はファイル名で分かれる。

| 層 | 役割 | ファイル |
|----|----|----|
| transport | TCP バイトストリーム。platform 差はここだけ | `SMBTransport`（protocol）・`POSIXSocketTransport`・`NWConnectionTransport`・`DirectTCPFraming` |
| codec | SMB2 header / command codec | `SMB2*`（credit window と credit の取り消しの token は `SMB2CreditWindow.swift` で、session の層。issue 133）・`SMB3TransformHeader`・`BinaryCodec`・`SMBNegotiate`・`DCERPC`・`LSARPC` |
| auth | NTLMv2 / SPNEGO | `NTLM`・`MD4` |
| crypto | preauth / KDF / signing / encryption。GMAC/GCM（AES-128 / AES-256）はswift-cryptoで扱う。CMACはCommonCrypto（Apple）/ CryptoExtras（Linux）、CCM（AES-128 / AES-256）はCommonCrypto（Apple）/ CryptoExtras（Linux）で扱い、どちらも無いときは pure Swift の `AESBlockCipher` に落ちる | `SMBCrypto`・`SMBSessionCrypto`・`AESCCM*`・`AESCMAC` |
| session | `SMBSession`（actor）: 接続シーケンス・直列化・credit・後片付け・cancellation | `SMBClient`（`actor SMBSession`）・`SMBSession+Commands`（要求 1 つと応答のコマンド。READ / WRITE・CHANGE_NOTIFY・TREE_CONNECT・VALIDATE_NEGOTIATE_INFO と、後片付けの TREE_DISCONNECT は `SMBClient`）・`SMBSession+Operations`・`SMBSessionHandshake`・`SMBNegotiatedSession`・`SMBSessionExecutor`・`SMBSessionDiagnostics`（warning と、debug・性能のログの行）・`SMBWireRequest`（1 つの要求の状態、要求を identity・MessageId で引く表、送信待ちの列）・`SMBResponseValidator`（応答 1 つの検証と、compound の分割）・`SMBTransferRequest`（READ / WRITE の転送の要求 1 つ。要求の状態・転送が持つもの・window の枠を組で変える）・ほかの `SMBTransfer*`・`SMBOperationLease`・`SMBResourceRetirementLedger` ほか |
| API | 公開 API（list/stat/read/write/mkdir/rename/delete）。型は path/offset/length/attrs。再接続は `SMBClientSession` が新しい `SMBSession` を作って行う（watch が再接続するか・待つ時間は `SMBWatchReconnectPolicy`） | `SMBClientAPI`（one-shot の `SMBClient`）・`SMBClientSession`・`SMBClientTreeSession`・`SMBWatchReconnectPolicy`・`SMBFilesystemModels`・`SMBError`・ディレクトリごとの download と upload は `SMBDirectoryTransfer`・upload の宛先を開いてから確定か片付けまでは `SMBUploadTarget`・ローカルのファイル 1 つの送信は `SMBLocalFileUpload`・ローカルのファイルへの確定は `SMBLocalDownloadInstallation` ほか |
| `smbcli` | CLI（probe/ls/stat/cat/put/...） | `Sources/smbcli` |

GUI / `ObjectStorageProtocol` 適合などの consumer 側は **本 repo に置かない**（consumer 側で
SMBee を薄くラップする）。

## dialect / crypto scope（実測 2026-06-29）

- macOS 26.5.1 の SMBX では negotiated dialect に **0x0302 (SMB 3.0.2)** を観測した。
  他のサーバのバージョンでの確認状況は [互換性表](compatibility-matrix.md) を参照。
- Samba 等の 3.1.1 対応サーバでは **0x0311 (SMB 3.1.1)** も対象。
- 3.1.1 は署名に AES-CMAC（AES-GMAC は提示しない。issue 311）、暗号は交渉で決まったもの（AES-128 / AES-256 の GCM / CCM）を使う（issue 116・117）。
  GMAC / GCM はswift-cryptoで扱う。AES-CMACはCommonCrypto（Apple）と
  swift-crypto CryptoExtras（Linux）を使い、同一RFC 4493 vectorで結果を照合する。pure-Swift CMACは
  differential test用に残す。CCMはCommonCrypto（Apple）/ CryptoExtras（Linux）で扱う。
