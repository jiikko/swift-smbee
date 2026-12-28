# 067 perf: 小さい部分 READ を安く回すための API が足りない（サムネイル生成用途）

起票: 2026-07-27
更新: 2026-07-27 — A: prefix read を実装（`9f20dbf` 実装 / `13acbdc` E2E / `4c36c12` 空ファイル unit）。
`SMBClientSession.readPrefix` / `withPrefixReadStream` が使える。unit + perf regression
（CREATE1/QUERY_INFO0/READ1/CLOSE1 = 3、既存 read は QUERY_INFO1 込みで 4）+ Samba E2E
（smoke 3 プロファイル green）で固定済み。**測定はコマンド数の固定のみで、実サーバの
往復レイテンシ削減は未計測**（「測定を先にやる」の実測部分は未達のまま）。
更新: 2026-08-05 — consumer 側の実機ログで **第 2 の profile（動画 range read）** を観測。
window ごとに CREATE+QUERY_INFO+CLOSE を払っていることが裏付けられた（下記「追加観測」）。
優先度の示唆: `knownSize:` による QUERY_INFO 省略が両 profile に効き、実装コストも B より低い。
更新: 2026-08-12 — obaket issue 462 で preview の次 window 1 本先読みを実装。SMBee
`a2efb8b` / `d81c668` では同一セッション上の正常系の並行 ranged read を container Samba E2E で
wire レベルまで確認した。ただし C の READ pipeline 自体は未実装で、issue 069 の異常系も未確認。
あわせて、暗号化必須 Samba CI の WRITE 遅延と E2E suite の timeout 余裕不足を記録した。
更新: 2026-10-17 — 冒頭の棚卸しを更新（106 の完了、B に見合うかを決める計測の手順を追加）。
関連: `Sources/SMBee/SMBClient.swift`（`read` / `withReadStream` / `streamRead` / `readBounds`） /
`Sources/SMBee/SMB2Header.swift`（`nextCommand` / `SMB2CreditWindow`） /
consumer 側: obaket `macOS/issues/437-feat-smb-thumbnail-display.md` /
obaket `issues/done/460-architecture-large-exact-range-bypasses-window-split.md`（window 分割の設計） /
obaket `issues/462-perf-video-range-window-prefetch.md`（C の consumer 側前提）

## 2026-12-28: B を実装し、D は実装しないと決めた（現状はこの節が正。以下の節は書いた時点の記録）

### B: 先頭の読み取りは 1 往復になった

`readPrefix`・`withPrefixReadStream` は、長さが 64 KiB までなら CREATE と READ を 1 つのフレームで送り、CLOSE の応答を待たずに返る。
呼び出し元が待つのは 3 往復から 1 往復になった。

- 64 KiB を超える長さでは、CREATE と READ を別々に送る。CLOSE を待たない分だけ 1 往復減る
- `read(path:range:)`・`withReadStream(path:range:)` は変えていない (3 往復のまま)
- サーバが 2 つを 1 つのフレームで受け取らなければ、その接続では以後別々に送る (warning `compounded_read_refused`)。
  待つことになった CREATE を Windows が断った場合 (STATUS_INTERNAL_ERROR) は、そのファイルだけを別々に送り直す
- 呼び出しが戻った後も、約 1 往復のあいだ、サーバの上ではファイルが開いている。同じ session が次に送る要求は CLOSE より後に出る
  (応答を待つ間に取り消した呼び出しは、応答を待たずに戻る。CLOSE は 2 つの応答がそろってから送るので、次の要求が先に出ることがある)。
  別の接続がその間にファイルを消すと、CLOSE が届くまで一覧に残る。`close()` は CLOSE の応答を待つ
- 送る形と応答の扱いは `docs/smb-protocol.md`、session の中の扱いは `docs/architecture.md`、利用側から見た変更は `docs/api-stability.md` に書いた

この issue が挙げていた形は「CREATE + READ + CLOSE を 1 つのフレームで送る」だった。CLOSE は入れなかった (下の「採らなかった形」の 1)。

60 件の先頭 64 KiB を読む所要。手元の container の Samba 4.19.5・debug build で、往復を遅らせる proxy を挟み、直す前 (`e5b6e7e6`) と後を交互に 2 回ずつ測った平均
(同じ Mac で別の検査も走らせていた):

| 設定 | 足した往復 | 同時に読む数 | 前 | 後 |
|---|---|---:|---:|---:|
| smb311-signing-required | 20 ms | 1 | 4.53 s | 1.65 s |
| | | 4 | 1.22 s | 0.42 s |
| | | 8 | 0.64 s | 0.22 s |
| | 5 ms | 1 | 1.69 s | 0.67 s |
| | | 4 | 0.46 s | 0.18 s |
| | | 8 | 0.23 s | 0.09 s |
| smb302-encrypted-required | 20 ms | 1 | 4.86 s | 1.89 s |
| | | 4 | 1.32 s | 0.48 s |
| | | 8 | 0.66 s | 0.25 s |
| | 5 ms | 1 | 2.13 s | 0.85 s |
| | | 4 | 0.54 s | 0.21 s |
| | | 8 | 0.29 s | 0.13 s |

1 件あたりのフレームは 3 から 2 になった (要求の数は CREATE・READ・CLOSE の 3 のまま)。
CI の runner・release build で、前と後を交互に 20 組測っても同じ向きだった (1 件ずつ読んで、足した往復が 5 ms・20 ms なら −64.5〜−66.4%、0 ms なら −45.8〜−47.3%。下の「進捗」)。

### 利用側の全体の時間は、先頭の読み取りだけでは決まらない

