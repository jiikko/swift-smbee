# 149 bug: smbReplaceItem の Linux の枝で backup の名前が固定の文字列になっている

起票日: 2026-12-05
関連: [151](151-chore-leaky-abstraction-audit-low-findings-and-rejections.md)

## 概要

`Sources/SMBee/SMBLocalTransferHelpers.swift` の `smbReplaceItem` は、Darwin 以外 (`#else`) で「置き換え先を backup へ move → 新しいものを move → backup を消す」を行う。
backup の名前は `".(destination.lastPathComponent).smbee-backup-(UUID().uuidString)"` で、補間のバックスラッシュが抜けている。
どのファイルを置き換えても、backup の名前は同じ dir の中で同じ 1 つの文字列 (括弧と `UUID().uuidString` の字がそのまま入った名前) になる。

2026-12-05 の leaky-abstraction 監査 (forge Minimum+) の中で 2 体が見つけ、反証の担当 2 体が該当行を確かめた (監査のタイプの外の発見)。main も該当行を読んで確かめた。

## 詳細

呼び出し元は 3 か所 (`grep -rn smbReplaceItem Sources`): `SMBClientAPI.swift` の 2 か所 (ファイルの download の仕上げ・dir の download の staging の入れ替え) と `SMBClientSession.swift` の 1 か所。

### 発火条件 (Linux だけ。Darwin は `replaceItemAt` を使う)

1. **同じ dir への並行の置き換え**: 同じ dir の別々のファイルへ 2 本の download が同時に仕上げに入ると、2 本目の `moveItem(at: destination, to: backup)` が、1 本目の backup が在るために失敗する (名前に元のファイル名が入っていないので、別のファイルでも重なる)
2. **残った backup**: 置き換えの途中でプロセスが落ちる、または失敗の後の戻し (`try? moveItem(at: backup, to: destination)`) も失敗すると、backup が残る。以後、その dir で既にあるファイルを上書きする download は、backup の move で毎回失敗する。残った backup は元のファイルの中身を持つが、名前から元のファイルが分からない

3. **成功の後の削除の失敗**: `try? fileManager.removeItem(at: backup)` が失敗すると、何も知らせずに backup が残る (2 と同じ状態になる)

1 と 2 の失敗はエラーとして投げられる。ただしエラーは `moveItem` の「既に在る」で、原因 (backup の名前) にたどり着きにくい。3 で backup が残ること自体は silent。
swift-corelibs-foundation の `moveItem` が、既に在る宛先で失敗するか上書きするかは未確認 (上書きするなら、1 と 2 は「失敗」ではなく「前の backup を知らせずに上書きする」に変わる)。修正の段で container で 1 回測る。

### テスト

`Tests/` に `smbReplaceItem`・`smbee-backup` の語は 0 件 (grep)。macOS の `make test` はこの枝を compile しない。Linux の unit は CI で走る (test.yml の linux-build-test・linux-asan) が、既にあるファイルの上書きを用意する unit (`SMBOperationDeadlineTests` の `assertOneShotInstallCancellation(overwriteExistingDestination: true)`) は `smbReplaceItem` の前で cancel する。置き換えを 1 本ずつ行う限り backup は作られて消えるので、この枝を通っても赤くならない (反証レビューの読み)。

## 対応方針

1. 2 つの `(` の前にバックスラッシュを戻す
2. Linux で走る unit を足す: 同じ dir の 2 つのファイルを続けて・並行に置き換えて成功すること、置き換えの後に `smbee-backup` を含む名前が dir に残らないこと。修正を外すと赤になることを確かめる (container の swift:6.2)
3. 同じ形の誤り (補間のつもりの `(…)` が文字列に入っている) を `Sources/` と `Tests/` で grep する。lint の custom rule で止められるかを検討する。反証レビューが試した形 (文字列の中の `(a.b)` を拾う正規表現) は `Sources` と `Tests` で 16 件当たり、15 件が誤検出だった (文字列の境界をまたぐ。ドットの無い `"(name)"` は拾えない)。正規表現 1 本では止められないので、SwiftSyntax で文字列リテラルの中だけを見る形か、見送りかを決める

wire は変わらないので smoke は要らない。

## 進捗

- [ ] 修正と Linux の unit
- [ ] 同じ形の grep と lint の検討
