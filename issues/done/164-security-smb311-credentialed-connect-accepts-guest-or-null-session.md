# 164 security: 3.1.1 で資格情報を渡した接続が guest / null の応答を受け入れ、鍵の無い session になる

起票日: 2026-12-05
関連: [165](165-security-signed-session-accepts-unsigned-response-without-signing-required.md), [done/117](117-feat-aes256-cipher-negotiation.md), [done/118](118-feat-security-policy-and-negotiated-state-api.md), [169](../169-chore-security-audit-low-findings-and-rejections.md)

## 概要

security 監査 (2026-12-05。audit skill → forge Minimum+) の発見。3 体が一致し、重要度は high 2 / medium 1 に割れた。
`SMBSession.connect` (`Sources/SMBee/SMBClient.swift`) は、匿名でない資格情報を渡した接続で最後の SESSION_SETUP 応答に
`SMB2_SESSION_FLAG_IS_GUEST` / `IS_NULL` が立っていると、3.0.x では `protocolError` で断るが、3.1.1 では断らずに
`postAuthActive = true` で戻る。`security.installSessionKeys` を呼ばないので署名の鍵も暗号の鍵も無く、以降の要求は
`sendUnsigned` で平文・無署名で出て、応答も検証されない。

これは done/118 が決めた挙動の見直しの提案である。118 は「`requireSigning` (guest への落ち込みを拒む指定) は足していない。
`negotiatedSecurity()` の `isSigned` / `isGuest` で呼び出し側が判定できる」と書き、「3.1.1 の最後の SESSION_SETUP の応答の署名は
検証していない。guest のフラグの改ざんは 3.1.1 では preauth hash に入らない応答なので検知しない。別の issue にするかは未決」と残した。
この issue はその未決の項を起こしたもの。

## 見直す理由

- `requireEncryption` を付けた接続は `requireEncryptionKeyIfDemanded` が断るので守られる。付けない接続と、ポリシーを渡せないワンショットの API
  (`SMBClient.list` / `download` / `upload` など。118 の決定) と `smbcli` は、guest に落ちたことを確かめる手段を使っていない
  (`smbcli` に暗号化を必須にする flag は無い。`grep -n 'requireEncryption' Sources/smbcli/` は 0 件。反証レビューが確かめた)
- 3.0.x では guest の flag を**消す**改ざんを VALIDATE_NEGOTIATE と署名が止める前提で、flag が立ったら断っている。3.1.1 では flag を**立てる**
  向きが通る。最後の SESSION_SETUP 応答は `sendPreauthRequest(… foldResponse: false)` で受け、status と flags だけを読み、署名を検証しない

## 発火条件

- 経路 A (偽のサーバ): 利用者が攻撃者のホストへ資格情報つきで接続する (名前解決の乗っ取り・DFS の referral の向き先など)。偽のサーバは
  NTLM の応答を検証せずに `STATUS_SUCCESS` + `IS_GUEST` を返せば、鍵を知らないまま session を成立させ、以降の READ / WRITE の中身を読み書きできる。
  **ただし偽のサーバは `IS_GUEST` を立てなくても同じことができる** (反証レビューの指摘): 3.1.1 では最後の SESSION_SETUP 応答の status と flags しか
  見ない (SPNEGO の完了も mechListMIC も検証しない) ので、`SIGNING_REQUIRED` を立てずに `STATUS_SUCCESS` (flags 0) を返せば、client は鍵を作って
  署名して送り、偽のサーバの無署名の応答を受け入れる (165)。**この issue の方針 1 だけでは経路 A は閉じない。閉じるには 165 か、下の
  「最後の SESSION_SETUP 応答の署名の検証」が要る**。3.0.x では VALIDATE_NEGOTIATE (署名か AEAD が必須) が止める
