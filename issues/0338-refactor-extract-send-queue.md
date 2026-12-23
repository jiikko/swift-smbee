# 0338 (refactor): 送信待ちの列を型に出す (0326 の候補 9)

起票日: 2026-12-23

> 順番: [121](121-refactor-smbsession-state-collaborators.md) の候補 3 の S7 で、送信の経路が 1 本になった後。[0326](0326-refactor-extract-domains-from-large-types.md) の「子 issue」に、全体の順を書いた。

## 概要

送信待ちの列 (`queuedPostAuthRequests`・`queuedControlSends`) を、`SMBSession` から型に出す。出す型はまだ決めていない。
出すのは列だけ。列から取り出して送る処理 (`runSenderLoop`) は、途中に await があるので actor に残す。
親は [0326](0326-refactor-extract-domains-from-large-types.md)。型の大きさの計測・候補を選んだ理由・共通の進め方と受け入れ条件は、親に書いてある。

- READ / WRITE の経路: 要求ごと
- 危険: 中

## 121 の候補 3 が先に要る理由

送信の経路が 2 本あり (`usesSenderLoop` の分岐)、列の要素が要求の記録を指す。tree を隔離する処理は、列をたどる途中で要求を失敗させ、その処理が同じ列から要求を外しに戻る。

## 未確認

- sender loop を抜けた後の列に転送の要素が残りうるか

## 同じ commit で直す検査

関数を移すと、落ちるか、何も見ないまま通るようになる検査がある。扱い方は [0326](0326-refactor-extract-domains-from-large-types.md) の「進め方」に書いた。

| 検査 | 読んでいるもの |
|---|---|
| `testSourceShapeTreeAdapterAndUnsentReceiptShareTheCanonicalTransition`・`testSourceShapeSenderHotPathHasNoNestedTasksOrGlobalExecutorHops` | `queuedPostAuthRequests` から外す式。`enqueuePostAuthRequest`・`runSenderLoop`・`sendQueuedControl` の本文 |

## 受け入れ条件

[0326](0326-refactor-extract-domains-from-large-types.md) の「受け入れ条件」にある共通の 3 つを当てる。この候補だけの条件は、出す型を決めるときに書く。