利用側は見えている画像を 8 枚ずつに区切り (区切りの間は 150 ms 待つ)、区切りの中は 4 並列で読む。1 枚読むたびに、ファイルが一覧のときから変わっていないかを確かめる。
確認は親フォルダを一覧して 1 件を探す形 (1 件 4 往復) で、1 件ずつ行う。
同じ順の要求を出す小さいプログラムで 60 枚を測ると、先頭の読み取りを 1 往復にしても、最後の 1 枚が出せるまでの時間は 6〜7% しか短くならなかった
(2026-12-29、macOS の release build、container の Samba 4.19.5、SMB 3.0.2、足した往復 20 ms、3 回の中央値。前は利用側が今使っている `bc8697d3`、後は `6d34533c`)。

| 読んだ後の確認 | 署名だけ 前 → 後 | 暗号化 前 → 後 |
|---|---:|---:|
| 親フォルダを一覧、1 件ずつ (今の利用側) | 8.0 → 7.5 s | 8.0 → 7.5 s |
| 親フォルダを一覧、4 件同時 | 4.0 → 3.2 s | 4.0 → 3.2 s |
| `stat(path:)`、4 件同時 | 3.5 → 2.3 s | 3.5 → 2.3 s |
| 確認なし | 2.3 → 1.6 s | 2.3 → 1.6 s |

どの行にも、区切りの間の待ちの約 1 秒が入っている。1 行目の「後」は、同じコードでも 7.1〜8.0 秒の間で揺れた。
確認の出し方は利用側で直す (利用側の repo の issue に書いた)。

### B の対象にしなかったもの

- **動画の window** (4 MiB ごとの `withReadStream(path:range:)`)。「追加観測」の 2 は「B はこの profile でこそ効く」と書いたが、C を入れた今は 1 window の READ がまとめて流れるので、
  64 KiB の READ を CREATE と一緒に送っても、window の所要はほとんど変わらない (見積もり。測っていない)。減らせるのは CREATE と CLOSE の 2 往復で、直し方の候補は、読み取り専用の handle の CLOSE を待たない形を range の読みにも広げる
  (1 往復減る) か、1 度開いて何度も読む API を足す (window ごとの CREATE と CLOSE が無くなる)。利用側から動画の遅さの報告が来たら、別の issue で選ぶ
- **取り消した普通の CREATE**: 遅れて成功した handle は、今までどおり session の終わりまで残る ([192](192-design-overwrite-upload-truncates-destination-before-transfer-succeeds.md) の「記録だけ」)。B の経路だけは閉じる。
  全部の CREATE に広げると、delete-on-close で開いた handle を閉じた時点で消えるなど、読み取り以外の操作の挙動が変わる

### D: 同時に開く handle の数に上限を置かない

「D を保留している理由」は、同時に開く handle は実質 1 本と書いていた。それは動画のサムネイルだけの話で、画像の先頭 64 KiB は 4 並列という記録がある
([068](068-perf-credit-fifo-head-of-line-blocking.md)・[069](069-bug-cleanup-failure-kills-shared-session.md)・[072](072-bug-posix-transport-concurrent-send-interleave.md)。2026-12-29 に利用側のコードを GitHub で読み、今も 4 並列だと確かめた)。
そこで、1 つの session に多数の読み取りを並べると何が起きるかを実サーバで調べた。

- 65 本以上を並べると失敗した。原因はサーバの上限ではなく、SMBee の後始末の上限の数え方だった。[0353](0353-bug-many-operations-at-once-close-a-healthy-connection.md) で直した
- 直した後は、Samba 4.19.5 で 1,000 本を並べても失敗しない
- D の形 (上限に達したら次の open を待たせる) は、待ちが終わらない場面を作る。`copy` は handle を 2 つ持ち、callback の中から別のファイルを開け、watch は handle を開いたまま長く待つ。
  これらが上限の数だけ並ぶと、互いに空きを待つ
- サーバの上限に当たると、CREATE がその status で失敗して呼び出し元に届く

再開の条件: サーバの handle の上限に当たった status (STATUS_TOO_MANY_OPENED_FILES など) の報告が来たとき。理由はコードの `withOpenedHandle` (`Sources/SMBee/SMBSession+Operations.swift`) にも書いた。

### 採らなかった形 (B)

1. CREATE + READ + CLOSE の 3 つを 1 つのフレームで送る。Samba は、最後でない READ を接続ごとの主スレッドで読むので、その間は同じ接続のほかの要求も止まる (4.19.5 のソース)。
   Windows は、途中の要求が非同期になると STATUS_INTERNAL_ERROR で失敗させる (MS-SMB2 注 266)。READ が失敗すると後ろの CLOSE も失敗し、handle が残る
2. ほかの要求が無いときだけ 1 つのフレームで送る。4 並列で読む利用側では、ほとんど使われない
3. CLOSE の応答を待つ。2 往復に留まる
4. 送信の列に入れる時点で要求を 2 つにする。取り消し・返金・tree の後始末が全部、2 つ組を知る必要がある。MessageId を採る時点で 2 つにした
5. 64 KiB より長い読みにも使う。Windows の client は送らない (注 116)。最初の chunk が短くなり、減る往復は 1 つだけ
6. CLOSE を、応答を受けた段でそのまま列に入れる。credit が無いときは結局待つ task が要る
7. CLOSE が列に入るのを待たずに返る。直後の delete が CLOSE より先に出ると、delete が成功した後もファイルが残る
8. 次の CREATE の前に、待っていない CLOSE の応答を全部待つ。同時に走る list などが最大 1 往復遅くなる

### 設計の反証レビュー (2026-12-28、opus の read-only サブエージェント 1 体、コードと仕様書の読解だけ)

最初の設計 (3 つを 1 つのフレームで送る) に、P1 2 件・P2 11 件・P3 10 件・未確認の疑い 2 件が返った。形を変えて取り込んだ。

