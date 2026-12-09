# 230 (security): swift-crypto の固定が 4.5.0 で advisory の範囲に入り、上限 <5.0.0 が 5.x の修正を取り込めなくしている

起票日: 2026-12-05

## 概要

`Package.resolved` は swift-crypto を 4.5.0 に固定している。swift-crypto の repo の advisory のうち 4 件が、この 4.5.0 を範囲に含む。うち 1 件は 4.5.1 で直り、残り 3 件は 5.x でしか直らない。`Package.swift` の宣言は `from: "4.0.0"` (5.0.0 未満) なので、5.x の修正は取り込めない。
SMBee の `Sources` は、4 件が名指しする API (RSA の鍵の読み込み・X25519・Scrypt・VOPRF) をどれも使っていない。SMBee を通した実害は見つかっていない。直す理由は、古い固定のまま build と CI が走っていることと、利用する側 (obaket など) の依存の解決を 5.0.0 未満に留めること。

dependency 監査 (2026-12-05。forge Minimum+) の発見。固定が古いことは 3 体が一致した。上限の件は 2 体の報告で、重さは low〜medium に割れた。advisory は起票の前に GitHub の API で確かめた。

## 詳細

### advisory (2026-12-05 に `gh api repos/apple/swift-crypto/security-advisories` で取得。全 5 件)

| ID | 重さ | 範囲 | 直ったバージョン | 内容 | 4.5.0 は範囲か |
|---|---|---|---|---|---|
| GHSA-8q93-f6xh-4f6f | critical | 3.2.0 以上 4.5.0 以下 | 4.5.1 | RSA の公開鍵の読み込みに失敗したときの二重解放 | 範囲 |
| GHSA-rch3-xxjq-365j | critical | 5.1.1 以下 | 5.1.2 | X25519 の鍵合意が低位数の公開鍵を受け付ける | 範囲 |
| GHSA-jwv7-rv4f-rff2 | high | 3.10.0 以上 5.0.2 以下 | 5.0.3 | VOPRF が入力の長さの上限を検査しない | 範囲 |
| GHSA-c24m-vphm-p22w | medium | 4.0.0 以上 5.1.1 以下 | 5.1.2 | Scrypt が maxMemory を守らない | 範囲 |
| GHSA-9m44-rr2w-ppp7 | medium (全体の一覧では high) | 4.0.0 〜 4.3.0 | 4.3.1 | X-Wing の HPKE | 範囲外 |

GitHub の全体の advisory の一覧 (`gh api '/advisories?ecosystem=swift'`) に載っているのは最後の 1 件だけで、上の 4 件は repo の advisory にしか無い。全体の一覧を見る道具 (Dependabot alerts など) では、この 4 件は出ない見込み (未確認)。

release (同じ日に `gh api repos/apple/swift-crypto/releases`): 4.x の最後は 4.5.2 (2026-09-02)。5.x は 5.2.0 (2026-11-24) まで出ている。4.x の branch は無く、4.5.2 の release note は RSA の変更だけなので、5.x の修正の 4.x への持ち込みは無い (反証レビューが確かめた)。

4.5.0 に固定したのは 2026-07-12 の commit (「perf: accelerate AES-CMAC signing」。3.15.1 から上げた)。4.5.1 はその 4 日後に出た。

### 該当箇所

- `Package.resolved`: swift-crypto 4.5.0、swift-asn1 1.7.1 (swift-crypto が引く)
- `Package.swift` の `dependencies`: `.package(url: "https://github.com/apple/swift-crypto.git", from: "4.0.0")`
- `Sources` が使う swift-crypto の API: `SymmetricKey`・`SHA256`・`SHA512`・`HMAC<SHA256>`・`HMAC<Insecure.MD5>`・`AES.GCM`・`Insecure.MD5`・(Linux だけ) `AES.CMAC`・`AES.permute` (Linux の CCM の経路は `AES.GCM` も使う)。macOS では swift-crypto の `Crypto` は CryptoKit をそのまま公開するだけなので (`@_exported import CryptoKit`)、swift-crypto 自身の実装が動くのは Linux。`grep -rnE 'Curve25519|X25519|_RSA|RSA\.|Scrypt|VOPRF|OPRF|XWing|HPKE' Sources` は 0 件
- `Package.swift` の `SMBee` の target: `CryptoExtras` は Linux だけに条件を付けて依存する (macOS は CommonCrypto で CMAC を計算する)

### 発火条件

