# 255 (test): `#if DEBUG` の中だけにある名前を DEBUG の外から参照する所を push の前に見つける

起票日: 2026-12-06

## 概要

テストが `#if DEBUG` の中にしか無い production の関数を guard 無しで呼ぶと、push の後に Performance の Release のテストの build だけが落ちる。push の前に字句で見つける検査を足すかを決める (本文はレビューの後に入れる)。
