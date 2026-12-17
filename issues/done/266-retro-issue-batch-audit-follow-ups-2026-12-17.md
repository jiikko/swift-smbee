# 266 (retro): 監査の後始末の issue 17 本をまとめて処理したセッションの振り返り

起票日: 2026-12-17

対象: 260〜264・256・259・220・229・231・233・237・241 と、途中で足された 132・129・125・121。

## 踏んだところ

1. **protocol の extension が持つ実装を、型の側の同名のメソッドで気づかないうちに上書きした**。setacl に `validate()` を足したら、`SMBCLIURLCommand` の extension の `validate()` (URL の検査) が呼ばれなくなった。protocol の doc に「自分で書くなら `validateSMBURLs` を呼ぶ」とあったが読まずに書き、Linux の全体の run で初めて赤になった
   - 一般形: extension に実装を持つ protocol に準拠する型へ同名のメソッドを足すときは、足す前に extension の実装が担っていた仕事を読む
   - 切り出し先: `survey-receiver-guards-before-passing-new-values.md` の「protocol に extension の実装つきで要件を足すとき」の節に、逆向き (準拠する側で上書きするとき) を 1 行足す案。機械で止められるか: 文 (この repo では `SMBCLIURLValidationTests` が全サブコマンドを回すので、テストは既にある)
2. **1 つのファイルに独立した 2 つの変更を入れてから commit を分けることになった** (262 と 263 の `SMBClientSession.swift`、229 と 264 の `SMBCLI.swift`)。片方の hunk を一時的に戻して commit する手間が 2 回かかった。規範 (`commit-with-pathspec.md`) は既にある。却下: 規範どおりにやれば起きず、新しい提案は無い
3. **container の中の SwiftPM が SwiftLint の artifact (75 MB) の download で止まった** (ネットワークが遅い日に 10 分以上 1197 byte)。ホストの `~/Library/Caches/org.swift.swiftpm/artifacts/` と同じ名前のファイルを container の `~/.cache/org.swift.swiftpm/artifacts` に mount すると取りに行かなくなった
   - 一般形: 使い捨ての container で build を繰り返すときは、依存の cache を mount する
   - 切り出し先: この repo の Linux の unit を container で回す道具 (今は手で `container run` を組んでいる) を 1 本にし、cache の mount を入れる (新規 issue の案)。機械で止められるか: 道具
4. **ホストで build した smbcli と Python は Apple container の IP へ届かなかった** (EHOSTUNREACH。`nc` は届く。macOS のローカルネットワークの許可と見ているが未確認)。client を Linux の container の中で動かして解決した。局所的な事情なので提案はしない
5. **Linux の container で通ったテストが、macOS の CI でテストの build から落ちた** (`DispatchSemaphore.wait` は Darwin では async の関数から使えない)。この Mac は XCTest が無く、テストの target を build できない。CI の 1 周 (約 40 分) を失った
   - 一般形: テストを build できない platform があるなら、新しく使う API が platform で違うかを、小さなファイルで型検査してから push する (`xcrun swiftc -typecheck` で数秒)
   - 切り出し先: memory (`linux-container-tests-miss-darwin-sendable`) に追記した。機械で止められるか: 文 (async の文脈かは正規表現で決められない)

## 残課題

- [x] 1 の rule への追記: ユーザー指示 (2026-12-17「retro の 1 は rule に追記」)。dotfiles の `survey-receiver-guards-before-passing-new-values.md` の発動点と、その checklist の「extension の実装つきの要件」に逆向き (conformer の側で同名のメソッドを書く) を足した (dotfiles の commit「rules: protocol の extension の実装と同名のメソッドを conformer に書くときの規範を足す」)
- [x] 3 の道具の issue 化: ユーザー指示 (2026-12-17「3 は issue にして」)。[270](270-test-linux-container-test-runner-with-cache-mounts.md) に起こした
- 2026-12-17: 3 から切り出した 270 で解消 (`bin/linux-test`)
