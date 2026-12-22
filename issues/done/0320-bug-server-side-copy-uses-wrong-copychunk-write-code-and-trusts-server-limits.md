# 0320 (bug): サーバ側コピーの FSCTL の値が誤っていて一度も使われず、サーバの返す上限も抑えていない

起票日: 2026-12-22

監査の記録: [0318](0318-design-audit-smbee-sources-tests-2026-12-22.md) の A43 (broken-code、medium) と B21 (security S5、medium)

## 概要

- **A43**: `SMB2Ioctl.fsctlSrvCopychunkWrite` が `0x001440F4` で、仕様の値 `0x001480F2` (MS-SMB2 2.2.31) と違った (f502d96 から)。サーバ側のコピーは一度も成立していなかった。
  NOT_SUPPORTED などで断るサーバでは、READ / WRITE の代替に落ちてコピーは成功し、警告も出ないので気づけない。ほかの status で断るサーバでは `copy` が失敗した。Samba 4.19 が返した status は未確認。
  [259](259-chore-client-side-copy-fallback-path-unverified.md) が「Samba 4.19 が COPYCHUNK_WRITE を断る」と読んだ実測は、誤った値を送った結果
- **B21**: サーバが INVALID_PARAMETER と一緒に返す上限 (chunk の数・大きさ・合計) をそのまま使っていた。`(0xFFFFFFFF, 1, 0xFFFFFFFF)` のような応答で、
  1 byte ずつの chunk の配列をメモリが尽きるまで確保する。[178](178-bug-server-side-copy-retries-chunk-limits-without-progress-check.md) に記録だけが在った

## 対応 (2026-12-22)

- 値を直し、client が送る FSCTL 10 個と、テストが production の定数を自分自身と比べていたほかの wire の値を、仕様の数値で固定した (`SMBIoctlCodecTests.testFsctlCodesMatchTheSpecification`・`testWireConstantsMatchTheSpecification`)
- サーバの返す上限は、自分の上限を下げる方向にだけ使う
- 値を直すと、本物の COPYCHUNK_WRITE を断るサーバで、代替のおかげで成功していたコピーが失敗に変わる (opus の反証レビューの指摘)。次のときは READ / WRITE で先頭からコピーし直し、警告 `server_side_copy_refused` を出す
  - `SMBError` の `notFound`・`accessDenied`・`sharingViolation`・`lockConflict`・`endOfFile` になる status と、`unsupported` のうち、quota・接続の喪失・認証・share 名の誤りに当たらないもの (`SMBServerSideCopyFallback.mayGetPast`)
  - 使える上限が付いていない INVALID_PARAMETER (空・途中で切れた・0)、進めない上限 (178 はここで error にしていた。見送りの理由「途中からの再開の意味を決めていない」は、代替が 0 から書き直すので当たらない)
  - 途中で切れた成功の応答、コピーした後の大きさが元と違うとき
  - 書いた量が 0、または頼んだ量より多い応答。多い応答をそのまま信じると、書かれていない範囲ができたまま大きさの照合を通る
- 警告を出してやり直した後は、コピー先の大きさをもう一度確かめる。WRITE は余った末尾を切らないので、長いままなら error にする
- 警告は session ごとに 1 回。再帰のコピーで断り続けるサーバに、ファイルの数だけ警告を出さないため
- 空き容量や quota の不足・session や share の喪失・認証・取り消し・時間切れと、上に挙げていない status では、コピーし直さずその error を投げる
- 何もコピーしないうちに NOT_SUPPORTED か INVALID_DEVICE_REQUEST で断られたときは「サーバ側コピーが無い」なので、警告を出さずに READ / WRITE でコピーする。一部をコピーした後なら警告を出す
- 178 の `testSessionCopyFileStopsWhenCopyChunkLimitsDoNotLetItProgress` (error で止める) は、`testSessionCopyFileStartsAgainWithReadAndWriteWhenTheServerStopsCopying` (やり直す) に置き換えた
- 1 回の要求は 16 MiB でなく 4 MiB までにした。サーバは全部をコピーし終えるまで答えないので、大きいほど `requestTimeout`・`timeout` に掛かりやすく、取り消しの後始末も待たされる。4 MiB は遅いサーバの実測から決めた値ではない

## 検証

- unit 全体 (Linux の container): 1457 本 (skip 66)、失敗 0。`make lint` rc=0
- 実装をわざと壊した 12 本が、すべて `SMBSessionCopyTests` の狙ったテストで赤 (1 本ずつ): 書いた量の上限・やり直す status・session の喪失・quota・0 の上限・chunk の大きさの上限・合計の上限・上限を下げる回数・代替の後の大きさ・サーバ側コピーの後の大きさ・警告の 1 回だけ・途中の NOT_SUPPORTED
- 実サーバ (container の Samba): `SMBeeE2ETests.testCopyRunsOnTheServer` (`smb302-encrypted-required` だけで走る) が、17 MiB と 5 byte のコピーの間に送った量と受けた量がどちらも 1 MiB 未満で、読み戻した中身が元と同じことを見る。`bin/linux-test e2e` の `smb302-encrypted-required` と `smb311-signing-required` が rc=0
- macOS の release ビルドが rc=0
- CI (3fc0e7c) の [Test](https://github.com/jiikko/swift-smbee/actions/runs/51112673884) と [E2E](https://github.com/jiikko/swift-smbee/actions/runs/51112673617) が成功
- `make smoke` はこの Mac で動かないので、macOS の暗号の経路は実サーバに当てていない

## 残り

- 代替の経路を実サーバで通す E2E は無くなった (そこへ落ちる手元のサーバが無い)。unit だけで確かめている
- 上限 (1, 1, 1) を返して 1 byte ずつ成功させるサーバでは、1 byte ごとに 1 往復する。仕様に沿うサーバでは起きないので受け入れる。再提起するなら、小さい上限を返す実サーバの名前と値を添える
- macOS SMBX・Windows・NAS での実経路は未確認 (todo2.md)
- 速さの前後の比較は未実測。Performance の計測は `copy` を含まず、手元の container は往復の遅延が小さい。測る機会: 往復の遅延がある回線で大きいファイルをコピーするとき
