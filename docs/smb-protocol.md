# SMB protocol — implementation references for SMBee

SMBee が実装する SMB の wire 仕様と、その一次ソースをまとめる。実装者（人間 / AI）は
本書ではなく **一次ソース（下記）を正本**とすること。本書は地図であり、値・構造体の
正確な定義は必ず spec で確認する。**ⓥ = 実装前に spec で要確認**。

## SMB は RFC か？

いいえ。SMB は Microsoft のプロトコルで、正本は公開された **Microsoft Open
Specifications**。周辺の暗号・交渉メカニズムの一部だけが IETF RFC / NIST にある。

### 一次ソース（Microsoft Open Specifications）

すべて公開・無償。`https://learn.microsoft.com/en-us/openspecs/windows_protocols/<id>/`。

| ID | 内容 | SMBee での用途 |
|----|------|----------------|
| **MS-SMB2** | SMB 2/3 プロトコル本体（メッセージ構文・交渉・署名・暗号化・key derivation） | 中核。NEGOTIATE / SESSION_SETUP / TREE_CONNECT / CREATE / READ / WRITE / QUERY_DIRECTORY / QUERY_INFO / SET_INFO / CLOSE、3.1.1 の preauth integrity・signing・encryption |
| **MS-NLMP** | NTLM 認証（NTLMv2 応答計算・AV pair・MIC） | SESSION_SETUP の認証 |
| **MS-SPNG** | SPNEGO（GSS-API 交渉）の Microsoft 拡張 | SESSION_SETUP の security buffer 包装 |
| **MS-DTYP** | Windows データ型（FILETIME・GUID・SID 等） | 構造体のフィールド型 |
| **MS-ERREF** | Windows エラーコード（NTSTATUS） | error mapping |
| MS-SMB / MS-CIFS | SMB1 / CIFS（レガシー） | **スコープ外**（SMB1 は提示しない） |
| MS-FSCC | File System Control Codes / FileInformation クラス | QUERY_INFO / SET_INFO / QUERY_DIRECTORY の information class |

### 周辺標準（IETF / NIST）

| 仕様 | 内容 | 用途 |
|------|------|------|
| RFC 4178 | SPNEGO（GSS-API negotiation） | SESSION_SETUP |
| RFC 1320 | MD4 | NT hash（swift-crypto に無いので自前 / micro-lib） |
| RFC 2104 | HMAC | HMAC-MD5（NTLMv2）/ HMAC-SHA256（KDF） |
| NIST SP 800-108 | KDF（counter mode） | SMB 3.x の鍵導出 |
| NIST SP 800-38D | GCM / GMAC | 3.1.1 の encryption(GCM)・signing(GMAC) |
| RFC 4493 / RFC 3610 / NIST SP 800-38C | AES-CMAC / AES-CCM | 3.0.x の signing(CMAC)・encryption(CCM)。3.1.1 でも選ばれうる。CommonCrypto（Apple）/ CryptoExtras（Linux）で扱い、どちらも無いときは in-repo pure-Swift の `AESBlockCipher` に落ちる（docs/architecture.md「レイヤリング」） |
| RFC 1001 / 1002 | NetBIOS | direct TCP 445 の 4 byte length header はこれ由来（445 では name service は使わない） |

## MVP スコープ（SMBee）

- **transport**: direct TCP、**port 445**、各 SMB2 メッセージの前に **4 byte の big-endian length**（最上位 byte は 0）。NetBIOS session service は使わない。
- **dialect**: authenticated operations are **SMB 3.x only**（3.0 / 3.0.2 / 3.1.1）。
  probe は SMB 2.0.2 / 2.1 も提示・表示できるが、SMB 2.1 以下への authenticated fallback は
  security policy を下げるため非対応。macOS SMBX の実上限は 3.0.2
  （macOS 26.5.1 でも 0x0302 が上限）、Windows SMB Server / Samba 等は negotiated dialect に従う。
- **auth**: **NTLMv2**（SPNEGO 包装）。**Kerberos は対象外**。
- **signing / encryption**: negotiated dialect 依存。
  - **3.1.1**: signing は AES-CMAC だけ（AES-GMAC は提示しない。issue 311）、encryption は AES-128 / AES-256 の GCM か CCM を提示し、サーバが選ぶ
    （`SMB311CryptoNegotiation`。下の「NEGOTIATE（3.1.1）の negotiate contexts」）。
  - **3.0 / 3.0.2**: AES-CMAC / AES-128-CCM。どちらも CommonCrypto（Apple）/ CryptoExtras（Linux）で扱う。Linux ビルド維持が条件。
