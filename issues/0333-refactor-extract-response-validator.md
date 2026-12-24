# 0333 (refactor): 応答の検証を `SMBResponseValidator` に出す (0326 の候補 4)

起票日: 2026-12-23

> 実装して push した (2026-12-24)。変えた所と、確かめたことは「実装の記録」。残りは、CI の Test の `macos-15` と `macos-tsan` が通ること。
>
> 順番: [121](121-refactor-smbsession-state-collaborators.md) の候補 3 の S5 の後に、その S6 として行う。[0326](0326-refactor-extract-domains-from-large-types.md) の「子 issue」に、全体の順を書いた。

## 概要

サーバの応答を受け取る前に行う検証を、`SMBSession` から型に出す。まとまりは 7 メソッド・321 行で、どれも同期で、actor の状態を書き換えない。
出すのはそのうち 4 つ・276 行 (`validateResponseSlice`・`validateResponseHeader`・`verifyTransformResponseSessionId`・`splitResponseChain`)。121 の候補 3 の設計で決めた。
親は [0326](0326-refactor-extract-domains-from-large-types.md)。型の大きさの計測・候補を選んだ理由・共通の進め方と受け入れ条件は、親に書いてある。

出すと、検証が状態を書かないことをコンパイラが守れる。応答 1 つの検証は、session なしでテストできる。
変わる理由は分かれず、検証は既に 1 か所にあるので、探す範囲は狭くならない。

- READ / WRITE の経路: 受信の frame ごと
- 危険: 中

## 121 の候補 3 が先に要る理由

[121](121-refactor-smbsession-state-collaborators.md) は、応答の照合を候補 3 の範囲に入れ、`validateResponseSlice` の 2 段の確定を表せる API を候補 3 の難所に挙げている。先に境界を決めると、作り直しになりうる。そこで、候補 3 と同じ設計の中で境界を決める。

- 121 の候補 3 の S5 より先に出すと、S5 までの変更のたびに、値の写しを作る所を書き直すことになる
- 応答ごとに通る所を変えるので、性能の計測も要る

## actor に残すもの

- `validateResponseFrame`・`validateResponseChain`・`logReceivedResponseHeader`
- テスト用の `responseSliceValidatedHookForTesting`

これも 121 の設計による。S5 の後のコードで確かめ直し、そのとおりにした。

## 保つこと

- 要求を引けない応答も、署名を検証してから捨てる (検証に落ちれば接続を切る)。先に捨てると、テストが 2 本落ちる (`testAResponseForNoRequestWithAWrongSignatureEndsTheConnection`・`testCleanupDispatchSignatureFailureClosesTransportAndClearsLedger`)
- 検証に渡す値には、要求が最終応答を受け取り済みか (`hasFinalResponse`) と、同じ compound の途中の状態 (`asyncId`・`interimCount`・`finalSeen`) を別の欄で入れる。1 つの欄にすると、同じ compound の中の重複を断れない
- compound を要素に分ける所を session の外へ出しても、壊れた compound の途中までの `[wire] recv` の行を残す

## 受け入れ条件

[0326](0326-refactor-extract-domains-from-large-types.md) の「受け入れ条件」にある共通の 3 つを当てる。境界を決めたので、この候補だけの条件を足す (2026-12-24)。

- 検証は、actor の状態も要求の記録も書き換えない。落ちた応答は何も変えない
- 64 KiB あたりの命令の数が、S5 の後より +0.1% を超えて増えない (Linux と macOS)
- 検証の条件を 1 つずつ外すと、どれもテストが落ちる (外しても結果の変わらない 1 つは、理由を「実装の記録」に書いた)

## 実装の記録 (2026-12-24)

`SMBResponseValidator` の関数は 2 つ。`split` は compound を要素に分け、`validate` は要素 1 つを確かめて、session が次にすることを返す。
session には、frame 全体を扱う `validateResponseFrame` と `validateResponseChain`、要求を引いて値を作る `validateResponse` が残る。

決めたこと:

| 決めたこと | 理由 |
|---|---|
| 検証には、要求の記録も session も渡さない。渡すのは、要求が期待する値 (`SMBResponseExpectation`)・署名と暗号の設定・同じ compound の先の応答で変わった状態 (`SMBResponseProgress`) と、時刻を読む関数・header を知らせる関数 | session と要求の状態を書けないことと、途中で待たないことを、compiler が守る。`Task` や `await` を探す検査は足さない |
| 最終応答を受け取り済みかは、前の frame のもの (`hasFinalResponse`) と同じ compound のもの (`finalSeen`) を別の欄で渡す | 1 つにすると、同じ compound の中の重複を断れない |
| 同じ compound の途中の状態は、identity でなく MessageId で引く | 1 つの要求は 1 つの MessageId でしか登録しないので、どちらで引いても同じ。応答が名乗るのは MessageId |
| `split` は、要素の header を読むたびに `onHeader` で知らせる | 壊れた compound でも、壊れた所より前の `[wire] recv` の行が残る |
| `pendingCount` を `interimCount` に改めた | 数えるのは STATUS_PENDING の応答で、待っている要求ではない |

