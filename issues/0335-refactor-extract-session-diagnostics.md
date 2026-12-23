# 0335 (refactor): 診断の 3 つの値を `SMBSessionDiagnostics` にまとめる (0326 の候補 6)

起票日: 2026-12-23

> 順番: 121 の候補 3 の S1 の次。ほかの候補を待たない。[0326](0326-refactor-extract-domains-from-large-types.md) の「子 issue」に、全体の順を書いた。

## 概要

log と warning に使う `diagnosticSessionId`・`debugLogger`・`warningHandler` を、1 つの型にまとめる。
親は [0326](0326-refactor-extract-domains-from-large-types.md)。型の大きさの計測・候補を選んだ理由・共通の進め方と受け入れ条件は、親に書いてある。

単独で行うと得るものが小さいので、log か warning の出し方を次に変えるときまで待つとしていた。2026-12-24 のユーザー指示を受けて、待たずに行う。

## 案

いまの形: `diagnosticSessionId`・`debugLogger`・`warningHandler` の 3 つを、`init` と `warn` が組で `emitWarning` に渡す。`diagnosticSessionId` は log の行が、`warningHandler` は `noteUploadCleanup` が、単独でも読む。

出すと、stored が 3 つから 1 つになる。得るものは小さい。

- 出すもの: 3 つを持つ値の型と、`warn`・`emitWarning`・`debugLine`。`warn` は `SMBClientSession` から同期で呼ばれるので、actor は `nonisolated let` で持つ
- `debugDump` は `security` に暗号の鍵があるかも読むので、引数で渡す
- 動かさないもの: 利用者の callback を呼ぶ関数。136 が callback の契約を変えるときに契約の側へ移すと決めている
- 保つこと: `[wire]` で始まる性能の log と、warning の書式。195 は、`emitWarning` を次に変えるときか、利用者の error の文が warning に出て困るという報告が来たときに、`error=` に載せるものを絞ると決めている (`diagnosticError` の直前のコメント)。書式を変えない抽出は、この条件に当たらないと読んだ
- `[wire] <event> session=…` の行を手で組む所が、`SMBClient.swift` に 16 か所、`SMB2CreditWindow.swift` に 3 か所ある。候補 10 ([0339](done/0339-refactor-move-smb-commands-to-their-own-file.md)) で足した `wirePerfLine` (この形の行を書く関数) に寄せるかは、この候補で決める。
  `wirePerfLine` は `SMBSession` のメソッドなので、`SMB2CreditWindow.swift` からはそのまま呼べない
- 書式のテストだけが目的なら、`emitWarning` を internal にすれば足りる
- 危険: 低。ただし `debugDump` は READ / WRITE の chunk ごとと受信の frame ごとに呼ばれ、log が無効でも判定が走る。前に `52729c0` が、packet ごとに環境変数を読む logger で read が 4 割遅くなったのを直している

## 受け入れ条件

[0326](0326-refactor-extract-domains-from-large-types.md) の「受け入れ条件」にある共通の 3 つと、次の条件を当てる。

- [ ] 3 つの値を組で渡す呼び出しが無い