- 採った
  - P1-2: 1 本ずつ読むという前提が、記録と違う
  - P2-1: 送信の完了・期限・tree の数え方は、2 つの要求の両方で要る
  - P2-2・P2-3: 取り消しは両方の要求に届ける。取り消した後に session が終わっても `CancellationError` を返す
  - P2-4・P2-5・P2-6: 今の受付を通す。SessionId・TreeId は本物の値を入れる。END_OF_FILE は空の読みとして扱う
  - P2-10・P2-11: 狭めた範囲をここに書く。[121](../pending/121-refactor-smbsession-state-collaborators.md) に関わる所はそちらに書く
  - P3: STATUS_CANCELLED の写し方、断られたとみなす status を 3 つに限ること (実装のレビューの P3-9 で 2 つに減らした)、空の READ で `onChunk` を呼ばないこと、テスト、[0342](../pending/0342-perf-first-read-waits-behind-a-large-write.md) への追記、Apple の根拠の範囲
- 当たらなくなった: P2-7・P2-8 (CLOSE を同じフレームに入れない・待たない)、P2-9 (2 つの応答は 65,768 byte で、64 KiB を受けるサーバの上限 65,792 byte に収まる)、P3 の「条件の文」、P3 の Windows (注 266 は最後の要求に当たらない)
- 却下した: P1-1 の、session が終わる相手への逃げ道 (断られた印を次の接続へ引き継ぐ・使わない指定を `connect` に足す)。CREATE にだけ答えて READ に答えないサーバでは、60 秒の期限で session が終わる。
  Finder・Explorer・Linux の cifs も、関連する要求を 1 つのフレームで送るので、そういうサーバはそれらの client とも動かないはずだとみなした (実在は確かめていない)。指定は、報告が来てから足しても互換を壊さない。
  それまでは `read(path:range:)` で避けられる。再提起するなら、そう振る舞うサーバの名前か通信の記録を添える
- 受け入れた: P3 の「使われない場面」(暗号化する接続で MaxReadSize が 65,536 のサーバでは 1 回の上限が 65,484 byte になり、64 KiB の指定は別々に送る)、P3 の credit (credit の上乗せを頼むのは先頭の要求だけ)
- 未確認の疑い 2 件: 同じフレームの CLOSE が失敗を返す話は、CLOSE を入れないので当たらなくなった。lint の規則 (`no_unscoped_smb_create`) から外れる話は、規則に `openReadingStart` を足した

### 実装の反証レビュー (2026-12-28、opus の read-only サブエージェント 1 体、コードと仕様書の読解だけ)

P1 0 件・P2 1 件・P3 9 件。呼び出し元が 2 回起きる・起きない・credit の数が合わない、のどれかになる順番は見つからなかった
(片方だけの時間切れ・送信の失敗・session の終わり・応答の順・`close()`・取り消した後の handle を当てた)。

- 直した
  - P2-1: 同じフレームの READ の応答に署名・暗号化を求める条件を外しても、落ちるテストが無かった。テストを 2 本足した
  - P3-1: READ が失敗しただけで、単独の READ の結果を見ずに「断られた」と決めていた。単独では成功したときだけにした
  - P3-2: 同時に始めた読みの結果が割れると、「断られた」が「使える」に戻った。最初に分かった結果を動かさないようにした
  - P3-9: STATUS_INTERNAL_ERROR は、CREATE が待つことになったときの Windows の応答 (注 266) で、サーバがこの送り方を断った印ではない。1 度成功した接続では、開けるはずのファイルが失敗のまま返っていた。
    どの接続でも、そのファイルだけを単独で開き直すようにした (Windows では確かめていない)
  - P3-8 の 2 件: 応答の AsyncId の検査と、操作の期限を READ に写す所を外しても、落ちるテストが無かった。テストを足した
  - P3-3・P3-4・P3-6・P3-7: `requestTimeout` の数え方・取り消した呼び出しの CLOSE の順番・答えの来ない CLOSE・取り消したときにすぐ戻る条件の説明が、実際の動きと違っていた。文書とコメントを直した
  - P3-5: 「取り消した要求は credit を 1 つずつ持つ」は誤り ([0353](0353-bug-many-operations-at-once-close-a-healthy-connection.md) の表とコードのコメント)。直した
- 直さなかった: P3-8 のもう 1 件 (READ の記録から tree の印を外しても、落ちるテストが無い)。この印を読むのは、`withTree` で開いた tree を切る後始末 (`prepareTreeCleanupIntent`) だけで、
  先頭の読み取りは session の主の tree でしか使えない。`withTree` の中でも使えるようにするときは、この印のテストを足す (コードの `SMBWireRequest.commit(with:messageId:)` にも書いた)

直した差分を、同じレビュアーがもう 1 度見た。P1 0 件・P2 0 件・P3 6 件で、上の指摘の直し方を壊す手順は見つからなかった。6 件とも直した。

- 別の SessionId を名乗る READ の応答を断る検査を外しても、落ちるテストが無かった (READ の記録が CREATE の記録から写す欄を 1 つずつ外して、同時にこちらでも見つけた)。
  テストを 1 本足した。写す欄は 6 つで、外しても落ちるテストが無いのは、上の tree の印だけになった
- 答えの来ない CLOSE のために session が接続を閉じる時刻の説明が違っていた。`cleanupTimeout` では warning だけが出て、閉じるのは後始末の hard の期限 (`readPrefix` の説明)
- 応答を待つ間に取り消した呼び出しでは、CLOSE が次の要求より後に出ることがある。この issue の説明に無かった
- CREATE を単独で送り直したことが、debug のログに出なかった。README の「2 往復になる」も、CREATE にいつも STATUS_INTERNAL_ERROR を返すサーバでは 3 往復なので違っていた
  (まとめて送る前と同じ往復の数。そういうサーバは知らない)
- テストの 2 か所: 実時計で 5 秒止まると落ちうる所を、手で進める時計にした。READ の期限が無くなったときに、名前つきで落ちずに 120 秒の見張りで止まる所を直した