- **対象サーバ**: **SMB 3.x サーバ**（macOS SMBX / Windows SMB Server / Samba）。Samba は E2E / 互換確認対象、Windows 実機 smoke は未追加。

## 接続ライフサイクルと実装する command

```
TCP connect :445
 └ NEGOTIATE        … dialect 3.0 / 3.0.2 / 3.1.1 を提示（`authenticatedDialects`。3.1.1 用 negotiate contexts 付き）
     └ SESSION_SETUP … SPNEGO+NTLMv2 (type1 → CHALLENGE(type2) → type3)。複数往復
         └ TREE_CONNECT … \\host\share へ接続 (share = namespace)
             └ CREATE → {READ | WRITE | QUERY_DIRECTORY | QUERY_INFO | SET_INFO} → CLOSE
```

実装順（issue/Phase は obaket 側 tracker 管理。本 repo では下記の通り）:

1. **probe**: TCP + NEGOTIATE + 応答 parse → 交渉された dialect / signing / cipher / preauth hash を表示
2. **read**: SESSION_SETUP(NTLMv2) → TREE_CONNECT → CREATE → QUERY_DIRECTORY(list) / QUERY_INFO(stat) / READ(range)
3. **write**: CREATE(disposition) + WRITE / mkdir(CREATE dir) / rename(SET_INFO FileRenameInformation) / delete(CREATE の delete-on-close + CLOSE。directory は間に SET_INFO FileDispositionInformation を挟み、空でない directory の `STATUS_DIRECTORY_NOT_EMPTY` を受け取る。issue 249)

### SMB URL / path handling

公開 API の `path` は share ルートからの相対 SMB path とし、区切りは `\` を使う。CLI の
`smb://user[:password]@host[:port]/share/path` 入力では URL path の `/` を SMB path 区切りへ変換する。

