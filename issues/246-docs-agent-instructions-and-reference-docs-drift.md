# 246 (docs): AGENTS.md と CLAUDE.md の手順のずれと、文書の中の解決できない参照

起票日: 2026-12-05

## 概要

文書と実装・文書どうしの食い違いを 4 件まとめる。どれもコードの動作は変えない。

1. エージェント向けの手順が `AGENTS.md` (Codex が読む) と `CLAUDE.md` (Claude が読む) に別々に書かれ、中身がずれている。
2. DocC の `TransportRequirements.md` に、解決できない symbol のリンクが 2 つある。
3. 自前の transport を書く人向けの契約に、SIGPIPE を出さないという要件が無い。
4. `docs/coverage.md` が、存在しない `SMBSession.sendCancel` を挙げている。

general の監査 (2026-12-05。forge Minimum+。読んだ木は master の 2a677cb) の発見。1 は 2 体、2 は 3 体が挙げた。

## 詳細

### 1. AGENTS.md と CLAUDE.md

- `CLAUDE.md` は「push後のCI確認（Codex/Claude共通・必須）」と書くが、Codex が読むのは `AGENTS.md` (19 行) で、`CLAUDE.md` (127 行) の中身は届かない。
- `AGENTS.md` に無いもの: production の wire を変えたら smoke を回すという条件 (`CLAUDE.md` が「最重要」と書く節。`AGENTS.md` は `make smoke` が何を確かめるかだけを書く)、連続して push するなら verify は最後の tip に 1 回だけ (`grep -c 'cancel-in-progress\|last tip' AGENTS.md` が 0)、wire の変更は commit してから smoke、issue は `issues/*.md`、Docker は使わない、`make lint-analyze` を回す条件 (lint の語が 0 件)。
- `CLAUDE.md` から届かないもの: gate のしきい値を緩めないことと、性能に関わる作業の報告の要件 (run の URL・20 ペアの中央値の比較) を作業の完了の条件にすること。`AGENTS.md` にだけある。統計の中身 (95% CI・再計算) は `CLAUDE.md` が正本としてリンクする `docs/agent-performance-verification.md` にあるので、届いている。
- 発火条件: 片方のエージェントが、もう片方の文書にだけある手順を踏まない。例: Codex が中間の commit に verify を回し、後続の push に run を取り消される。
- [238](238-chore-no-local-entry-for-ci-strict-swiftlint.md) は lint の入口についてだけ、この 2 つのファイルに触れている。

### 2. DocC の解決できないリンク

- `Sources/SMBee/SMBee.docc/TransportRequirements.md` の ` ``SMBSession`` `: `SMBSession` は internal の actor (`Sources/SMBee/SMBClient.swift`) で、公開の symbol ではない。
- 同じファイルの ` ``SMBTransport/send(segments:)`` `: `SMBTransport` の要件は `send(_ bytes: [UInt8])` と `send(_ segments: [[UInt8]])` で、`segments` という引数ラベルは無い。
- docc を回していないので、警告が実際に出るかは未確認。CI に DocC を build する検査は無い。

### 3. SIGPIPE の要件

- `POSIXSocketTransport` は、相手が閉じた socket への書き込みで SIGPIPE を出さないようにしている (Darwin は `disableSIGPIPEIfNeeded`、Linux は send の `MSG_NOSIGNAL`)。
- `TransportRequirements.md` に SIGPIPE の語は無い (`grep -n 'SIGPIPE\|NOSIGNAL'` が 0 件)。socket を自分で扱う transport を書いた利用者は、相手の切断で process ごと落ちうる。

### 4. docs/coverage.md

- cancel の行が `SMBSession.sendCancel` を挙げる。`func sendCancel` は Sources に無く、あるのは private の `sendCancelWithoutGate` (`Sources/SMBee/SMBClient.swift`)。
- `docs/coverage.md` は別の行でも internal の `SMBSession` を実装の場所として挙げている。この表は実装の場所の一覧なので internal の名前が出ること自体は誤りでない。直すのは存在しない名前だけ。

## 対応方針

1. 手順の正本を 1 つにする。片方に寄せて、もう片方からは読み込む (`CLAUDE.md` から `@AGENTS.md` で読む形など) か、共通の手順を別のファイルに出して両方から指す。どちらに寄せるかはユーザー判断。寄せられないなら、共通の節の食い違いを落とす検査を置く。
2. ` ``SMBSession`` ` は地の文にする。`send` は overload を区別できる形のリンクに直す。直した後に docc を 1 回回して、警告が消えたことを確かめる (`xcodebuild docbuild` など。依存に swift-docc-plugin を足す案は [247](247-chore-general-audit-low-findings-and-rejections.md) の記録 5 で外した)。
3. `TransportRequirements.md` の send の節に 1 行足す: 相手が閉じた接続への書き込みで SIGPIPE を出さず、失敗は throw で返す。
4. `docs/coverage.md` の行を、`SMB2Cancel` と署名つきの cancel の経路の記述に直す (private の名前は書かない)。

## 関連ファイル

- `AGENTS.md`、`CLAUDE.md`、`docs/agent-performance-verification.md`
- `Sources/SMBee/SMBee.docc/TransportRequirements.md`、`Sources/SMBee/SMBTransport.swift`
- `docs/coverage.md`

## 進捗

- [ ] 手順の正本をどちらに寄せるか決める (ユーザー判断)
- [ ] 2〜4 を直す
