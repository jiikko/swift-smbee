# 194 bug: smbcli mput -r のローカルの走査が、読めない directory を何も出さずに飛ばして成功にする

起票日: 2026-12-05
関連: [141](141-design-local-recursive-walk-differs-between-put-and-mput.md), [195](195-chore-error-handling-audit-low-findings-and-rejections.md)

## 概要

`localRecursiveBatchGlobEntries` (`Sources/smbcli/BatchCommands.swift`) は `FileManager.enumerator(at:includingPropertiesForKeys:options:)` を errorHandler なしで呼ぶ。
enumerator は読めない directory (権限が無い・途中で消えた) に当たると、その下を飛ばして続ける。関数は見つかったファイルだけを返し、`mput -r` は成功で終わる。
enumerator が作れなかったとき (`nil`) も `[]` を返す。

同じ関数の symbolic link の判定は `(try? …isSymbolicLink) == true` で、属性が読めないと「link ではない」として先へ進む (直前の `isRegularFile` の読み取りは `try` で投げるので、実害は小さい)。

## 発火条件

- `smbcli mput -r` で、送る木の中に読めない directory がある。その下のファイルは送られず、エラーも警告も出ず、終了コードは 0。利用者は全部送れたと読む
- 走査の root が読めないとき、0 件になり、`mput` は stderr に `Warning: no files matched <pattern>` を出して終了コード 0 で終わる (理由を取り違える文言)
- Linux の swift-corelibs-foundation の enumerator が Darwin と同じように飛ばすかは未確認。実行では再現していない

## 対応方針

- errorHandler で失敗を集め、error にする。読めない directory を飛ばして続ける動きを残すなら、理由と path を stderr に出し、終了コードを部分的な失敗のものにする。
  `mput` に `--continue-on-error` は無い (option は exclude / dry-run / json / no-overwrite / recursive / progress) ので、続ける動きを選べるようにするには flag を足すことになる
- symbolic link の判定は、読めなければ除く
- 141 (put と mput のローカルの走査を 1 つにする) を先に行うなら、まとめた関数に入れる

## テスト

- 権限を落とした directory に頼るテストは、root で走る環境 (CI の Linux の container) では権限が掛からず、何も確かめずに通る。走査の関数に列挙の差し込み口を置き、失敗を注入して確かめる
- errorHandler を外す変異で赤。CLI だけの変更なので `make test`

## 進捗

- [ ] 141 と順を決める