- share 名と path component は URL component ごとに percent decode する。
- `.` / `..` component は受け付けない。SMB サーバ上の正規化に依存して share root 外へ出る解釈を避ける。
- decoded component に `/` または `\` が含まれる場合は受け付けない。区切り文字は URL の `/` だけを構造として扱う。
- 空の path (`""`・`/`・`\`) は share の root を指す。再帰の delete (`recursive: true`。dry run を含む) に root を渡すと、
  share の中身を全部消すことになるので、最初の CREATE より前に `SMBError.invalidRecursion` で断る (issue 157)。
- 再帰の delete は、対象 (depth 0) が directory かを `directory` の申告ではなくサーバの答えで決める (issue 158)。申告は往復を減らす手掛かりで、
  directory と申告したファイルは `STATUS_NOT_A_DIRECTORY` の後にファイルとして消し、ファイルと申告した directory は `STATUS_FILE_IS_A_DIRECTORY` の後に
  列挙して中身から消す。dry run は申告に関わらず列挙の open (読み取りだけ) で種類を確かめるので、無い path は error になる。
  サーバが辿る symlink は指す先として扱う (CREATE の応答からは見分けられない)。
- user / password も percent decode する。secret は debug log に出さない。

Unicode normalization はサーバ実装差があり得るため、現時点では入力文字列を追加正規化せずそのまま
UTF-16LE encode する。macOS SMBX / Samba での NFC/NFD 実測は compatibility matrix 側で扱う。

### NEGOTIATE（3.1.1）の negotiate contexts ⓥ

3.1.1 では NEGOTIATE に **negotiate context** を付ける（MS-SMB2 の NEGOTIATE 節）:

- **SMB2_PREAUTH_INTEGRITY_CAPABILITIES**: hash algorithm = **SHA-512**、salt
- **SMB2_ENCRYPTION_CAPABILITIES**: ciphers（**AES-128-GCM** / AES-128-CCM / AES-256-GCM / AES-256-CCM の順。Windows のクライアントと同じ順）
- **SMB2_SIGNING_CAPABILITIES**: signing algorithms（**AES-CMAC** だけ。AES-GMAC は nonce が MessageId から決まり、CVE-2026-126983 のようにサーバが攻撃者の選ぶ nonce で署名すると鍵が漏れるので提示しない。issue 311）

提示する候補の正本は `SMB311CryptoNegotiation`（`Sources/SMBee/SMBNegotiate.swift`）で、応答の検査も同じ候補を読む。
応答で server が選んだ hash / cipher / signing algo を読み、3.1.1 では次のように扱う（issue 116）:

- preauth hash は SHA-512 だけを受け入れる
- 署名の context が無い応答は AES-128-CMAC で署名する（MS-SMB2 §3.1.4.1。Windows 10 / Server 2019 以前と Samba 4.15 より前は context を返さない）
- cipher が 0（共通の cipher が無い）か context が無いときは暗号化しない。`SMBSecurityPolicy.requireEncryption` を指定した接続は、
  ここと guest / null / 匿名の session（鍵を作らない）で `SMBError.securityPolicyNotMet` になる。`minimumDialect` は NEGOTIATE で
  提示する dialect を絞り、それより下の 3.x を選んだ応答も同じ error にする（SMBee が提示しない 2.x を選んだ応答は、
  指定に関わらず `SMBError.protocolError`）。結果は `SMBClientSession.negotiatedSecurity()` で読める（issue 118）
- 提示していない値を選んだ応答と、選んだ数が 1 でない応答は接続を失敗させる（§3.2.5.2）
- AES-256 の cipher では暗号・復号の鍵を 32 byte（KDF の L=256）で導出し、導出元は FullSessionKey（§3.1.4.2 / §3.2.5.3.1。
  NTLM の session key は 16 byte なので SessionKey と同じ値）。署名の鍵は cipher に依らず 16 byte（L=128）。
  §3.1.4.2 は L を cipher で決めると書き、署名の鍵を除くとは書いていない。Samba（`libcli/smb/smb2_signing.c`）は署名の鍵を
  16 byte で作るが、L の値までは読めていない。Linux の cifs（`fs/smb/client/smb2transport.c` の `generate_key`）は cipher が
  AES-256 なら署名の鍵も L=256 で導出する。**どちらが Windows と一致するかは未確認**。cipher があると認証の後の要求は全部
  transform で包み、AES-256 の cipher では最後の SESSION_SETUP の応答の MAC を確かめない（issue 201。SIGNED の検査はする）ので、
  署名の鍵は wire で使われず、E2E もどちらの L でも通る。AES-256 で署名の鍵を使う経路を足すとき（その応答の MAC の照合など）は、
  Windows Server 2022 以降の AES-256 で確かめてから決める（issue 117）
3.0.2 では negotiate contexts は返らず、signing/encryption は CMAC/CCM 系として扱う。

### SMB2 メッセージ構文 ⓥ

- **SMB2 packet header（sync）= 64 byte**。`ProtocolId(0xFE 'S' 'M' 'B')` / `StructureSize=64` /
  `Command` / `MessageId` / `SessionId` / `TreeId` / `Signature(16B)` / flags など。正確な
  オフセットは MS-SMB2 の packet header 節を参照。
- 各 command の request/response 構造（`StructureSize` 先頭、可変長 buffer の offset/length 方式）も
  MS-SMB2 のメッセージ構文節を参照。**buffer の offset は SMB2 header 先頭からの byte**。

### CREATE と READ を 1 つのフレームで送る（§3.2.4.1.4）

ファイルの先頭を読む API（`readPrefix`・`withPrefixReadStream`）だけが、CREATE と、開いたファイルを読む READ を 1 つのフレームで送る。
ほかの要求は、1 つのフレームに 1 つずつ送る。

- CREATE の NextCommand に READ の header の位置（8 byte の境界）を入れる。READ は `SMB2_FLAGS_RELATED_OPERATIONS` を付け、FileId を全部
  0xFF にする。MessageId は続きの番号で、CreditCharge・SessionId・TreeId は別々に送るときと同じ値にする
- 署名は要求ごとに付ける（§3.1.4.1。CREATE の署名は末尾の padding も含めて計算する）。暗号化する接続では、2 つをまとめて 1 つの
  transform で包む
- 応答は、1 つのフレームでも 2 つのフレームでも、どの順で来ても受け取る。サーバが CREATE を非同期にすると READ も非同期になり、
  中間応答は CREATE の分しか来ない（§3.3.5.2.7.2）。そのため、この READ に限って、中間応答の無い非同期の最終応答を受け入れる
- READ の長さは 64 KiB まで。Windows の client は、それより長い READ を CREATE と一緒に送らない（注 116）。この長さなら、2 つの応答を
  合わせても MaxTransactSize + 256 byte（§3.3.4.1.3。64 KiB を受け取るサーバの値）を超えない
- READ が失敗したら、開いた handle に READ だけをもう 1 度送り、その結果を呼び出し元に返す
- CREATE が STATUS_INVALID_PARAMETER・STATUS_NOT_SUPPORTED・STATUS_INTERNAL_ERROR のどれかで失敗したら、CREATE だけをもう 1 度送り、開ければ
  READ へ進む。ほかの status なら、その error を返す。STATUS_INTERNAL_ERROR は、後ろに要求の続く CREATE が待つことになったときの
  Windows の応答（注 266。oplock の解除を待つときを除く）。そのファイルだけのことなので、次のファイルはまた 1 つのフレームで送る
- STATUS_INVALID_PARAMETER・STATUS_NOT_SUPPORTED で失敗した要求が、単独では成功したら（ファイルが原因の失敗と区別するため）、サーバがこの
  送り方を断ったものとして、その接続では以後別々に送る（warning `compounded_read_refused`）。断ったかどうかは、その接続で最初に分かった
  結果で決め、後からは変えない（先に 1 度成功していれば、断ったとみなさない）

Samba 4.15・4.17・4.19・4.22 では実サーバで確かめた。Samba 4.19 は、READ を別の thread で読むと 2 つのフレームで、同期に読むと
（`aio read size = 0`）1 つのフレームで答える。どちらの形も E2E で通している。macOS SMBX・Windows・NAS では未確認。

### SMB 3.0.x の NEGOTIATE 検証

SMB 3.0 / 3.0.2 では、資格情報が匿名でない接続について、各 TREE_CONNECT の成功後、TreeId を呼び出し元へ返す前に
`FSCTL_VALIDATE_NEGOTIATE_INFO` を送る（MS-SMB2 §3.2.5.5）。NEGOTIATE 要求で実際に送った ClientGuid・Capabilities・
SecurityMode・Dialects を同一 snapshot から IOCTL 入力にも使い、応答の ServerCapabilities・ServerGuid・生の 16 bit
ServerSecurityMode・Dialect を NEGOTIATE 応答と完全一致させる。3.1.1 は preauth integrity を使うためこの IOCTL を送らない。

要求は署名する（§3.2.5.5）。session または share が暗号化を要求する場合と、呼び出し側が `SMBSecurityPolicy.requireEncryption` を
指定した場合は、その署名済み SMB2 メッセージを transform で包む（§3.1.4.3）。それ以外は暗号化の鍵があっても署名付きの平文で送る。
この IOCTL だけの例外で、認証の後の他の要求は暗号化の鍵があれば常に transform で包む。応答は AEAD 検証済み transform、または署名フラグと MAC が有効な平文だけを受け入れる。成功 status 以外、
保護なし、壊れた署名 / AEAD、範囲外または短い Buffer、値の不一致はすべて接続失敗として transport を閉じる。FSCTL 非対応も
fail-closed とする。匿名資格情報だけは SMBee のポリシー例外として検証を省略し、その経路では downgrade 検出を提供しない。
資格情報を渡したのに SESSION_SETUP が IS_GUEST / IS_NULL を返す場合は、dialect に関わらず接続を失敗させる
（`SMBError.protocolError`。`requireEncryption` を指定した接続では `securityPolicyNotMet`）。guest / null の session は鍵を
作らないので、以後の要求と応答は署名も暗号化もない平文になる。guest / null の応答には署名が無く、3.0.x は最後の SESSION_SETUP の
応答の署名を確かめない（VALIDATE_NEGOTIATE が確かめるのは NEGOTIATE の値だけ）ので、断らなければ偽のサーバーや中間者が flag を
立てるだけでその session を作れてしまう（issue 164）。

3.1.1 では、最後の SESSION_SETUP の応答に SMB2_FLAGS_SIGNED が無ければ接続を失敗させる（§3.2.5.3.1、`protocolError`）。MAC は
Session.SigningRequired のときだけ確かめる（§3.2.5.1.3）。AES-256 の cipher では MAC を確かめない（署名の鍵の L が Windows と
一致するか未確認、issue 117）。この検査は guest / null の断りの後で行い、匿名の接続は鍵が無いので通らない。3.0.x は確かめない
（issue 164 の後に SessionFlags を書き換えて得られるのは接続の失敗だけ。issue 201）。guest で繋ぎたい呼び出し側は `SMBCredential.anonymous` を渡す。匿名の session で
share を開けるかはサーバーによる（Samba は `guest ok` の share を開ける。Windows の匿名ログオンが開ける share は未確認）。

SESSION_SETUP の `IS_GUEST` bit を消す攻撃は個別には検知しない。検証応答には NTLM 認証から導いた鍵の署名が必要で、guest 扱いのサーバーはその鍵で有効な署名を作れず、その鍵で署名できるなら鍵は共有されており downgrade ではない。
この検証は成功した TREE_CONNECT ごとに同期 IOCTL を 1 往復増やす。MS-SMB2 §3.2.5.5 に従うコストとして受け入れる。

### 署名した要求への応答

署名の鍵があり暗号化の鍵が無い session では、認証の後の要求を全部署名する。その応答は、サーバーが NEGOTIATE で
SIGNING_REQUIRED を宣言したかに関わらず、署名（または AEAD 検証済みの transform）を必須にする。サーバーは署名した要求への
応答に署名する（MS-SMB2 §3.3.4.1.1 の SHOULD。中間応答は除く。Samba 4.19.5 では E2E で確かめた）ので、署名の無い応答は中間者が差し替えたものとして扱い、接続を失敗させる（issue 165）。
例外は STATUS_PENDING の中間応答で、最終応答には署名を求める。署名の無いエラー応答
（STATUS_USER_SESSION_DELETED など）にも例外を設けないので、その応答は接続を閉じる。サーバーが鍵を持つ session で署名の無い
エラー応答を返すのを観測したら見直す（issue 165）。
§3.3.4.1.1 の注 233 が挙げる、応答に署名しない Windows は、dialect が 2.0.2 / 2.1 のときと、client が SMB2_GLOBAL_CAP_ENCRYPTION を出さないときに限る。
認証する接続では、SMBee は 3.x だけを申し出て、この capability を必ず出す。

要求に対応しない frame は捨てる。署名を確かめるかは種類で違う。

- 確かめずに捨てる: MessageId 0xFFFF…FF の通知、oplock / lease break（MessageId に関わらず）、最終応答を受けて後始末だけが残る要求への frame
  （同じ compound の中の 2 つ目の最終応答では、接続を閉じる）
- 確かめてから捨てる: 知らない MessageId への応答（後始末まで終わった要求と、まだ送っていない要求への応答を含む）。署名の鍵がある
  session で、署名フラグの付いた平文の frame の署名が合わなければ、接続を閉じる。STATUS_PENDING の中間応答は確かめない

次の frame は、対応する要求が無くても捨てずに接続を閉じる。

- 読めないもの（長さ・header・NextCommand の不正と、復号の失敗）
- 中の SessionId が transform の header と違うもの（通知も含む）
- 知らない MessageId への STATUS_PENDING で、ASYNC フラグの無いもの

知らない MessageId への応答の順は仕様と違う。仕様は先に要求を探し、見つからなければ捨てる（§3.2.5.1.2）。署名を確かめるのはその後
（§3.2.5.1.3）。仕様の順に変えると、MessageId を書き換えられた応答も捨てることになり、本物の要求は期限まで待つ。
今の順でも、次のように書き換えられた応答では接続を閉じない。本物の要求は、同じように期限まで待つ。

- 知らない MessageId にして、署名フラグも消したもの
- MessageId を 0xFFFF…FF にしたものと、command を OPLOCK_BREAK にしたもの（通知とみなして捨てる）
- status を STATUS_PENDING にして ASYNC フラグを立て、AsyncId が 0 でないもの（中間応答として受け入れる）

期限は、ソケットの `timeout`・`requestTimeout`・`SMBOperationDeadline` のうち、呼び出し元が渡したもの。どれも無い要求は待ち続ける。
CHANGE_NOTIFY と、空くまで待つ LOCK には `requestTimeout` が当たらない。CLOSE・TREE_DISCONNECT・LOGOFF は、`requestTimeout` が
`nil` でも、`cleanupTimeout` で呼び出し元へ戻る。

### NTLMv2（MS-NLMP）ⓥ

- 3 メッセージ: NEGOTIATE_MESSAGE(type1) → CHALLENGE_MESSAGE(type2) → AUTHENTICATE_MESSAGE(type3)。
- 文字列は **UTF-16LE**。
- 鍵計算（概略。正確な手順は MS-NLMP）:
  - `NTOWFv2 = HMAC-MD5( MD4(UTF16LE(password)), UTF16LE( Uppercase(user) + domain ) )`
  - `NTProofStr = HMAC-MD5( NTOWFv2, serverChallenge + temp )`、temp に timestamp / clientChallenge / **AV pair(target info)** を含む
  - **MIC**（type3 全体の HMAC-MD5）を AV pair に応じて埋める
- session base key から SMB3 の key derivation に渡す。

### SMB 3.1.1 の crypto framing（MS-SMB2）ⓥ

ここが自作の難所。swift-crypto は **primitive（GCM/HMAC/SHA）**を提供するが、**どう適用するか
（framing）は SMB 固有**で自作する:

- **preauth integrity**: NEGOTIATE と SESSION_SETUP の全メッセージを順に **SHA-512 で running hash**
  した transcript（PreauthIntegrityHashValue）。途中で 1 byte でも取り違えると以降の鍵が全部壊れる。
- **key derivation（SP 800-108 counter mode, HMAC-SHA256）**: 3.1.1 の label / context ⓥ
  （MS-SMB2 で確認。代表値: label `"SMBSigningKey"` / `"SMBC2SCipherKey"` / `"SMBS2CCipherKey"` /
  `"SMBAppKey"`、context = preauth integrity hash）。3.0/3.0.2 とは label が違う。
- **signing = AES-128-CMAC**: SIGNING_CAPABILITIES が無い応答も CMAC（MS-SMB2 3.1.4.1）。AES-128-GMAC の実装（swift-crypto の AES-GCM を
  「平文 0・AAD=メッセージ」で使う `SMBCrypto.aesGMAC`）は残してあるが、提示しないので交渉では選ばれない（issue 311）。
- **encryption = TRANSFORM_HEADER + AES-GCM / AES-CCM（AES-128 / AES-256）**: transform header（nonce / original message size /
  flags / signature(tag)）の後に GCM 暗号文。nonce 長・AAD 範囲・tag の置き場は SMB 固有 ⓥ。

### NTSTATUS（MS-ERREF）— error mapping の主要コード ⓥ

代表値（**正本は MS-ERREF。実装時に値を確認**）:

| NTSTATUS | 値（要確認） | 意味 / 扱い |
|----------|------|------|
| STATUS_SUCCESS | 0x00000000 | 成功 |
| STATUS_PENDING | 0x00000103 | 非同期継続（エラーではない） |
| STATUS_MORE_PROCESSING_REQUIRED | 0xC0000016 | SESSION_SETUP 継続（type2 待ち） |
| STATUS_NO_MORE_FILES | 0x80000006 | QUERY_DIRECTORY 終端 |
| STATUS_LOGON_FAILURE | 0xC000006D | 認証失敗 |
| STATUS_ACCESS_DENIED | 0xC0000022 | 権限なし |
| STATUS_OBJECT_NAME_NOT_FOUND | 0xC0000034 | not found |
| STATUS_OBJECT_PATH_NOT_FOUND | 0xC000003A | path not found |
| STATUS_OBJECT_NAME_COLLISION | 0xC0000035 | FILE_CREATE で既存 |
| STATUS_SHARING_VIOLATION | 0xC0000043 | open handle 競合 |
| STATUS_DIRECTORY_NOT_EMPTY | 0xC0000101 | 非空 dir 削除 |
| STATUS_FILE_IS_A_DIRECTORY | 0xC00000BA | type mismatch |
| STATUS_NOT_A_DIRECTORY | 0xC0000103 | type mismatch |
| STATUS_DISK_FULL | 0xC000007F | 容量不足 |
| STATUS_NETWORK_NAME_DELETED | 0xC00000C9 | share 消失 / セッション切れ |

## 実装と検証の指針

- **test vector を並行で書く**: NTLMv2（MS-NLMP / RFC のベクタ）/ MD4（RFC1320）/ GMAC・GCM（NIST）/
  KDF / preauth transcript / SMB2 packet round-trip。primitive が通っても **SMB framing が正しいとは
  限らない**ので packet-level fixture（pcap or 既存実装由来）も用意する。
- **probe で交渉結果を先に観測**してから auth/crypto を実装すると、macOS SMBX の 3.0.2 上限や
  Samba の 3.1.1 挙動を早期に確定できる。
- secret（password / NT hash / session key）は log に出さない。