この差分は判定を足していない (説明・debug の 1 行・テストの組み方) ので、3 周目は行わない。

### 確かめていないこと

- macOS SMBX・Windows・NAS では動かしていない。実サーバは Samba 4.15・4.17・4.19・4.22 だけ
- 2 つを断るサーバは手元に無い。断られたときの切り替えは、台本どおりに答える偽のサーバで確かめた
- 利用側 (obaket) のアプリに組み込んだときの表示の速さは測っていない。測ったのは、利用側と同じ順の要求を出す小さいプログラム (上の「利用側の全体の時間」)

## 2026-10-17 時点の棚卸し（B と D は、上の節で変わった）

| 項目 | 状態 | 根拠 |
|---|---|---|
| A. prefix read | ✅ 実装済み | `SMBClientSession.readPrefix` / `withPrefixReadStream`（2026-07-27） |
| A の代替案 `knownSize:`（QUERY_INFO を省く） | ✅ 実装済み | `read(path:range:knownSize:)` / `withReadStream(path:range:knownSize:...)`。`resolvedSize(knownSize:fileId:)` が渡された size を使い、`readBounds(...sizeIsCallerProvided:)` が超過を caller の誤りとして扱う |
| C. READ のパイプライン化 | ✅ 実装済み | issue 102 #14（done）。`streamRead` と `readAll` が `SMBTransferWindow` の driver に載った。WRITE も #15 で同様 |
| 受信側の compound 応答の分割 | ✅ 実装済み | issue 104（done）。`validateResponseChain` / `SMBValidatedResponseEffect.compound` |
| issue 069（CLOSE cleanup の失敗が shared session を巻き添えにする） | ✅ done | C の節で「異常系は未確認」とした前提の 1 つ |
| issue 106（未送信の要求の退役と、転送の chunk の所有を canonical な record に統合） | ✅ done（2026-10-16） | B の部分失敗の後始末が乗る土台。Commit 1〜5 がすべて master に入った |
| **B. CREATE + READ + CLOSE の送信側 compound 化** | 未着手 → 2026-12-28 に、形を変えて実装した | 送信経路で `nextCommand` に 0 以外を入れる箇所は無い（2026-10-17 に `grep -n nextCommand Sources/SMBee/*.swift`。SMBClient の参照は受信側の分割 `validateResponseChain` 周辺だけで、header の初期値は 0） |
| **D. 同時 open handle の上限とバックプレッシャー** | 未着手 → 2026-12-28 に、実装しないと決めた | session 単位の handle 数の上限は無い（同日 grep） |

「現状の事実」の 2（QUERY_INFO を省けない）と 4（`streamRead` が逐次）は**もう成り立たない**。1 は `knownSize:` を渡さない
呼び出しには今も当てはまり、3（送信側の compound が無い）と 5（handle 数の上限が無い）は今も正しい。
→ 2026-12-12: 1 も成り立たない。issue 202 で `read` は大きさを CREATE の応答から取るようになり、`knownSize:` を渡さなくても QUERY_INFO を送らない
（`SMBeePerformanceRegressionTests` が `read.commands.QUERY_INFO` = 0 を固定している。下の計測の実測でも 1 件あたり CREATE 1・READ 1・CLOSE 1）。
今は `readPrefix`・`read(path:range:)` のどちらも 1 件あたり 3 往復で、B（compound）が減らせるのは CREATE と CLOSE の 2 往復。

### B を保留している理由（2026-10-17 に見直した）

- **gate が未発火**: consumer（obaket）からのサムネイル遅延の報告は無い。実 NAS での小さい READ の往復の実測も無い。
- **小さい READ のコストは未実測**: `docs/performance-resource-baseline.md` の「2026-10-09」節は、container の Samba に RTT を足して（0 / 5 / 20 ms）
  1 MiB と 64 MiB の転送を測ったもの。CREATE / CLOSE の往復が支配する小さい prefix read の件数比例のコストは入っていない。
  localhost の実測（2026-08-01 追記、1 件あたり約 1.5 ms）からの見積もりのまま（30〜60 件で 50〜90 ms）。下の「B に見合うかを決める計測」を先にやる
  → 2026-12-12 に測った (進捗の run 48822930023)。1 件あたり「追加 RTT × 3 + 定数」で、60 件は RTT 5 ms で約 1 s、20 ms で約 3.7 s
- **規模が大きい**: 送信の中核（複数の MID の確定・chain 全体の credit charge・要求ごとの署名・暗号化時に chain を 1 つの transform で包む・
  related の要求での FileId の引き継ぎ）と、部分失敗（CREATE 成功・READ 失敗で handle が残る）の後始末が要る。後始末は issue 106 の
  canonical な record・退役・FileId の利用の待ち（M3）とつながるので、M3 / M4 と同じ規模のレビューが要る見込み。
  MS-SMB2 の compound の規則（related の要求のエラーの伝わり方など）を実サーバ（Samba / macOS / Windows）で確かめる必要もある
- 前提だった issue 106 は 2026-10-16 に完了したので、「106 が片付くまで着手しない」の条件は解消した
- **再開の trigger**: (1) obaket からサムネイル / 動画 window の遅延の報告が来る、または (2) 下の計測で、CREATE / CLOSE の往復が
  支配的で B による削減が consumer の体感に届く大きさだと数字で示せたとき

### B に見合うかを決める計測（2026-12-12 に CI で測った。結果は下の進捗）

既存の `network-performance-study`（`.github/workflows/network-performance-study.yml`、`bin/ci/network-performance-study-run`）は
MiB 単位のファイル全体の転送しか測れない（`sizes_mib`）。小さい READ を測るには実験を足す必要がある:

