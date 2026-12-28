# 131 chore: design 監査 (2026-12-04) の low の発見と、外した候補の記録

起票日: 2026-12-04
関連: [123](123-bug-one-shot-list-retry-duplicates-entries.md), [124](124-bug-one-shot-api-has-no-request-timeout.md), [125](125-refactor-operation-bodies-copied-across-three-entry-layers.md), [126](126-perf-library-recursive-transfer-reconnects-per-file.md), [127](127-refactor-default-transport-factory-copied-28-places.md), [128](128-api-operation-timeout-missing-on-smbclient-upload-copy-delete.md), [129](129-bug-smbcli-mget-recursive-bypasses-library-guards.md), [130](130-design-cli-only-types-in-library-public-api.md), [121](../pending/121-refactor-smbsession-state-collaborators.md)

## 概要

2026-12-04 の design 監査 (audit skill → forge Minimum+。3 体の調査 + 相互の反証 + 統合) の全数勘定と、個別の issue にしなかった発見・外した候補を記録する。
次の監査が同じ指摘を出し直さないための記録を兼ねる。

## 全数勘定

統合の結果は high 3・medium 7・low 9・除外 3。

| 発見 | 行き先 |
|---|---|
| high: one-shot の LIST の再試行で entry が重複 | 123 |
| high: one-shot が requestTimeout を渡さない | 124 |
| high: 操作の本体が 3 つの入口に写されている | 125 |
| medium: 再帰の転送がファイルごとに接続し直す | 126 (2026-12-11 に解消、done) |
| medium: transport を作る式が 28 か所 | 127 |
| medium: SMBClient の 3 操作に operationTimeout が無い | 128 (数え直して 6 操作に広げた。2026-12-11 に解消して done) |
| medium: mget -r が別実装 | 129 |
| medium: withSession の再試行の方針を固定するテストが無い | 123 の対応方針 4 に入れた |
| medium: 診断の設定の読み手が散り、握り潰した失敗が stderr にしか出ない | 下の「保留」 |
| medium: CLI 専用の型が public | 130 |
| low 9 件 | 下の「low」 |

## low (この issue で直すもの・記録だけのもの)

main が確かめた範囲を各行に書く。

