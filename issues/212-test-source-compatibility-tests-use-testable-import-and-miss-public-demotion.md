# 212 (test): SMBeeSourceCompatibilityTests が @testable import で、公開 API から public を外しても落ちない

起票日: 2026-12-05

## 概要

`Tests/SMBeeTests/SMBeeSourceCompatibilityTests.swift` は、古い形の公開 overload (credential provider を取るもの) が今も呼べることを、コンパイルが通ることで確かめるテスト。
ところがこのファイルは `@testable import SMBee` で読み込むので、internal の宣言も見える。古い overload の 1 つから `public` を外しても、このテストはコンパイルが通り、緑のままになる。

見えなくなるのは access level を下げる退行だけ。このテストが入ったときの本来の対象 (nonescaping の overload を消す・`@escaping` にする、overload の選ばれ方を壊す。`docs/api-stability.md` の「Existing nonescaping `SMBCredentialProvider` forwarding calls are compile-tested」) は、`@testable` のままでも赤になる (反証レビューの指摘)。

test-cleanup 監査 (2026-12-05。forge Minimum+) の発見。3 体が一致した (重さは medium と low に割れ、高い方を採った)。**変異 (public を外す) は当てていない** (この監査は build・test を回していない)。テストは消さずに直す。

## 詳細

### 該当箇所

- `Tests/SMBeeTests/SMBeeSourceCompatibilityTests.swift`: 2 行目が `@testable import SMBee`。`testLegacyCredentialProviderOverloadsAcceptNonescapingForwarding` が古い overload への転送の関数を参照する
- 8 つの転送の関数が呼ぶ `SMBee.read`・`downloadDirectory`・`upload` 3 種・`uploadDirectory`・`copyDirectory`・`delete` の nonescaping の overload は全部 `public static` で、このファイルは internal の宣言を参照していない (反証レビューが 1 つずつ読んだ報告)
- `Tests/SMBeeTests` の 88 ファイルのうち、`@testable` を含まないのは 4 つ: `SMBeePublicAPITests.swift`・`SMBeeDocumentationExamplesTests.swift` (どちらも `import SMBee`)、`SMBeeTestCase.swift`、`SMBTestTimeoutHelperTests.swift`
- CI と Makefile・bin に、公開 API の破壊を見る検査 (`swift package diagnose-api-breaking-changes`) は無い (`.github`・`Makefile`・`bin` を `api-breaking`・`diagnose-api` で grep して 0 件)

### このテストが名指しする退行と、今それを捕まえるか

- 退行: 古い overload の 1 つから `public` を外す (または internal の別の overload にだけ解決されるようにする)。利用者のコードはコンパイルできなくなる
- 今: 捕まえない見込み。`@testable` で internal が見えるので、テストの target はコンパイルが通る。`SMBeePublicAPITests` (エラーの型と URL の parser だけ) と `SMBeeDocumentationExamplesTests` (`SMBClient` の @escaping の provider と `SMBee.connect`・`upload(credential:)` だけ) は古い overload を呼んでいないので、ほかに捕まえるテストも無い (反証レビューが読んだ)
- `import SMBee` に替えると赤になる理屈: @escaping の側の overload は `operationTimeout:` が必須で、nonescaping の引数も渡せないので、古い overload が見えなくなると解決先が無い

## 対応方針

1. `@testable import SMBee` を `import SMBee` に替える。替えた後に、古い overload の 1 つから `public` を外す変異を当て、テストの target の build が落ちることを見てから commit する。`@testable` を外すとコンパイルが通らなくなる参照 (internal の helper など) が無いことも、この build で確かめる
2. 同じ形を次に足すテストで繰り返さないための構造 (監査で割れた。**ユーザー判断**):

| 案 | 何が起きるか | 今から失われるもの・懸念 |
|---|---|---|
| a. 1 のファイルだけ直す | 変更は 1 行 | 公開の契約を見るテストを次に書く人が `@testable` で書いても、何も止めない |
| b. ファイル名が `*PublicAPI*`・`*SourceCompatibility*`・`*DocumentationExamples*` のテストで `@testable` を禁じる lint (SwiftLint の custom rule) を足す | 3 ファイルは守られる | 名前の規約に乗らないファイルは対象外 |
| c. 公開の契約のテストを、`@testable` を使わない別の test target に分ける | target の単位で守られる | Package.swift のほかに、`scripts/check-test-discovery.sh` (`TEST_ROOT=Tests/SMBeeTests` と、`SMBeeTests` の接頭辞だけを数える grep) と `.swiftlint.yml` の `no_direct_xctestcase_subclass` の除外のパスを直す。SPM は target をまたいで source を共有できないので、`SMBeeTestCase` を置く helper の target も要る (反証レビューの指摘。`--skip SMBeeE2ETests` は直さなくてよい) |
| d. CI に `swift package diagnose-api-breaking-changes` を足す | 公開 API の破壊を全体で見る | 基準にする tag の運用が要る。意図した破壊のたびに基準を更新する |

   推奨は a + b (変更が小さく、今ある 3 ファイルを守る)。c・d は公開 API を安定させる段階で検討する

## 関連

- `docs/api-stability.md`: 公開 API の互換の方針
- [214-chore-test-cleanup-audit-kept-tests-and-rejections.md](214-chore-test-cleanup-audit-kept-tests-and-rejections.md): `SMBeeDocumentationExamplesTests` の例が docs と照合されていない件の記録

## 反証レビュー (2026-12-05、opus の read-only サブエージェント 1 体)

崩せなかった主張: 転送先が全部 public であること、access を下げても `@testable` なら緑で `import SMBee` なら赤になる理屈、88 ファイルと 4 ファイルの数、API の破壊を見る検査と `@testable` を対象にする lint が無いこと。直した記述: このテストが見えなくする退行の範囲 (access level だけ)、ほかのテストが古い overload を呼んでいないこと (未確認の決着)、案 c で直す場所。

## 進捗

- [ ] `import SMBee` に替え、public を外す変異で赤を見る
- [ ] 構造の案の決定 (ユーザー判断)