- 経路 B (中間者): 本物のサーバとの間で最後の SESSION_SETUP 応答の flags だけを書き換える。client は鍵を作らず無署名で送る。
  **本物のサーバが、鍵のある session への無署名の要求を受け付けるかは未実測** (断るなら影響は接続の失敗に留まる。architecture-reviewer が medium とした理由)
- 止める経路はほかに 2 つあるが、どちらもサーバが決めるもので偽のサーバには働かない: `treeConnect` の「share が暗号化を必須にしているのに鍵が無い」の拒否と、
  SESSION_SETUP の ENCRYPT_DATA に対する `requireEncryptionKeyIfDemanded`
- どちらも実行では再現していない (コードを読んで導いた)。MS-SMB2 の条文 (3.2.5.3.1 ほか) との照合もしていない

## 決定 (2026-12-05 ユーザー)

- 方針 1 (資格情報を渡した接続で guest / null が返ったら dialect に関わらず断る) を採る。165 の方針 1 と 1 つの作業で入れる (swift-smbee-ee が担当)
- obaket が 3.1.1 の guest への落ち込みに頼っているかは未確認のまま (この Mac に obaket の checkout が無い)

## 対応方針 (判断が要る)

1. **資格情報を渡した接続で guest / null が返ったら dialect に関わらず断る** [推奨]。3.0.x の guard から dialect の条件を外す。
   失うもの: 資格情報を渡して guest に落ちる構成 (Samba の `map to guest = bad user` など) で、今は成功している 3.1.1 の接続が失敗になる。
   その利用者は `.anonymous` を渡し直す必要がある
2. `SMBSecurityPolicy` に guest を許す明示の指定を足し、指定しなければ断る。失うもの: 1 と同じ (指定すれば今の挙動に戻せる)。
   ワンショットの API はポリシーを渡せない (118 の決定) ので、そこでは 1 と同じになる
3. 今のまま (呼び出し側が `isGuest` を見る) にして DocC と `docs/smb-protocol.md` に書く。失うもの: なし。ワンショットの API と `smbcli` は守られないまま

あわせて決めること:

- guest / null でない 3.1.1 の最後の SESSION_SETUP 応答の署名を、導出した鍵で検証するか。検証すれば flag を消す・立てる改ざんと NEGOTIATE の
  改ざんを接続の時点で検知できる。ただし done/117 は、AES-256 を合意したときの署名の鍵の導出 (KDF の L を 128 にした) を「Windows との一致は
  未確認の前提。署名の鍵を使う経路を足すときに Windows Server 2022 以降で確かめる」と残している。この検証はその経路に当たる。
  AES-256 のときだけ検証を飛ばす例外を入れると、その分岐が残り続ける (architecture-reviewer の指摘)。先に L を実機で確かめるか、例外を外す条件をコードの直近に書く
- `connect` の guest / null / 匿名の判定は `if isGuestOrNull` が 3 つ並び、`requireEncryptionKeyIfDemanded` を guest の経路で 2 回 (`connect` 全体では 4 回) 呼ぶ。出口を enum を返す
  1 つの判定にまとめる (165 の「保護の要求を 1 回決める」と同じ作業)
- obaket が 3.1.1 の guest への落ち込みと `isGuest` を前提にしているかは未確認。方針を決める前に obaket を grep する

## テスト

- unit: `InMemoryTransport` で 3.1.1 の SESSION_SETUP#2 に `IS_GUEST` を立て、資格情報つきの `connect` が失敗し TREE_CONNECT を送らないこと。
  guard を 3.0.x 限定に戻す変異で赤くなること
- 着手前に、3.1.1 の guest の成功を正しい挙動として assert している既存のテスト (`SMBNegotiateValidationTests` の「鍵の無い 8 つの出口」ほか) を挙げ、
  残すか書き換えるかを決める
- E2E: `test/e2e/smb/guest.conf` (`map to guest = Bad User`・`server signing = auto`・`smb encrypt = disabled`) は既にあるが、`server max protocol = SMB3_02` で
  3.1.1 を通らない。3.1.1 で guest に落ちる profile を足して、資格情報つきは断ることと `.anonymous` で入れることを確かめる