- [x] **L1 `uploadDirectoryRecursive` がローカルのファイル名を検査せずに連結する**。macOS / Linux では `\` を含むファイル名を作れる。`a\b.txt` はリモートで `dir\a\b.txt` になり、別のディレクトリに置かれる (overwrite なら既存のファイルを上書きする)。
  `..` は CREATE の codec が拒むので、share の中の別の場所までしか行かない。パスを連結する関数が 3 つある (`SMBClientAPI.swift` の `joinSMBPath`・`SMBClient.swift` の `SMBSession.joinSMBPath`・`SMBPath.join`。main が grep で確かめた)。
  どれも entry 名の中の `\` を弾かない (`SMBPath.join` は child を `normalize` に通して `\` と `/` で分け、空の要素と `.` / `..` だけを弾く)。entry 名の `\` を弾くのは `SMBPath.validateDirectoryEntryName` で、使うのは download・copy・delete の再帰と `smbcli` だけ。upload の経路は使わない。
  直し方: `uploadDirectoryRecursive` でローカルのファイル名を `validateDirectoryEntryName` に通す。不正な名前は失敗として記録するか error にするかを決める。字面が同じ 2 つの `joinSMBPath` を 1 つにするのは 125 の中で扱う。実行での再現はしていない。
  macOS のファイル名に使える `:` (SMB では代替データストリームの区切り) もどこでも弾いていない (反証レビューの指摘。影響は未確認)
  → 2026-12-11 に、put -r と mput -r が共有するローカルの走査 `smbLocalDirectoryChildren` で、名前を `SMBPath.componentProblem` に通すようにした。
  通らない名前 (実際に起きるのは `\` だけ) があると、その directory を送る前に `SMBCodecError.invalidValue` を投げる (メッセージにローカルのパスを入れた)。
  download の再帰が不正な entry 名で止まるのと同じ扱いで、名前を記録して飛ばす形は採らなかった。`--exclude` でその directory を外せば送れる。
  `SMBCLIBatchTests.testRecursiveUploadsRefuseALocalNameWithABackslashFromBothEntries` で固定した。検査を外す変異で両方の入口が red (put -r は `nested\b\c.txt` を送った)。
  反証レビュー (opus) の結果: P1 再帰しない `mput` (`localBatchGlobEntries`) も名前を検査せずに連結していた (確かめた)。検査を `smbValidateLocalNameForUpload` に切り出し、
  走査と再帰しない `mput` の両方から呼ぶようにした。再帰しない `mput` は pattern と `--exclude` を通った名前だけを検査するので、そのファイルを外せば送れる
  (`testMputRefusesAPickedLocalNameWithABackslash`。検査を外す変異と、ヘルパーを空にする変異で red)。1 ファイルの `put` と `SMBClient.upload` / `SMBClientSession.upload` は
  呼び出し側がリモートのパスを渡すので、ローカルの名前を連結しない (レビューが grep で確かめた)。
  P2 再帰の入口では、検査は一覧を取る段で走るので、そのファイルを `--exclude` で外しても止まり、directory ごと外すしかない。download の再帰も exclude より先に名前を検査するので揃っていて、
  退行ではない。仕様として `smbLocalDirectoryChildren` の doc に書いた。再帰の入口でも 1 ファイルの exclude で避けたいという要望が出たら、検査を exclude の後ろへ移す (download 側も同時に)。
  P3 dryRun でなければ、`uploadDirectoryRecursive` は子を一覧する前にリモートの directory を作るので、止まった directory が空のまま server に残る。名前順で先に処理したファイルは送信済み。
  download と同じ扱いで、直していない。→ upload は [0351](0351-bug-smbcli-put-creates-remote-directory-before-checking-local-source.md) で直した (手元の一覧を読んでから作る)。download は前のまま
  `:` は扱っていない (残り。macOS では `a:b.txt` が作れて `componentProblem` も通るので、リモートでは代替データストリームの区切りとして解釈されうる。影響は未確認)
- [x] **L2 `SMBClientTreeSession.closeReporting(onEvent:joinEvenInsideLease:)` の三項演算子が、両方の枝で `.returnedWithoutJoining`**。`wasClosed` の分岐が働いていない (監査のエージェント 2 体が確かめた。main は未確認)。意図を確かめ、同じ値でよいなら三項演算子を消す。→ 2026-12-04 に消した (`refactor: 両方の枝が同じ値の三項演算子と、古い前提のコメントを直す (issue 131 L2・L3)`。値は変えていない。`wasClosed` で値を分ける意図があったかは確かめていない)
- [x] **L3 `SMBPerfLog.swift` の lock のコメントの前提が古い**。コメントは macOS 13 を対象にしているので `Synchronization.Atomic` を使えないと書くが、`Package.swift` は `.macOS(.v15)` (main が確かめた)。コメントを直す。NSLock を `Mutex` / `Atomic` に置き換えるかは、触るときに性能の gate で測って決める。→ 2026-12-04 にコメントの古い前提を消した (lock は変えていない)
- [x] **L4 値型 9 個の `@unchecked Sendable`** (`SMBTransferSessionState.swift` の 8 個と `SMBTransferWindow.swift` の 1 個。main が `grep -c` で数えた)。安全である理由のコメントが無い。`@unchecked` を外して build し、通る型は普通の `Sendable` にする (build は未実施)。Sources 全体の `@unchecked Sendable` は 37 か所 (main が `grep -c` で数えた)
  → 2026-12-11 に 9 個とも `@unchecked` を外した。macOS と Linux の build が通り (Swift 6 の言語モード。Sendable の違反は error になる)、Linux の全体は 1237 本・0 failures。
  外した後は compiler が payload を検査する: `SMBReadTransferDrainResult` に `NSMutableArray` の case を足すと build が落ちることを確かめた。Sources のほかの `@unchecked Sendable` (参照型など) は扱っていない
- [x] **L5 `SMBSession` が上の層の定数 `SMBClientSession.localWriteChunkLimit` を読む**。read 側の定数は `SMBSession.localReadChunkLimit` にあり、置き場が非対称。transform の overhead の計算も 2 か所。121 の `SMBSessionSecurityContext` の案と重なるので、121 の作業の中で扱う
  → 2026-12-11 に `localWriteChunkLimit` を `SMBSession` の `localReadChunkLimit` の隣へ移し、transform の overhead を `SMBSession` の private な computed property 1 つにした (read・write の chunk の大きさの計算が両方これを読む)。121 の候補 3・4 を待たずに入れた (定数と計算の置き場だけで、`SMBSessionSecurityContext` の境界は変えていない)。値と挙動は変えていない。Linux の全体は 1239 本・0 failures
- [x] **L6 docs/architecture.md のレイヤーの表が、存在しないディレクトリ (`Protocol/`・`Session/` など) を挙げる**。`Sources/SMBee` は平置き。表の「Session/: 再接続」も実態と違う (再接続は `SMBClientSession` が新しい session を作る)。表を、論理的なレイヤーとファイル名の接頭辞の対応に書き直す
  → 2026-12-11 に表を「層・役割・ファイル」の 3 列に書き直した。`Sources/SMBee` が平置きであること、再接続は `SMBClientSession` が新しい `SMBSession` を作ること、`SMB2Header.swift` の後半は session の層であることを書いた
- [x] **L7 `SMBOperationLeaseHarness` の名前と doc comment が、本番で使われている実態と合わない** (`SMBSession` が `operationLeaseHarness` として保持する)。本番の名前へ改名し、コメントを直す。型名を文字列で読むテストも同じ commit で直す
  → 2026-12-11 に `SMBOperationLifecycle` へ改名し、doc comment を本番の役割 (`SMBSession` が 1 つ持ち、facade ごとの受付・lease・barrier・close の worker を持つ) に直した。
  `SMBSession` の property は `operationLifecycle` (テストの accessor `operationLifecycleRecordCountsForTesting` は前からこの名前)。型名を文字列で読むテストは無かった (`grep` で 0 件)。
  同じ時に 133 の条件どおり、lease の型を `SMBOperationLease.swift` へ移した (別の commit)
- 記録だけ **L8 DFS の referral cache が process 全体の static で、リセットと注入の口が無い**。鍵に transport を含まない。鍵が password を持たないので、同じ user 名で誤った password の呼び出しにも cache が当たる (反証レビューの指摘。影響は未確認)。次に触るときに扱う
  - [169](169-chore-security-audit-low-findings-and-rejections.md) の記録 1 (security 監査。2026-12-10 に移した。重要度は medium 1 / low 2 に割れた) も同じときに扱う:
    referral の向き先へ同じ資格情報で接続し、向き先を絞る口が無く、cache の TTL に上限が無い。悪意のあるサーバが攻撃者のホストを向き先に返すと、
    そこへ NTLMv2 の応答が送られる。1 hop 目は 180 で `host` 引数へ問い合わせるようになったので、残るのは 2 hop 目からの向き先。
    DocC に「referral 先へ同じ資格情報で接続する」と書き、TTL に上限を付ける。向き先の allowlist・承認の callback は利用者が選ぶ API に留める。
    外した候補: 別のホストへの referral でその hop の暗号化を必須にする (暗号化を使わない正規の DFS の構成を壊す。再提起するなら、暗号化の無い referral 先で実害が出た例を添える)
  - → 2026-12-11 に、169 の記録 1 のうち TTL の上限と doc を入れた。`SMBDfsReferralCache` は server の TTL を 30 分 (`defaultMaximumTTL`。Windows が link に付ける TTL) で切る。
    時刻は init で差し替えられる (`now:`)。`SMBIoctlCodecTests.testDfsReferralCacheCapsTheServersTTL` で固定し、上限の `min` を外す変異で red (30 分を過ぎても cache が当たった)。
    `connectFollowingDFS` の doc comment に、2 つ目以降の referral と最後の接続が referral の名指す server へ同じ `credential` で行くこと、接続前に向き先を見るなら `resolveDFS` を使うこと、cache は最長 30 分を書いた。
    残り: リセットと注入の口 (process 全体の static のまま)・鍵に transport を含まない・同じ user 名で誤った password の呼び出しにも cache が当たる・向き先の allowlist と承認の callback。
    どれも公開の API を足す変更で、需要 (cache を消したい・向き先を絞りたい利用者) が出てから扱う
- 記録だけ **L9 `Duration?` が「上限なし (明示)」と「指定なし」を同じ値で表す**。124 の修正 (生成を 1 つの関数に寄せる) で足りるかを、124 の後に見る
  → 2026-12-11 に見た。124 の後は足りている。公開の入口 (`SMBee.connect`・`SMBClient.connect`・one-shot・`dfsReferral`) は `requestTimeout: Duration? = SMBClient.defaultRequestTimeout` で、
  引数を省くと 60 秒、`nil` は利用者が書いたときだけの「上限なし」になる (DocC の SessionsAndTrees と `SMBee.connect` の doc comment がそう書く)。
  `nil` が「指定なし」の意味で残るのは internal の `SMBSession.init` (省くと `nil`) だけで、本番の生成は引数に既定の無い `SMBClient.makeSession` に寄せてあり、
  SwiftLint の `no_direct_smb_session_init` が Sources の中の直接の生成を止める。型を分ける (`enum { unbounded, bounded(Duration) }`) のは公開の API を変えるので採らない。
  再提起するなら、公開の入口か本番の生成で `nil` が省いた意味で渡る経路を示すこと

## 保留 (発見として残すが、今は直さない)

- **診断の設定の読み手の集約と、公開の log handler**。環境変数を読む箇所が 5 つあり (`SMBPerfLog`・`SMBDebug`・`SMBProbe` の 2 か所・`POSIXSocketTransport`)、握り潰した失敗 (`bestEffortClose` の CLOSE の失敗・`TCP_NODELAY` の失敗) は `SMBEE_PERF=1` / `SMBEE_DEBUG=1` のときに stderr へ出るだけ。
  3 体の評価が割れた: 公開の log handler まで足す (medium) / 内部の読み手を 1 つにするだけ (low) / どちらも、redaction の規則を変えるときまで待つ (過剰)。
  握り潰した失敗が warn で出ているかは、この後の error-handling 監査で判定する。公開の口は consumer の需要が出てから

## 外した候補 (再提起するなら、ここに書いた条件を満たすこと)

- **transport の差し替え口 (`SMBTransportTestOverride.factory`) の競合を理由に `@TaskLocal` へ変える**: 今の XCTest・Makefile・CI は `--parallel` を使わず、Swift Testing も使っていないので発火しない。再提起の条件: テストを並列で回すと決めたとき (127 に書いた)
- **`SMBSession.init` の `requestTimeout` を省略できない引数にする**: 100 件を超えるテストの書き換えになる。本番の生成を 1 つの関数に寄せる方が変更が狭い (124)
- **レイヤーの境界を SwiftLint の custom rule か target の分割で強制する**: codec・crypto から session・client への逆向きの依存は、監査の grep で 0 件だった。再提起の条件: 逆向きの依存が 1 件でも入ったとき

## 既に決めた仕様として、発見から外したもの

次の監査が同じ候補を読み込まないための一覧 (どこに決定が書いてあるか)。

- `SMBSession` の状態の分割・transfer の engine と driver の置き場・テスト用の hook を束ねない: 121、done/119
- `SMBClient.swift` のファイルの分割、`SMBTransport` の抽象と Direct-TCP の framing の置き場: done/102 の「変えない方がよい」
- one-shot に `securityPolicy` を渡さない: done/118、DocC の SessionsAndTrees
- `SMBee` と `SMBClient` の overload の signature が揃わない、`makeTransport` を渡すと `timeout:` を使わない: docs/api-stability.md
- `credential:` で接続した session が資格情報を保持する: docs/api-stability.md、done/102、063 (open)
- `SMBClientSession.close` が進行中の操作の完了を保証しない: done/102
- upload の snapshot が ctime を見ない: done/081
- multiflight の直列化・cancel が共有 session を壊す・credit window の終端の状態: done/002、062、049
- 透過的な再接続と handle の replay をしない: docs/coverage.md

## 攻めて見つからなかった範囲

- codec・crypto・transport のファイルから session・client・CLI への逆向きの依存 (grep で 0 件。コメントと、`SMB2Header` の `SMBPerfLog` の利用、`SMB2DfsReferral` の公開 struct だけ)。
  数えたのは codec の型からの依存。ファイルの単位では、`SMB2Header.swift` に同居する credit window が `SMBCleanupPreparation.swift` の `SMBTreeIdentity`・`SMBTreeCreditCancellationToken` を参照している (133。2026-12-04 に注記)
- `SMBTransport` の抽象の漏れ (`as? POSIXSocketTransport` などの downcast は 0 件)
- Network.framework の参照が `NWConnectionTransport` の `canImport(Network)` の外に無いこと
- グローバルな可変状態 (`nonisolated(unsafe)` の 8 か所。main が grep で数えた。lock が無いのは `SMBTransportTestOverride` だけ)
- smbcli がライブラリの internal に依存していないこと
- DFS の referral cache の鍵が平文の password を持たないこと

読んでいない範囲: `SMBClient.swift` の本体 (121 の範囲として外した)、codec・crypto・NTLM・DCERPC・`POSIXSocketTransport` の本文 (上位の層への参照だけを grep で確かめた)。これらの中身は、この後の品質カテゴリの監査で読む。

## 反証レビュー (2026-12-04、opus の read-only サブエージェント 1 体)

123〜131 の 9 本を 1 体に反証させた。主張が事実と食い違ったのは 2 件 (128 の表・124 の named pipe の待ち) で、どちらも main が実コードで確かめて本文を直した。件数・名前の誤りは 125・129・130・131 で直した。
この issue で崩せなかった主張: L2・L3・L5・L6・L7 と、外した候補の出典 (done/081・done/102・docs/coverage.md・DocC)。直した記述: L1 (`SMBPath.join` も `\` を弾かない)・L4 の個数・`nonisolated(unsafe)` の個数・063 の位置。

## 進捗

- [x] L1〜L7 (各項の → の行)
- [x] L8 は TTL の上限と doc まで (2026-12-11)。残り (cache のリセットと注入の口・鍵の transport と password・向き先の allowlist と承認の callback) は公開の API を足す変更で、
  利用者の需要 (cache を消したい・向き先を絞りたい) が出たときに新しい issue で扱う。L9 は 124 の後で足りていると確かめた (2026-12-11)
- 2026-12-11 に done へ。保留の節 (診断の設定の読み手・公開の log handler) も consumer の需要待ちのまま、ここに記録として残す
- 2026-12-09: 141 で put -r と mput -r のローカルの走査が 1 つ (`smbLocalDirectoryChildren`) になった。L1 (ローカルの名前の `\` を検査しない) は両方の入口に残るので、直すならこの 1 か所で名前を検査する
- 2026-12-05 124 は done。本番の `SMBSession` の生成は `SMBSessionFactory` (`makeSession` / `makeOneShotSession`) に寄せた。L9 を見直す前提が揃った (未着手)