- 測るもの: 64 KiB の `readPrefix` を N 件（例: 30 / 60）、`knownSize:` あり / なし、RTT 0 / 5 / 20 ms（既存の `rtt_levels` と同じ足し方）
- 出すもの: N 件の所要の合計と 1 件あたり、1 件あたりの往復回数（CREATE / QUERY_INFO / READ / CLOSE の数。perf regression の契約と同じ数え方）
- 判断: 「RTT × 往復の削減数 × N」の見積もりが実測と合うかを確かめ、B で減らせる量（1 件あたり CREATE + CLOSE の 2 往復）が、
  consumer の画面に効く大きさ（例: 可視 30〜60 件で数百 ms 以上）かを判断する。実 NAS で測れるなら、そちらを優先する

### D を保留している理由

consumer は動画サムネイル生成を幅 1 の gate で直列化しており、同時に開く handle は実質 1 本（2026-08-05 の観測から変わっていない）。
→ 2026-12-28: 画像の先頭 64 KiB は 4 並列という記録があり、この説明は動画にしか当てはまらない（冒頭の節の D）。
**trigger**: consumer が並列でサムネイルを作るようになった、またはサーバの handle 数の上限に当たって STATUS_* で失敗した報告が出たとき。

## 背景

consumer（obaket）は SMB 上の画像に対して **client-side サムネイル生成** を行う。その取得パターンは
「多数のファイルについて、それぞれ先頭 64 KiB だけ読む」で、既存の download / 大容量 read とは
コスト構造がまったく違う:

- 転送量は小さい（64 KiB）が **件数が多い**（可視 30〜60 件）。
- したがって **往復回数がコストの支配項**であり、スループットではなくレイテンシが効く。

既存の公開 API（`SMBClientSession.read` / `withReadStream`）はこの用途に対して往復が多い。

## 現状の事実（実装確認済み）

1. **通常ファイルの読みで 4 往復**。`read` / `withReadStream` はどちらも
   `create` → `queryInfo` → `readChunk`（1 回以上）→ `bestEffortClose` を個別のリクエストとして送る
   （空ファイルなど READ が出ないケースは 3 往復。「最低 4」ではない）。
2. **QUERY_INFO が常に発行される**。呼び出し側が range を明示していても、`readBounds` が
   `stat.size` でクランプするために必ず 1 往復増える。呼び出し側が listing で size を既に
   知っているケース（サムネイル生成はまさにこれ）でも省略できない。
3. **compound（chained）リクエストが未実装**。`SMB2Header.nextCommand` フィールドは codec に
   存在するが、複数コマンドを 1 フレームに連結して送る経路は無い。SMB2 の CREATE+QUERY_INFO+
   CLOSE / CREATE+READ+CLOSE 連鎖が使えていない。
4. **`streamRead` は逐次**。`readChunk` を 1 つずつ await して次を送るため、full fetch fallback
   （最大 16 MiB）では `maxReadSize` 単位の往復がそのまま直列に並ぶ。credit window
   （`SMB2CreditWindow`）と多重化受信（`wireRequests` + 受信ループ）は既にあるので、
   READ をパイプライン化する下地はある。
5. **同時 open handle 数の上限が無い**。consumer が N 並列でサムネ生成すると N 個の handle が
   同時に開く。サーバ側上限に当たったときの挙動は未検証。

## 追加観測: 動画 range read という第 2 の consumer profile（2026-08-05、obaket 実機 SMB）

起票時の profile は「多数のファイルの先頭 64 KiB を読む」だったが、**同じ往復コストが
まったく違う形でもう 1 つの経路に効いている**ことが実測で分かった。

obaket は動画のプレビュー / サムネイルで 1 ファイルを **4 MiB の window に割って順に読む**
（window ごとに cancel 再確認と revision gate 再評価を行う設計）。この経路では
`withReadStream` が **window ごと**に呼ばれるため、上記「現状の事実 1/2」の
CREATE → QUERY_INFO → READ×N → CLOSE が **4 MiB ごとに 1 セット**発生する。

実測ログ（344 MB / 4.8 GB の mp4、SMB）:

- 連続再生中、4.2 MB の `[storage-request]` が完全に直列で 7 本連続（window ごとに 1 read）
- AVPlayer の `observedBitrate` は 69.2 Mbps。4 MiB の転送は約 0.49 秒で、
  そこに CREATE+QUERY_INFO+CLOSE の往復が毎回乗る

この profile に対する含意:

1. **`knownSize:`（A の代替案）は prefix read だけでなく ranged read にも効く**。
   consumer は listing で size を持っている（obaket の動画経路は `ObjectMetadata.size` が
   非 nil であることを生成の前提条件にしており、`totalBytes` として loader に渡している）。
   `readBounds` の EOF クランプのためだけの QUERY_INFO は、window ごとに 1 往復ぶん無駄になる。
   B（compound）より実装コストが低く、window 経路にも prefix 経路にも同時に効く。
2. **B（CREATE+READ+CLOSE の compound 化）はこの profile でこそ効く**。1 ファイルに対し
   数十〜数百 window を開くため、window あたり 3 往復の削減がそのまま積み上がる。
   → 2026-12-28: 成り立たない。この profile は B の対象にしなかった（冒頭の節の「B の対象にしなかったもの」）。
3. **C（READ パイプライン化）と組になる consumer 側の先読みは実装済み**
   （obaket `issues/462-perf-video-range-window-prefetch.md`）。preview の大 range は、現 window の
   最初の respond 成功後に次 window を request 単位 depth=1 で先行 open する。一方、obaket の
   `StorageServiceKind.maxConcurrentConnectionsHint(.smb) = 1` は変更していない。この hint は
   transfer engine の job 数と transfer wire budget を絞るもので、preview range read はその経路を
   通らないと判明したため、先読みを有効にするための hint 見直しは前提ではなかった。
   SMBee 側では正常系の複数 outstanding が成立することを今回 E2E で確認したが、C の
   `streamRead` 内 READ pipeline 自体は未実装である。