- wire の挙動を変えるので `make test` → `bin/e2e/container-samba.sh` → `make smoke` が要る
- `docs/smb-protocol.md` の IS_GUEST の段落 (flag を消す攻撃だけを書いている) に、3.1.1 で立てる向きの扱いを同じ変更で足す

## 進捗 (2026-12-05)

- [x] 方針 1: `SMBSession.connect` は、資格情報つきの接続で最後の SESSION_SETUP 応答に IS_GUEST / IS_NULL が立っていたら、dialect に関わらず
  `SMBError.protocolError` で断る (`requireEncryption` を指定した接続では先に `securityPolicyNotMet`)。エラー文には、サーバーが未知のユーザーや
  誤ったパスワードを guest に写すことがあると添えた。commit「fix(security): 資格情報つきの guest / null を全 dialect で断り、署名した要求の応答に署名を求める (issue 164・165)」
- [x] 3.1.1 の guest の成功を前提にしていた既存のテスト: `testSMB311GuestMappingRetains…` は消し、3.0.2 だけを見ていたテストを
  全 dialect × IS_GUEST / IS_NULL の `SMBNegotiateValidationTests.testCredentialMappedToGuestOrNullFailsOnEveryDialect` に置き換え、
  negotiatedSecurity と reconnect のテスト 2 本は `.anonymous` で繋ぐ形に書き換えた
- [x] 実装をわざと壊して確かめた: guard を 3.0.x 限定に戻すと、上のテストが 3.1.1 で落ちる (`testRequireEncryptionRejectsEveryPlaintextOutcome` も落ちる)
- [x] E2E: profile `smb311-signing-optional` (3.1.1・`map to guest = Bad User`) を足し、未知のユーザーが断られることと、`.anonymous` で `[guest]` share に
  入れることを `SMBSessionProtectionE2ETests` で確かめた。`guest` profile (3.0.2) でも断りを回す。どちらも CI の matrix の `required_test` に入れた
- [x] `docs/smb-protocol.md`・DocC (`SessionsAndTrees.md`)・`SMBNegotiatedSecurity.isGuest` の doc を更新した
- 反証レビュー (opus 3 体。観点は迂回・偽の緑・実サーバとの回帰): P1 なし。取り込んだもの: 「3.1.1 だけ最後の応答を検証しない」という
  コメントと文書の誤り (どの dialect でも flags は検証しない)、`.anonymous` で guest の share に入れるかはサーバーによること (Samba は入れる。
  Windows の匿名ログオンが開ける share は未確認)、エラー文の補足
- 受け入れたもの (ユーザー決定の範囲): 資格情報を渡して guest に落ちる構成 (Windows の Guest を含む) は、今後 `.anonymous` を渡す必要がある
- 検証: Linux container (swift:6.2) の unit 82 suite・969 件・失敗 0 (skip 45)。E2E (Apple container の Samba 4.19): smb311-signing-optional・guest・
  smb302-encrypted-required・smb311-signing-required の各 filter で失敗 0。この Mac には Xcode が無いので `make test` と `make smoke` は
  回していない (CI の Test と E2E で確かめる)
- 残り → [201](201-design-verify-final-session-setup-and-settle-protection-tier-once.md): 最後の SESSION_SETUP 応答の署名の検証 (判断が要る)、
  connect の guest / null / 匿名の判定を 1 つにまとめる整理、`SMBCredential.isAnonymous` が public な `var` であること
  → 201 で解消 (2026-12-10): 3.1.1 は最後の SESSION_SETUP の応答に SIGNED を求め、SigningRequired なら署名を確かめる。判定は `SMBSessionSetupOutcome` 1 つにまとめた。匿名の印と名前・秘密・domain を併せ持つ資格情報も connect が断る
- 未確認: obaket が 3.1.1 の guest への落ち込みに頼っているか (この Mac に obaket の checkout が無い)
