# 197 (bug): check-test-discovery.sh のクラスの検査が SMBeeTestCase を継承するクラスを見ていない

起票日: 2026-12-05

## 概要

`scripts/check-test-discovery.sh` は、ソースにあるテストクラスが `swift test --list-tests` に出ることを確かめる。クラスを拾う awk は `: ... XCTestCase` と書かれた宣言だけを拾う。
テストクラスの基底を `SMBeeTestCase` に変えた commit (`test: テストごとの見張りで、上限の無い待ちが CI の時間切れまで止まるのをやめる (issue 013)`) の後は、
拾われるクラスが 1 つだけになっている。クラスが丸ごと発見されなくなっても、この検査は落ちない。

false-green 監査 (forge Minimum+。2026-12-05) の発見。分類は F5 (検査対象の集合が想定より狭い)。

## 詳細

該当: `scripts/check-test-discovery.sh` の `source_test_classes` (awk の `class ... :[^{]*XCTestCase`)、同じファイルの `source_test_count` と `discovered_count` の比較。
配線は `.github/workflows/test.yml` の、`scripts/check-test-discovery.sh` を container の中で回す step。

### クラスの検査

- `Tests/` の `class X: Y` の宣言を基底の名前で数えた (`grep -rhoE 'class +[A-Za-z0-9_]+ *: *[A-Za-z0-9_]+' Tests` の末尾の語): `SMBeeTestCase` 83・`XCTestCase` 2 (残りは transport の fake など)
- `XCTestCase` を直接継承する 2 つは `SMBeeTestCase` 自身と `SMBeeNetworkPerformanceE2ETests`。前者のファイル名は `*Tests.swift` ではないので走査されない。拾われるのは後者の 1 クラス
- 文字列 `SMBeeTestCase` は `XCTestCase` を含まない (`SMBee` + `TestCase`) ので、awk の正規表現に当たらない
- CI のログ (run 47359119182) に `TEST_DISCOVERY_METRIC discovered_classes actual=1` が出ている (調査と反証レビューの両方が読んだ)。配線の step は `swift test --list-tests` を `-c` の指定なし (debug) で回す
- 直接の継承は lint (`.swiftlint.yml` の `no_direct_xctestcase_subclass`) が禁じているので、今後足すクラスは必ずこの検査の外になる

### メソッドの数の検査

- 比較は合計の数だけ (`discovered_count < source_test_count` で落ちる)。どのメソッドが欠けたかは見ない
- `source_test_count` は `#if ... #endif` の中のメソッドを全部数えない。`Tests/SMBeeTests/*Tests.swift` の `#if` を数えると 41 行で、うち `#if DEBUG` が 24 行 (ほかに `#if !DEBUG` が 1 行。その中にテストメソッドは無い)
- CI の build は debug なので、`#if DEBUG` の中のテストは発見されて `discovered_count` に入る。その分だけ、発見された数が下限を上回る
  (run 47359119182 のログで `discovered_tests actual=960 source_lower_bound=919`。反証レビューが awk を実物に当てて数えた内訳は、無条件 919・`#if DEBUG` の中 41・`#if canImport(Network)` の中 12。
  余りの 41 は `#if DEBUG` の中のテストメソッドの数で、`#if` の行の数と同じ値なのは偶然)
- 余りの数までなら、無条件のテストメソッドが発見されなくなっても合計の比較は通る

### この検査が名指ししている退行

スクリプトのコメントが書いているとおり、新しく足したテストのファイル・クラスが compile はされるが SwiftPM / XCTest に発見されないこと。

### 発火条件

- クラス: `SMBeeTestCase` を継承するクラスが、Linux の `--list-tests` に出なくなる (発見の仕組みの退行・`#if` の書き損じでクラスごと消える など)。
  クラスの検査は 1 クラスしか見ないので通る。メソッドの数の検査は、消えたメソッドの数が余り (報告の時点で 41) を超えなければ通る
- メソッド: 無条件のテストメソッドが余りの数まで発見されなくなる

### その退行を当てたら red になるか

未確認。スクリプトと宣言の数を読んだ結果で、発見の一覧からクラスを消した入力でスクリプトを回してはいない。

## 決定 (2026-12-05 ユーザー)

- 1 (小さく直す: 拾う基底を `XCTestCase` と `SMBeeTestCase` にし、拾ったクラスが 0 か極端に少ないときに落とす) を採る。2 の案は採らない

## 対応方針

修正の深さは 2 段あり、どこまでやるかはユーザーの判断が要る (調査の 3 体は 1 を挙げ、相互の反証で 2 が出た)。

1. 小さく直す: awk が拾う基底を `XCTestCase` と `SMBeeTestCase` にする。拾ったクラスの数が 0 か、極端に少ないときに落とす
   - 失うもの: 中間の基底クラスをもう 1 つ足すと、同じ見落としがもう一度起きる (基底の名前を並べているだけなので)
   - クラスごと `#if DEBUG` の中にある `SMBSessionExecutorTests` は、`#if` の深さの規則で、基底の名前を足してもクラスの検査の外に残る
2. 「テストクラスとは何か」の判定を 1 か所にする。候補:
   - (a) 合計の比較をやめ、ソースの `Class.method` の一覧と `--list-tests` の一覧をメソッドの単位で突き合わせる。`#if` は条件ごとに扱いを決める (`#else` の枝を今は一律に外している点も同時に決める)。
     「CI は debug の build だから `DEBUG` の中を数える」と決め打つと、job の build の構成が変わったときに誤って落ちる
   - (b) macOS の `--list-tests` (ObjC の runtime から全クラスを返す) と Linux の一覧の差を取る。awk で継承と `#if` を再現しなくて済む。platform の条件で片方にしか無いテストは、除く一覧を明示する。
     両方の OS の一覧の形が揃うかは未実測で、実装の前に 1 回確かめる
   - (c) lint の `no_direct_xctestcase_subclass` と同じ出典 (基底の名前と除くファイル) を読む。2 か所が食い違ったら落ちる検査で縛る形でもよい

どの案でも、直した後に「一覧からクラスを 1 つ消した入力」「メソッドを 1 つ消した入力」でスクリプトが落ちることを確かめる (`LIST_FILE` を差し替えて回せるようにする)。

## テスト

- スクリプトに対する回帰テスト (`bin/ci/test-e2e-launchers` と同じ形の shell のテスト): クラスが欠けた一覧・メソッドが欠けた一覧・基底が `SMBeeTestCase` のクラスだけの木、で落ちること
- 今は `swift test --list-tests` を中で呼ぶので、一覧を外から渡せる口が要る

production は変えないので smoke は要らない。

## 関連ファイル

- `scripts/check-test-discovery.sh`
- `.swiftlint.yml` (`no_direct_xctestcase_subclass`)
- `Tests/SMBeeTests/SMBeeTestCase.swift`
- `.github/workflows/test.yml`
- [183](183-test-operation-deadline-e2e-class-never-runs.md) (対応方針 3 が同じ job に「E2E のクラスと runner の filter の突き合わせ」を足す。一覧を読む部分を共有できる)

## 進捗

- [ ] 修正の深さを決める (ユーザー判断)
- [ ] クラスの検査が全部のテストクラスを見る
- [ ] メソッドの単位の突き合わせ (案 2 を採るとき)
- [ ] 欠けた一覧で落ちる回帰テスト