4. **D（同時 open handle の上限）は現状この profile では顕在化していない**。obaket は動画
   サムネイル生成を幅 1 の gate で直列化しているため、同時に開く handle は実質 1 本。

なお consumer 側は「小さい尻尾のためだけに window を 1 つ増やさない」等の緩和を入れたが、
それは往復回数そのものを減らすものではない（`obaket issues/done/460-...` の trade-off）。
**往復を減らせるのは SMBee 側の A(knownSize) / B / C だけ**。

## 欲しいもの（候補・優先度順）

### A. prefix read: QUERY_INFO を省略できる部分 READ — ✅ 実装済み（冒頭の更新履歴参照）

「先頭 N バイトを読む。ファイルが N 未満なら取れた分だけ返す（EOF はエラーにしない）」という
API を用意する。現状は EOF クランプのために QUERY_INFO を強制しているのが往復増の直接原因。

- READ が `STATUS_END_OF_FILE` を返したら短く返す（`read` の「short read は error」契約とは別レーン）。
- 呼び出し側が既知の size を渡せる口（`knownSize:`）でも代替可能。どちらが素直かは設計で決める。

### B. CREATE + READ + CLOSE の compound 化

`nextCommand` 連鎖を実装して 1 往復にまとめる。A と組み合わせると **4 往復 → 1 往復**。
実装コストは A より高く、compound 応答の分解・部分失敗（CREATE 成功 / READ 失敗で handle が
残る）の扱いを決める必要がある。**A を先に入れて効果を測ってから判断する**のが妥当。

### C. READ のパイプライン化（full fetch 経路） — ✅ 実装済み（issue 102 #14。下の検証状況は 2026-08-12 時点の記録）

`streamRead` で credit の許す範囲だけ先行して READ を投げる。chunk 順序の保証と
onChunk の逐次呼び出し契約を壊さないこと（consumer は progressive decode に順序を仮定している）。

**2026-08-12 時点の検証状況（C は未完了）**:

- `a2efb8b` / `d81c668` で
  `Tests/SMBeeTests/SMBeeSharedSessionRangedReadE2ETests.swift` に container Samba E2E を追加した。
  同一セッション・同一ファイル上で 3 本の ranged read を同時開始し、各 range の全 byte と長さが
  完全一致することを確認した。
- consumer callback を止めずに読み、test seam の
  `SMBClientSession.wireSessionForTesting()` と
  `SMBSession.sentPendingResponseCountForTesting()` を使って、送信済み pending response が同時に
  2 本以上になる瞬間を観測した。messageId demux は既に実装済みであり、今回その経路で実際に
  wire 上の複数 outstanding が成立することまで確認した。
- 3 本中 1 本を cancel しても残り 2 本が完走し、同じセッション上の後続 read も成功した。
  success / one-cancel の反復後にも probe read が成功し、テストの反復範囲では pending response / credit /
  remote handle の枯渇を観測しなかった。初版が CI で失敗した直前の credit balance も 614 だった。
- 変異検証では credit を 1 に制限して厳密な単一 in-flight にすると red になり、軽量化後も
  wire-level multi-flight の検知力が残ることを確認した。

これは**正常系の並行 ranged read を E2E で確認した**という範囲に限る。複数 outstanding 全般の
安全性を実証したものではない。特に issue 069（CLOSE cleanup 失敗が shared session を巻き添えにする）
の障害は注入していない。consumer の先読みは、seek 等で使われなかった window の CLOSE を増やし、
069 の発生確率を上げる。異常系を含む安全性は未確認であり、C の READ pipeline 実装・順序保証・
backpressure の検証も残っている。

### CI E2E の新しい懸念（2026-08-12）

暗号化必須の container Samba を使う CI では WRITE が約 50 KB/s と極端に遅く、1 MiB の WRITE に
18〜27 秒かかった。`a2efb8b` 初版は各テストで 12 MiB を upload したため、3 テストが
`connectionClosed` / timeout で red になった。`d81c668` で upload 合計を 48 MiB から
8.125 MiB（83% 削減）へ落として解消したが、並行 READ 機構の問題ではないと診断できた範囲に
留まる。既存の `RangedReadCancelStorm` も CI で 182 秒かかっており、E2E suite 全体が元々
timeout 境界に近い。今後 E2E を追加・増量するときは、READ の検証時間だけでなく fixture upload の
WRITE コストと suite 全体の時間余裕を考慮する必要がある。

### D. 同時 open handle の上限とバックプレッシャー

セッション単位で「同時に開く handle 数」の上限を持ち、超過分は待たせる。サーバ側上限に
当たって STATUS_* で失敗するより、待つほうが consumer にとって扱いやすい。

## 測定を先にやる（Aの前）

「往復が支配項」は構造からの推論であり、実測していない。**まず現状のコストを測ってから**
API を追加する:

- container Samba に対し、64 KiB prefix read × N 件の総時間と往復回数を測る。
- `issues/003` の perf regression 基盤（`SMBeePerformanceRegressionTests`）に
  「小さい部分 READ の往復回数」を契約として固定できるか検討する。往復回数は環境非依存の
  指標なので、この基盤に載せやすいはず。

これをやらずに A/B を入れると、効いたかどうかを主張できない。

## Non-goals

- サムネイル生成そのもの（デコード・縮小）を SMBee が持つこと。SMBee の責務はバイト転送まで。
- EXIF / コンテナ解析。呼び出し側（consumer）の責務。

## 受け入れ条件（A を実装する場合）

- 先頭 N バイト読みが **QUERY_INFO なし**で成立し、ファイルが N 未満でもエラーにならない。
- 既存の `read` / `withReadStream` の契約（`read` の short read = error、`withReadStream` の
  onChunk 逐次・順序保証）を変えない。
- unit で EOF 到達・0 バイトファイル・N > size・N == size の境界を固定する。
- production の wire を触るため、`bin/e2e/smoke-all`（3 プロファイル）を commit 後に通す。