結果を決めない条件を 6 つ消した。後の 2 つは反証で見つかった。

- compound の要素が header より短いときの断り: 先頭の header は読み終わっていて、続きは NextCommand の検査が長さを確かめている
- 暗号の frame の SessionId が 0 のときの断り: 呼ぶ側が、暗号の frame だけを渡す。SessionId が 0 の frame は、暗号を解いた frame として扱われない
- 要求の MessageId と応答の MessageId の比較: 応答の MessageId で引いた要求で、1 つの要求は 1 つの MessageId でしか登録しない (`awaitResponse` を呼ぶ 4 か所は、どれも 1 つの記録を 1 回だけ登録する)
- compound のときだけ `true` になる引数: compound の経路では、いつも `true` だった
- compound の要素が frame 全体のときに、写しを作らない分岐: `split` に渡る frame は先頭の NextCommand が 0 でないので、先頭の要素は frame の終わりより手前で終わる
- 平文の応答を断る条件のうち「暗号の鍵がある」: 鍵が無いのに暗号を求めるのは VALIDATE_NEGOTIATE だけで、その送信は鍵が無いことで失敗し、接続が終わる

最後の 1 つは、送信が失敗する前に平文の応答が届くと答えが変わる。前は受け入れ、今は断る。送信の loop は MessageId を付けてから送信が失敗するまで session の列を離れず、応答を読む task はその間に動けない。今は起きない。

外しても結果の変わらない条件が 1 つ残っている。STATUS_PENDING の署名を確かめない条件のうち「暗号で届いた frame でない」。暗号を解いた frame なら `security.verify` がすぐ `.authenticatedEncryption` を返すので、外しても同じ。暗号で届いた応答を、保護の無いものとして扱わないために残す。

検証を 35 通りに 1 つずつ外して、テストが落ちるかを見た。前からのテストで落ちなかったのは 15 通り。1 つは上の「header より短いとき」で、残りの 14 は、守るテストが無かった。

- 照合: command・普通の要求の SessionId と TreeId・別の接続の応答・平文の応答を断る条件の一部
- compound: NextCommand が header の中を指すとき・8 バイト境界・壊れた compound のログ
- 途中の応答: AsyncId 0・STATUS_PENDING の回数の上限・`CHANGE_NOTIFY` に上限が無いこと
- 署名の無い最終応答: session が署名を必須とし、要求の方は求めていないとき

`SMBResponseValidatorTests` を足し、残した 34 通りは、足したテストだけでどれも落ちる。
受け入れる側の条件は、この 35 通りに入れていない。別に 5 通りに外すと、どれも前からのテストが落ちる。要求の SessionId か TreeId が 0 なら比べない・鍵の無い session は署名を求めない・最終応答を守るのは署名と暗号のどちらでもよい、の 5 つ。
反証で、テストの無い所がさらに 2 つ見つかった。途中の応答がちょうど上限の回数のときと、session が受け取った header を `[wire] recv` に書く所。どちらもテストを足し、わざと壊すと落ちることを確かめた。

検査:

| 検査 | 結果 |
|---|---|
| Linux の全部のテスト (container) | 1,620 本 (skip 66)。失敗 0 |
| container Samba の E2E (`smb302-encrypted-required`・`smb311-signing-required`) | 2 本とも通った |
| macOS | `make lint` 0 件、lint の規則の自己テスト、debug と release の build |
| `unused_declaration` | 0 件 |
| 命令の数 (READ / WRITE) | macOS は S5 の後と比べて −0.25% / −0.17%。Linux は S4 の後と比べて −0.083% / −0.097% (そのうち S5 の分は −0.014% / −0.021%)。反証の後に結果を決めない条件を 2 つ消したが、その前に数えた値 |
| CI の 20 組 (S5 の後との差、READ / WRITE) | 速さ +0.17% / +0.70%。8 つの値はどれも、同じコードの幅の中。run 51474384644 |
| CI の Test (run 51474384730) | `macos-15` と `macos-tsan` は、GitHub が runner を割り当てられず、再実行しても走らなかった。ほかの 11 の job は通った。次の push の run で確かめる |

反証 (opus、読むだけ) の指摘は P3 が 8 件で、動きの差は見つからなかった。どれも採り、上の記録とテスト・コードのコメントを直した。退けた指摘は無い。
後から消した条件 2 つは、0337 の反証と一緒にもう一度攻めさせた。動きの差は無く、「動きが変わる」と書いていた順番が今は起きないことが分かったので、記録を直した。
