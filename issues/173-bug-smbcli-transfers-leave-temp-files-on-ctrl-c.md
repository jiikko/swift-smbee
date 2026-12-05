# 173 bug: smbcli の転送コマンドが Ctrl-C で一時ファイルを残す

起票日: 2026-12-05
関連: [139](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md), [149](149-bug-linux-replace-item-backup-name-is-fixed-literal.md), [174](174-chore-resource-leaks-audit-low-findings-and-rejections.md)

## 概要

resource-leaks 監査 (2026-12-05。forge Minimum+) の発見 (2 体が挙げ、残りの 1 体が確かめた。重要度は medium 1 / low 1)。
`smbcli` で SIGINT を受けて Task を取り消すのは `watch` だけ (`makeSIGINTSource` の呼び出しは `Sources/smbcli/SMBCLI.swift` に 1 か所。main が grep で確かめた)。
`get` / `mget` などの download の途中で Ctrl-C を押すと、SIGINT の何も指定しないときの動作でプロセスが即座に終わり、ライブラリの catch / defer の後片付けは走らない。

残るもの:

(反証レビューがコマンドごとに辿った)

- `get` (単一ファイル): `SMBClient.downloadCore` が作る `.<名前>.smbee-<UUID>.tmp` のファイル
- `get -r`: ファイルごとの `.<名前>.smbee-<UUID>.tmp`。staging の dir は `downloadDirectory(atomic: true)` のときだけ作られ、`smbcli` は `atomic` を渡さないので作らない
  (ライブラリの利用者が `atomic: true` で使い、プロセスが途中で終わると dir ごと残る)
- `mget`: `SMBClientSession.downloadCore` が作る `.smbee-<UUID>.part` (`makeSMBDownloadTemporaryFile` の何も渡さないときの名前)
- `cp` はサーバの中のコピーで、ローカルの一時ファイルを作らない (対象外)
- 名前に UUID が入るので、次の実行は同じ名前を使わず、残った分は誰も消さない。途中まで落とした大きなファイルが宛先の dir に溜まる

サーバ側の open は接続の断でサーバが片付ける。`kill -9` で残るのは構造上避けられない (対象外)。実行では再現していない (コードを読んで導いた)。

## 対応方針

- `watch` の「SIGINT → `task.cancel()`」を CLI 共通の helper に出し、転送のコマンド全部に通す。取り消しでライブラリの後片付けが走る
- 2 回目の Ctrl-C は待たずに終わる (後片付けがサーバの応答待ちで止まったときの逃げ道)
- 終了コードは [139](139-bug-connection-loss-classified-three-ways-exit-code-differs-by-entry.md) の分類に合わせる (取り消しを何番で返すかを 139 と一緒に決める。
  shell の慣習は 130)
- 取り消しの後の削除 (反証レビューが読んだ): 2 つの `downloadCore` の削除はどちらも同期の `try? removeItem` で、session の方は `defer` も持つ。ワンショットの方は
  `withSession` の `closeTransportAndWait` (await) の後に走るので、transport を閉じ終わるまで待つ
- upload は宛先へ直接書くので、取り消しで途中までのファイルがサーバに残るのは今も同じ (resume の前提)。`put` の `.upload(overwrite: true)` は CREATE の時点で既存のファイルを
  切り詰めるので、Ctrl-C で元の中身も失う (この issue では直さない。記録)
- 判断が要る点: Ctrl-C の後、後片付けを待つ時間 (サーバへ CLOSE を送る分) だけ終了が遅れる。待つ上限を決める。
  失うもの: 今は Ctrl-C で即座に終わる。変更後は、サーバが応答しないと上限まで待つ (2 回目の Ctrl-C で即座に終わる)

## ユーザー決定 (2026-12-06)

1 回目の Ctrl-C の後、後片付け (一時ファイルの削除・サーバへの CLOSE) を最大 5 秒待つ。過ぎたら一時ファイルの削除だけをして終わる。2 回目の Ctrl-C は待たずに終わる。
終了コードは 130。

## テスト

- 子プロセスで `smbcli get` を起こし、転送の途中 (fake のサーバが READ を止めた状態を合図にする。時間で待たない) で SIGINT を送り、宛先の dir に
  `*.smbee-*` と `.part` が残らないこと・終了コードを見る
- helper を外す変異で赤くなること
- production の wire は変えないが、取り消しの経路の後片付け (CLOSE) が CLI から通るようになるので `bin/e2e/container-samba.sh` を回す