## 2026-08-01 追記: B/C/D の着手判断（issue 068 の実測データによる）

issue 068 close 時の再計測（container Samba・64KiB prefix read、`432c261` / `9e6cde7` の
CREDIT_FIFO_HOL_READ_TIMING）で B の価値判断に使える実測が取れた:

- prefix read 全体（CREATE+READ+CLOSE）: baseline ~2ms、大 WRITE 競合時 p50 10-14ms
- うち READ transaction 単体（pending→recv）: baseline ~0.85ms、競合時 ~3ms
- → **prefix 全体の 60-70% は CREATE/CLOSE と処理間の残差**。B（compound、3→1 往復）は
  localhost でも件数比例の削減余地があり、実 NAS（RTT が ms 級）では 2×RTT×件数の削減になる

判断: **B は「価値の見込みあり」だが着手は保留のまま**。理由:
1. issue の gate（consumer 実害）が未発火（obaket からのサムネイル遅延報告なし）
2. compound (related requests) は wire 中核（credit・署名・demux の複合 request 対応）の
   大きめ実装で、issue 010 §方針 1（single reader 構造改修）と同時期にやると危険
3. 実 NAS の RTT 実測（compatibility matrix 作業）が先。localhost の 1.5ms/件では
   30-60 件でも 50-90ms で、実害 gate（issue 068 と同じ基準）未達

C / D は B より優先度が下がる。C は full fetch 経路の pipeline 自体は未実装だが、consumer 側では
動画 preview の次 window 先読みが実装され、正常系の複数 outstanding が成立する前提までは E2E で
確認できた。D は A の運用実績待ち。

## 進捗

- 2026-12-12: 「B に見合うかを決める計測」の道具を足した
  - `Tests/SMBeeTests/SMBeeSmallReadPerformanceE2ETests.swift`: N 件の先頭 64 KiB を 1 件ずつ読む batch を 1 sample とし、`readPrefix` と `read(path:range:)` の 2 つで測る。
    batch の wall・1 件あたりの wall・1 件あたりの CREATE / QUERY_INFO / READ / CLOSE の数を JSONL に出す（command の数は平文の frame のときだけ。暗号化の profile では null）
  - `.github/workflows/network-performance-study.yml` に `workload`（`transfer` / `small-read`）・`small_read_files`・`small_read_kib` を足した。RTT の足し方・arm・集計は transfer と同じ道具を使う。
    `cmac-ab` では回せない（古い commit に `readPrefix` が無い）。`bin/ci/test-performance-scripts` が、知らない workload と cmac の arm を断ることを見る（cmac を断る分岐を消す変異 → 赤）
  - `TransportCounter`（`SMBeeNetworkPerformanceE2ETests.swift`）は CREATE・CLOSE・QUERY_INFO も数える。transfer の JSONL の項目は変えていない
  - 手元（Apple container の Samba・smb311-signing-required・RTT を足さない・debug build・batch 5 / 10 件 × 3 sample）で通した: 2 つとも 1 件あたり CREATE 1・QUERY_INFO 0・READ 1・CLOSE 1、内容は全部一致。
    1 件あたり 3〜5 ms（debug build の値で、判断には使わない）。`bin/ci/summarize-network-performance-study` がこの JSONL をそのまま読めることも確かめた
- 2026-12-12: CI で測った (`Network performance study` run 48822930023、commit 6954033、`experiment=profiles`・`workload=small-read`・
  `rtt_levels=0,5,20`・batch 30 / 60 件 × 64 KiB・5 invocations × 3 samples・warm-up 1・GitHub の ubuntu runner の container の Samba)。値は 1 件あたりの wall の median (ms、各 15 sample)。
  内容は全 sample で一致。readPrefix と range、30 件と 60 件の差は noise の内なので 1 列にまとめた

  | 足した RTT | smb311-signing-required | smb302-encrypted-required |
  |---|---|---|
  | 0 ms | 0.92 | 2.9 |
  | 5 ms | 15.95 | 18.4 |
  | 20 ms | 61.05 | 63.6 |

  - 1 件あたりは「足した RTT × 3 + 定数」(署名 0.9 ms・暗号化 2.6〜3.6 ms) に沿う。往復の数は署名の profile で 1 件あたり CREATE 1・QUERY_INFO 0・READ 1・CLOSE 1 (暗号化の frame は数えられないので null)
  - batch の所要: 60 件で RTT 5 ms は 0.96 s、20 ms は 3.66 s (署名)。B (CREATE + READ + CLOSE を 1 往復) は 1 件あたり 2 往復を減らすので、見積もりは 60 件で 5 ms −0.6 s (→ 約 0.36 s)、
    20 ms −2.4 s (→ 約 1.3 s)。B の再開の trigger (2)「30〜60 件で数百 ms 以上」は、RTT が 5 ms 以上の網では数字の上で満たす (RTT 0 の LAN 相当では 60 件で 55 ms で、満たさない)
  - 実 NAS では測っていない。consumer (obaket) からの遅延の報告も無い (trigger (1) は未発火)
  - 同じ削減は、複数のファイルの読みを同時に出す (consumer が幅 1 の gate を広げる。D の handle 数の上限と組になる) でも得られる。B は送信の中核と部分失敗の後始末に触る大きい変更、
    同時に出す形は consumer の変更 + D。どちらで RTT を隠すかは判断が要る (未決)
    → 2026-12-28: B を選んだ (ユーザーの依頼「これをやって」)。画像の先頭の読み取りは既に 4 並列という記録で、同時に出す形は B と重ねて使える
