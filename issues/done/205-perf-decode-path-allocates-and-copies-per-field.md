# 205 (perf): decode と受信の経路が、応答 1 つごとに配列を確保して写す

起票日: 2026-12-05

## 概要

応答を読む経路に、要らない確保と写しが 4 つの形である。どれも応答 1 つごと (C・D は frame・read 1 回ごと) に起きる。

performance 監査 (forge Minimum+。2026-12-05) の発見。**効果は全部見積もりで、実測は無い**。[done/061](061-perf-create-measurement-driven-follow-up-issues.md)・[done/097](097-perf-samba-real-transfer-measurement.md) が「所要の 10% 以上の実測が無い候補は起票しない」と決めているので、
この issue は「測る候補の一覧」として置き、**直す前に測る**。測って 10% に届かない項は、この issue に結果を書いて外す。

## 詳細

### A. SMBByteReader の整数の読みが、1 回ごとに配列を作る

該当: `Sources/SMBee/BinaryCodec.swift` の `SMBByteReader.readUInt16LE`・`readUInt32LE`・`readUInt64LE`・`skip` → `readBytes(count:)`

- `readUInt32LE` は `readBytes(count: 4)` を呼び、`readBytes` は `Array(bytes[offset..<offset + count])` で配列を作る。`skip` も `readBytes` を呼んで結果を捨てる (読み直した)
- `SMBByteReader` を使うのは、応答 1 つにつき header の後ろの数欄 (StructureSize・Offset・Length など) だけ (`SMBByteReader(` は `Sources/SMBee` 全体で 22 か所)。
  欄の多い所は確保しない関数を使っている: stat の `decodeNetworkOpenInformation` は offset を受ける `readUInt64LE(_:at:)`、列挙の entry は `ArraySlice` を受ける読み
- 発火条件: 応答 1 つにつき小さい配列を 3〜5 個。entry の数には依らない。**単独で直す価値は小さく、B の置き換えと一緒に直す程度の扱い**
  (調査の「欄ごとに確保し、列挙と stat で数が増える」は反証レビューで崩れた)

### B. 応答の全体を、先頭の数 byte を読むために写す

該当: `Sources/SMBee/SMB2ReadCodecs.swift` の `Array(bytes.dropFirst(SMB2Header.encodedSize))` の形が 12 行、`Sources/SMBee/SMBNegotiate.swift` に 1 行 (計 13 行。`grep -c 'Array(.*dropFirst'` の 14 行のうち 2 行は reparse の data の写しで別の形)。代表は `SMB2Read.decodeResponse`

- READ の応答は最大約 1 MiB。header の後ろを配列に写してから、長さなどの 8 byte を読む (payload はその後でもう 1 回写す)
- 発火条件: READ の応答ごと。1 GiB の read で約 1 GiB 分の余分な memcpy (見積もり)
- A の reader に「開始位置を受ける init」を足せば、写さずに読める。READ だけを手で直すと、decode の読み方が 2 通りになる

### C. 受信が容量を予約せずに伸ばす

該当: `Sources/SMBee/SMBClient.swift` の `receiveExactly` (空の配列に `bytes += chunk` を繰り返す。読み直した)、`Sources/SMBee/POSIXSocketTransport.swift` の `receiveBlocking` (調査の報告: recv ごとに残りの量の分を確保する)

- 発火条件: frame が複数の recv に分かれて届くとき (実回線の大きい応答)。性能の関門の fake の transport は 1 回で全部返すので、関門はこの形を見ない

### D. readAll が総量を知っているのに予約しない

該当: `Sources/SMBee/SMBClientAPI.swift` の `readAll`、`Sources/SMBee/SMBLocalTransferHelpers.swift` の `SMBReadAccumulator.append`

- 見積もり (調査の報告): 1 GiB の全体の read で、伸ばす途中に最大約 1.5〜2 GiB が同時に生きる
- 発火条件: 大きいファイルを `read` で全部メモリに読むとき

## 対応方針

1. 先に測る。AB/BA の比較は Performance の workflow (`bin/ci/run-resource-performance` → `bin/ci/compare-resource-performance`) で、測る操作は read_stream と write_stream だけ。
   B は read_stream に出る。A がかかる stat・列挙はこの比較に含まれない (測るなら操作を足す)。`bin/ci/run-performance-regression` は debug の契約を手で回す道具で、所要の計測には使わない (冒頭のコメント)。
   C・D は実回線でしか出ないので、network の計測の job で比べる。その job は今、テストの失敗を拾えない ([196](../196-bug-performance-network-step-swallows-swift-test-exit-status.md))。196 を先に直す
