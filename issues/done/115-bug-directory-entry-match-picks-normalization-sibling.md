# 115 (bug): `directoryEntry(matching:)` が NFC / NFD の兄弟のうち別の綴りを返す

起票日: 2026-11-05

## 概要

`SMBDirectoryEntrySelection.entry(matching:from:)` の「完全一致」の段が Swift の `String ==` (正規等価) だった。
`é` (NFC, `c3 a9`) と `e\u{301}` (NFD, `65 cc 81`) の兄弟が並ぶ共有 (Samba は名前をバイトのまま保存する) で、
列挙の先に来た方を返す。obaket では SMB の書き込みの戻り (`stat` = `directoryEntry(matching:)`) が、書いた綴りではない兄弟の metadata になった
(obaket issue 1387。probe + container の Samba で再現)。

## 対応

照合を 4 段にした (`Sources/SMBee/SMBClient.swift` の `SMBDirectoryEntrySelection`)。

1. UTF-8 のバイト一致
2. 正規等価 (`String ==`。大文字小文字は区別する)
3. 大文字小文字だけを無視し、正規化の形を揃える一致 (`compare(_:options: [.caseInsensitive, .literal])`)
4. 大文字小文字と正規等価を無視する一致 (従来の 2 段目)

- 2 を 3 より前に置くのは、正規化を同一視し大文字小文字を区別する共有 (ZFS の `normalization=formC` を Samba の
  `case sensitive = yes` で出す等) のため。小文字の NFD と大文字の NFC が並ぶとき、小文字の NFC で書いた先は小文字の NFD。
  3 を先にすると大文字の方を返す (最初の版はこの順で、codex の敵対的レビューが指摘した。旧実装の `==` は正しく選んでいた)
- 3 は、大文字小文字の違う兄弟しか無いとき (`É` の NFC と NFD が並ぶ) に、書いた綴りと同じ正規化の形を先に返すため
- 4 を残したのは、名前を正規化して保存する server で保存形を引くため (消すと canonical 名が nil になる)

同じ仕組み (名前の `String` の等しさを同一性に使う) の別の箇所:

- `queryDirectory` のページの指紋が `Set<String>` だった。NFC と NFD の綴りだけが違う兄弟が別のページに分かれると、
  2 ページ目を「進まなかった」と読んで `QUERY_DIRECTORY response made no progress` を投げる (codex 指摘。静的に確認、実 server では未再現)。
  指紋を UTF-8 のバイト列 (`SMBDirectoryPageFingerprint`) にした
- 直さなかった: `resolveDFSPath` の `visited` (`Set<String>` の lowercased キー)。正規化の形だけが違う referral を同じ hop と読むと
  ループとして止めるが、もともと `maxHops` で止まる守りで、誤検知は「ループを検出した」の失敗になるだけ (別の実体を返さない)

## 検証

- unit: `testDirectoryEntrySelectionDistinguishesNormalizationFormSiblings` (列挙の順を両方試す) /
  `testDirectoryPageFingerprintDistinguishesNormalizationForms` /
  `testDirectoryEntryMatchingReadsNormalizationSiblingOnLaterPage` (NFC と NFD を別のページで返す偽の server。ページ送りの配線を見る)
- 変異 (2026-11-05、macOS の `swift test --filter 'DirectoryEntrySelection|DirectoryPageFingerprint'`。どれも狙ったテストが red):
  - 1 段目を `==` に戻す (NFC を引いて NFD が返る)
  - 3 段目の `.literal` を外す (大文字の兄弟で別の形が返る)
  - 4 段目を消す (正規化して保存する server の保存形が nil になる)
  - 2 段目を消す (正規化を同一視する共有で大文字の兄弟が返る)
  - 指紋の名前を NFC に寄せてから作る (NFC と NFD のページが同じ指紋になる)
  - `queryDirectory` の指紋を旧 `Set<String>` に戻す (`testDirectoryEntryMatchingReadsNormalizationSiblingOnLaterPage` が no progress で red)
- 全体: `make test` 913 本 (skip 23) / `make smoke` (3 プロファイル) が緑 (2026-11-05)
- 実 server: obaket の `make -C macOS test-smb-e2e` (container の Samba) に NFC / NFD の兄弟のケースを足した (obaket issue 1387)。
  修正前の版では mkdir / write / streaming の 6 ケースが red

## 記録 (直していない・確かめていない)

- 名前だけの照合なので、server の特性によっては存在しない名前に別の実体を返す。例: 正規化を区別する共有で NFD の名前を引き、NFC だけがある。
  旧実装も同じ (`==` が拾う)。server の特性を知る手段が無いので見送り
- 3・4 段目は Foundation の full case folding (`ß` → `ss`) なので、server の大文字小文字の畳み方より広い。`strasse.txt` と `Straße.txt` が並ぶ
  大文字小文字を同一視する共有で `straße.txt` を引くと、先に並ぶ方を返しうる (旧実装の 2 段目も同じ)。再提起するなら、その server で
  書いた名前と別の実体が返ることを実測して添える
- codex の敵対的レビュー 2 周目の P2: 正規化を同一視し大文字小文字を simple mapping で畳む共有 (ZFS の `normalization=formC` +
  `casesensitivity=insensitive`) で、`Ae\u{301}ß.txt` と `aéss.txt` が並び `aéß.txt` を引くと、3 段目が full folding で `aéss.txt` を返す。
  旧実装も caseInsensitive の段で列挙の先頭を拾うので、列挙の順が逆なら同じ結果になる (順に依らない退行ではない)。
  上の full folding の項の変種として記録のみ。再提起するなら、その server で別の実体が返ることを実測して添える
- 正規化して保存する server (macOS の共有など) で 4 段目に入ることは実機で確かめていない (unit の作った値だけ)
- Linux: `bc8697d` の CI (Test の `linux-build-test` / `linux-asan` を含む) が緑で、`.literal` + `.caseInsensitive` の unit は Linux でも通った (`bin/ci/verify-agent-push`、2026-11-05)
