# 0342 (perf): 大きな書き込みと重なると、先頭の読み取りが 20〜43 ms 遅れる

起票日: 2026-12-24

> **保留**: 次のどちらかが起きたら再開する。
>
> - LAN の NAS を相手に計測できるようになる
> - obaket で、書き込みの間の読み取りの遅さが問題になる

出典: [068](../done/068-perf-credit-fifo-head-of-line-blocking.md) の「追記 (2026-12-24)」。068 は、対応するかを決めずに終わっていた。

## 概要

64 KiB の先頭の読み取り (CREATE・READ・CLOSE の 3 往復) を 32 MiB の WRITE と重ねると、release build の p50 は次のように延びる。
client と Samba は、同じ Mac の別々の container で動かした。

| 条件 | 単独 | WRITE と重ねる | 差 |
|---|---:|---:|---:|
| smb302-encrypted-required | 1.48 ms | 44.18 ms | +42.7 ms |
| smb311-signing-required | 1.25 ms | 21.01 ms | +19.8 ms |

068 の結論 3 は、+16.7 ms 以上なら優先度の付け方を検討するとしていた。

## 今は直さない理由

- 遅れの約 3 分の 2 は、要求を送ってから応答が来るまでの間にある。client と Samba が 1 台の Mac の CPU を分け合った値で、別の機械の NAS でも同じだけ延びるかは測っていない
- 実害の報告は無い。068 は、実害が出たら測り直して決めるとしている
- どの直し方にも失うものがあり、手元の値だけでは選べない

考えられる直し方は次のとおり。

- 読み取りがある間は、WRITE の同時に出す数を減らす。[102](../done/102-task-architecture-review-2026-10-01.md) の M3 で WRITE を最大 4 本にして得た速さを、その間は失う
- WRITE の 1 回を credit の窓に合わせて小さく分ける。または、使う側で session を分ける。どちらも 068 が挙げた案
- 先頭の読み取りの 3 往復を 1 往復にまとめる ([067](../067-perf-partial-read-api-for-thumbnails.md) の B)。遅れる往復の数が減る

この判断は、ユーザーの委任 (2026-12-24「決めて欲しいことは、 fableに相談の上それを決定していいよ」) により、Fable に相談して決めた。

## 再開したら最初にすること

`SMBEE_E2E_STRESS=1` を渡して、`SMBeeWireStressE2ETests.testCreditFIFOHeadOfLineBlockingMeasurement` を NAS に向けて回す。渡さないと、テストは skip されて成功に見える。
重ねる条件と印字の読み方は 068 の追記にある。

- 差が +16.7 ms に届かなければ、値を書いて done へ移す
- 届いたら、上の直し方を比べて選ぶ

## 進捗

- [ ] `todo2.md` の「WRITE 競合時の prefix read 遅延」の行を、この issue を指すように直す。`issues/` の外を変えると CI が全部回るので、次にコードを変える push で一緒に行う