2. A: 範囲を確かめてから `bytes[offset]` を直接読んで組み立てる。`skip` は offset を進めるだけにする。返す値と、足りないときに throw する条件は変えない
3. B: reader に開始位置を受ける init を足し、`Array(dropFirst)` の形を A と同じ変更でまとめて置き換える。[146](../146-chore-duplication-audit-low-findings-and-rejections.md) の codec の寄せと同じ変更にできる
4. C: `receiveExactly` の頭で `reserveCapacity(count)` (最初の chunk が全量なら、そのまま返す)。recv の長さに上限を付ける案は syscall の数が増える向きなので、測ってから別に決める。
   呼び出し側のバッファへ受ける口は公開の protocol の拡張になるので、ここでは扱わない
5. D: `SMBReadAccumulator` に予約の口を足す。range の read では長さが `UInt64.max` になりうるので、上限は解決した大きさで決める

署名の検証・送信の packet の写し (`sign` の引数を inout にする案など) は、done/061・done/097 の決定に当たるので挙げない。

## テスト

- A・B: 今の decode のテストが、返す値と truncated の条件を固定している。置き換えは挙動を変えない commit として単独で入れる
- 性能の効果は 1 の前後の実測で示す (テストでは固定しない)
- decode の経路を変えるので `make test` → `bin/e2e/container-samba.sh`

## 関連ファイル

- `Sources/SMBee/BinaryCodec.swift`・`Sources/SMBee/SMB2ReadCodecs.swift`・`Sources/SMBee/SMBNegotiate.swift`
- `Sources/SMBee/SMBClient.swift`・`Sources/SMBee/POSIXSocketTransport.swift`・`Sources/SMBee/SMBClientAPI.swift`・`Sources/SMBee/SMBLocalTransferHelpers.swift`
- [138](138-bug-dcerpc-bind-ack-traps-on-short-input-unchecked-le-readers.md) (同じ reader の、範囲を確かめない読みの件)

## 進捗

- [x] B の実測 (2026-12-09): **10% に届かないので外す (A も一緒に外す)**。試作は `SMB2Read.decodeResponse` が header の後ろを写さずに `readUInt16LE(_:at:)`・`readUInt32LE(_:at:)` で欄を読む形 (stream の読みの経路 `SMBClient.swift` の 2 か所がこれを呼ぶ)。
  測り方: Linux の container (`bin/ci/swift-image`、8 CPU) の release で `SMBeeResourcePerformanceTests/testSyntheticReadStreamResourceUsage` (320 MiB・64 KiB の READ) を、f2f3dd0 と試作を交互に 6 組。
  read_stream の throughput の中央値 630.9 → 640.9 MiB/s (+1.6%)、user CPU の中央値 491 → 485 ms (-1%)。別々に build した 2 つの間の揺れを見る対照の組は置いていないので、+1.6% が試作の効果かも分からない。どちらにしても 10% に遠い
