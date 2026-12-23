# 0334 (refactor): tree が要求を受けるかの判定を `SMBResourceRetirementLedger` へ移す (0326 の候補 5)

起票日: 2026-12-23

## 概要

後片付けを始めた tree に新しい要求を出さないための判定を、その状態を持つ型のメソッドにする。
親は [0326](0326-refactor-extract-domains-from-large-types.md)。本文は 0326 から移す。