- SMBee の中: 無い (該当の API を呼ばない)
- 利用する側: SMBee と同じ package graph で swift-crypto を使う app は、SMBee の宣言 (5.0.0 未満) に縛られて 5.1.2 を選べない。その app が X25519・VOPRF・Scrypt を使っていれば、直ったバージョンに上げられない。obaket がそれらを使っているかは未確認
- library なので、利用する側は SMBee の `Package.resolved` を使わない。4.5.0 の固定が届くのは、この repo の build・CI・`smbcli` の build に限る

## 対応方針

1. **4.5.2 に上げる** (`Package.resolved` だけ。宣言の範囲の中)。GHSA-8q93 が閉じる
2. **宣言の上限を 6.0.0 未満に広げる** (`"4.0.0"..<"6.0.0"`)。広げる前に確かめること:
   - 5.2.0 の `Package.swift` に `platforms:` の宣言は無く、swift-tools-version は 6.2 (4.5.0 は 6.1)。SMBee は既に 6.2 なので、利用する側の条件は増えない (反証レビューが GitHub で読んだ)
   - 5.2.0 の `AES.CMAC`・`AES.permute` (`CryptoExtras`) の公開の形は 4.5.0 と同じ (同じく読み合わせ)。build と test が通るかは未実測。macOS は CommonCrypto を使うので、macOS の build では分からない。Linux の container で 5.2.0 に解決して build と test を回す
   - 下限 (4.0.0) を残すか。残すなら、4.x と 5.x の両方で build が通ることを CI のどこかで見る ([233](../233-chore-dependency-audit-low-findings-and-rejections.md) の記録 2)
3. **検証**: swift-crypto は署名 (CMAC)・暗号 (GCM・CCM) の計算に使うので、上げたら `make test`・`make lint-analyze` に加えて `bin/e2e/smoke-all` を回す。swift-crypto の経路が動くのは主に Linux なので、Linux の container の unit と E2E を必ず回す (push の後の `bin/ci/verify-agent-push` が CI の Linux の unit と E2E を待つ)。`SMBCryptoPrimitiveTests` の既知の値の検査が、上げた後も通ることを見る
4. 1 と 2 は commit を分ける (1 は固定だけ、2 は宣言の変更)

## 関連

- [231-chore-swift-dependencies-have-no-update-path.md](../231-chore-swift-dependencies-have-no-update-path.md): 古い固定に気づく経路が無い件
- [done/116-bug-smb311-crypto-negotiation-rejects-cmac-and-ccm.md](116-bug-smb311-crypto-negotiation-rejects-cmac-and-ccm.md): CMAC・CCM の経路

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

P1・P2 は無し。P3 を反映した: 一致した体の数、GHSA-9m44 の重さ、固定した日、使う API の一覧の漏れ、5.2.0 の platforms と API の形 (読み合わせで狭めた)。
崩せなかった主張: advisory の表 (5 件とも API の出力と一致)、4.x への持ち込みが無いこと、該当の API を `Sources`・`Tests` が使っていないこと (書き方を変えた grep でも 0 件)、上限が 5.0.0 未満であること、利用する側が SMBee の `Package.resolved` を使わないこと。

## 進捗

- [x] 4.5.2 に上げる (2026-12-09): `swift package update swift-crypto` で `Package.resolved` の swift-crypto だけが 4.5.0 → 4.5.2 (swift-asn1 は 1.7.1 のまま)
  - Linux の container の unit 全体: 1167 本 (skip 30)・失敗 0。`SMBCryptoPrimitiveTests` を含む
  - macOS の `swift build` rc=0 (macOS は CommonCrypto の経路なので、swift-crypto の計算は通らない)
  - E2E: この Mac では Linux の Swift から Samba の container へ繋ぐ手順が文書に無く、手元では回していない。push の後の `bin/ci/verify-agent-push` が待つ CI の Linux の E2E で確かめる
- [x] 5.x で build と test を回し、上限を広げる (2026-12-09): `Package.swift` の宣言を `"4.0.0"..<"6.0.0"` にし、`swift package update swift-crypto` で 5.2.0 に解決した
  - Linux の container の unit 全体: 1167 本 (skip 30)・失敗 0 (4.5.2 と同じ本数)。macOS の `swift build` rc=0
  - 4.5.2 でも同じ日に unit 全体と macOS の build が通った (上の項)。下限の 4.0.0 は残した: CI は固定した 5.2.0 しか build しないので、4.x で build が通るかを見続ける経路は無い ([233](../233-chore-dependency-audit-low-findings-and-rejections.md) の記録 2 で継続)
  - E2E は push の後の CI で確かめる
- [x] CI (2026-12-09): `bin/ci/verify-agent-push 29e5745` rc=0。5.2.0 に固定した木で Test・E2E・Performance・Issues がすべて success、性能の regression gate は PASS (Test run 48251920940、E2E run 48251920989)。手元で回せなかった E2E はこの run で確かめた