- [x] D の実測 (2026-12-09): `SMBReadAccumulator` に予約の口を足し、`readAll` で読む長さを予約する試作を、環境変数で切り替えて同じ binary で測った。192 MiB の全体の `read` (64 KiB の READ) で、read の間に増えた最大 RSS が
  予約なし 約 196 MiB (4 回とも 200256〜200280 KB) → 予約あり 約 128 MiB (4 回とも 130560〜130640 KB)。所要は測っていない
  - [x] 入れた (2026-12-10。commit「perf(read): 全体の read は読む長さを 256 MiB まで先に予約し、倍々の伸びの写しを省く」と「test(read): 予約の capacity の余裕を macOS の丸めに合わせ、上限の値をテストで固定する」)。
    `SMBClient.readAll` が `SMBReadAccumulator(expectedLength:)` に読む長さを渡し、`min(長さ, SMBReadAccumulator.reservationLimit = 256 MiB)` を予約する。
    上限の決め方は opus の反証レビューを通した (ユーザーの委任による判断):
    - 64 MiB は採らない。Swift の `append(contentsOf:)` は `max(必要量, 2 × 今の capacity)` に伸びるので、64 MiB を超えると 128 → 256 MiB の伸びと写しが残り、測った 192 MiB の場合で効果が消える
    - 1 GiB は採らない。iOS (extended virtual addressing の無いとき) で確保が通るかを確かめられない。上げるならそれを確かめてから (テストが 256 MiB をリテラルで固定している)
    - 物理メモリの割合で決める案は、環境で値が変わりテストに注入口が要るのに、得られるものが固定の値と同じなので採らない。届いたデータで裏付けた分だけ予約する案は、最後の伸びの写しが残り山が下がらないので採らない
    - 効果の数字は上の試作の測定 (192 MiB で 196 → 128 MiB)。入れた予約の量は試作と同じ (192 MiB < 上限) で、入れた後に測り直してはいない。所要は測っていない
  - 敵対的レビュー (opus、2026-12-10) の結果: P1 1 件・P2 1 件・P3 1 件を採った。
    - P1 (macOS の丸めで capacity の assert が赤になる) は script で実測して直した。Darwin では倍々に伸ばした配列も予約と同じ capacity になるので、read の capacity の assert が予約の有無を見分けるのは Linux だけ
    - P3 (上限の値をテストが固定していない) は直した
  - push の CI で、macos-26 の job だけが read の capacity の assert で落ちた (5 MiB の read で capacity 7,897,056)。Darwin の大きな確保の丸めは OS のリリースで違い、capacity で予約の有無を見分けられないので、その assert は Linux でだけ判定する形にした。
    **macOS での効果 (最大 RSS) は測っていない**。上の数字は Linux だけ。測るなら macOS の release で、上の試作と同じ形 (同じ binary で予約を切り替え) で 192 MiB の全体の read の最大 RSS を比べる
  - **未確認のリスク (P2)**: 偽の大きさを返すサーバに read を N 本並行させると、データを送らずに N × 256 MiB を予約させられる (触らない頁は多くが RSS にならず、仮想のアドレスを使う)。
    仮想のアドレスか commit の数が尽きる環境 (Linux の `vm.overcommit_memory=2`、iOS) では確保の失敗が trap になりうる。再現していない。
    再提起するなら、その環境で並行の read が trap する再現を添える。直す案は、予約を process 全体で合計の上限に収めるか、最初の chunk が届くまで予約しないこと (後者は並行の数を減らさない)
- [x] C の実測 (2026-12-10): **差が揺れに埋もれるので採らない**。試作は `SMBClient.receiveExactly` で、最初の chunk をそのまま受けてから `reserveCapacity(count)` し、残りを足す形 (POSIX の transport の chunk は `maxLength` の容量を持つので、全量が 1 回で届けば写さない)。
  起動時に 1 回読む環境変数で旧い形と切り替え、同じ release の binary で測った。Linux の container から Samba の container (smb302-encrypted-required、CI の network の job と同じ profile) へ、
  `SMBeeNetworkPerformanceE2ETests` の 1 MiB の read / write を 100 回 × 6 round、round ごとに AB / BA を入れ替えた。read の p50 の比 (新 / 旧) は中央値 1.023 (0.976〜1.064)。
  変更が通らない write の比も中央値 1.036 (0.904〜1.117) で、round の間の揺れ (read の p50 で 9.0〜11.4 ms) より小さい差は読めない。
  見積もり: 1 MiB の frame で省ける写しは 100 µs 前後で、暗号化した read 1 回 (約 10 ms) の 1% 前後。試作は戻した
  - 196 は、network の計測の job がテストの失敗を拾う直しが入った (残りは「壊した commit で確かめる」だけ)。ただしその job は今の commit を測るだけで前の master と交互に比べないので、C の比較には使わなかった (別の時間帯の run どうしは比べない)
  - 再提起の条件: 暗号化も署名もしない経路で frame が大きい (MiB 単位の READ) 利用で、受信の写しが所要の 5% 以上を占めるという CPU の profile か、同じ binary で交互に測った差
  - 試作は `SMBProbe.receiveExactly` (既に予約つき) と同じ処理の写しを寄せる機会でもあったが、`SMBClient` 側を変えないので寄せていない
- [x] reader の読みと開始位置の init: [146](../146-chore-duplication-audit-low-findings-and-rejections.md) に移した (2026-12-10。性能の理由では直さないので、146 の評価が割れた点 6 と一緒に決める)