- 2026-12-28: B を実装し、D は実装しないと決めた (冒頭の節)
  - 準備 (commit「refactor: SMB2 header の offset と MessageId の書き込みを、SMB2Header にまとめる」)、上限の数え方の修正 ([0353](0353-bug-many-operations-at-once-close-a-healthy-connection.md))、B の本体の順に入れた
  - テスト: unit は `SMBCompoundedReadTests` (33 本) と codec・検証・台本の部品。実サーバは `SMBOperationalCoverageE2ETests` の 3 本で、1 件が 2 フレームで済むことはどの設定でも、
    handle が残らないこととロックされた範囲の失敗は署名と暗号化の設定で見る。Samba は READ を別の thread で読むと 2 つのフレームで答えるので、`smb311-cmac-signing` と `smb311-ccm-encrypted` では
    同期に読ませ (`aio read size = 0`)、1 つのフレームで届く応答も通す。手元では `test/e2e/smb/` の 13 の設定の全部と、Samba 4.15.13・4.17.12・4.19.5・4.22.11 で通した
  - macOS の暗号の経路: `smbcli` は先頭の読み取りを使わないので、手元の確認プログラムを macOS で動かし、container の Samba (署名 2 種類・暗号化 3 種類の設定) から読んだ。
    大きさと長さの 56 通りと、同時の 200 件の内容が全部一致し、warning は 0 件。64 KiB 以下の 241 件のうち 183 件が 1 つのフレームで出て、58 件は同時に並べたときに credit が足りず、別々に出た (通信のログで数えた)
  - 実装をわざと壊す確認: 43 通りの壊し方の全部で、狙ったテストが落ちた。うち 3 通りは狙いを直して当て直した
    (2 通りは狙ったものとは別のテストが落ち、1 通りは絞り込んだ 1 本では落ちず、`SMBCompoundedReadTests` の全部を回すと落ちた)。
    レビューの指摘を直した後の実装にも 18 通りを当て、全部で狙ったテストが落ちた (うち 1 通りは、当てて見つからなかったのでテストを足した)
  - CI の `Network performance study` で前後を比べた ([run 52311069939](https://github.com/jiikko/swift-smbee/actions/runs/52311069939)、`experiment=fix-ab`、前 = `8c10bc09`・後 = `253132d0`、release build、
    同じ runner で交互に 20 組 × 3 sample、60 件 × 64 KiB を 1 件ずつ)。`readPrefix` の 1 件あたりの所要の中央値:

    | 設定 | 足した往復 | 前 | 後 | 差 (95% CI) | 60 件の所要 |
    |---|---|---:|---:|---|---|
    | smb311-signing-required | 0 ms | 0.93 ms | 0.49 ms | −47.3% (−47.7〜−46.9) | 0.06 → 0.03 s |
    | smb311-signing-required | 5 ms | 15.96 ms | 5.47 ms | −65.7% (−65.7〜−65.7) | 0.96 → 0.33 s |
    | smb311-signing-required | 20 ms | 61.05 ms | 20.50 ms | −66.4% (−66.4〜−66.4) | 3.66 → 1.23 s |
    | smb302-encrypted-required | 0 ms | 2.71 ms | 1.48 ms | −45.8% (−46.5〜−45.1) | 0.16 → 0.09 s |
    | smb302-encrypted-required | 5 ms | 18.05 ms | 6.40 ms | −64.5% (−64.6〜−64.4) | 1.08 → 0.38 s |
    | smb302-encrypted-required | 20 ms | 63.35 ms | 21.54 ms | −66.0% (−66.1〜−65.9) | 3.80 → 1.29 s |

    差は組ごとの比の幾何平均で、6 つとも Holm で補正した p は 2.3e-05。変えていない `read(path:range:)` も対照として同時に測り、差は −0.25〜+0.22% だった (p は 0.095〜1)。内容は 1,440 sample の全部で一致した。
    表の全部と条件は `docs/performance-resource-baseline.md` の「先頭の読み取りを 1 往復にした後」に書いた
  - CI の Performance ([run 52311048328](https://github.com/jiikko/swift-smbee/actions/runs/52311048328)、前の master `60339231` と同じ runner で 20 組): 大きいファイルの read は +0.31% (95% CI −0.53〜+1.67%)、
    write は −0.11% (−0.95〜+0.88%)、CPU 時間 4 つの Holm で補正した p は 0.35〜1.0。6 つとも、測るコードが同じ run でも出た差の幅に入る。gate は通った
  - CI の E2E ([run 52311048382](https://github.com/jiikko/swift-smbee/actions/runs/52311048382)) は 14 job の全部が成功した
  - CI の Test ([run 52311048366](https://github.com/jiikko/swift-smbee/actions/runs/52311048366)) は job「E2E launcher scripts」が落ちた。必須のテストの一覧 (`test/e2e/required-tests/supplemental.txt`) に 1 本足したのに、
    起動スクリプトの自己テストが持つ「通った」の見本は 1 本分のままだった。見本を一覧から組み立てる形に直した (commit「test(e2e): 起動スクリプトの自己テストを、必須のテストの一覧が増えても落ちない形にする」)。
    unit は Linux と macOS の job で通った。`macos-tsan` と `macos-15` は runner が付かずに取り消された
  - 直した後の push の CI: Test ([run 52323036762](https://github.com/jiikko/swift-smbee/actions/runs/52323036762))・E2E ([run 52323036913](https://github.com/jiikko/swift-smbee/actions/runs/52323036913))・Performance ([run 52323036770](https://github.com/jiikko/swift-smbee/actions/runs/52323036770))・
    Samba Compatibility ([run 52323036755](https://github.com/jiikko/swift-smbee/actions/runs/52323036755)) が全部成功した。Test の `macos-15` と `macos-tsan` は runner が 3 回続けて付かず、4 回目の起動で走って通った。
    Performance は 1 つ前の push (`253132d0`) と 20 組を比べ、read −0.27% (95% CI −0.66〜+0.10%)・write −0.61% (−1.61〜+0.28%)、CPU 時間 4 つの Holm で補正した p は 0.50〜0.98。
    6 つとも、測るコードが同じ run でも出た差の幅に入る
