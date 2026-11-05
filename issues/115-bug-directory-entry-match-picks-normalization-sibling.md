# 115 (bug): `directoryEntry(matching:)` が NFC / NFD の兄弟のうち別の綴りを返す

起票日: 2026-11-05

## 概要

`SMBDirectoryEntrySelection.entry(matching:from:)` の「完全一致」の段が Swift の `String ==` (正規等価) だった。
`é` (NFC, `c3 a9`) と `e\u{301}` (NFD, `65 cc 81`) の兄弟が並ぶ共有 (Samba は名前をバイトのまま保存する) で、
列挙の先に来た方を返す。obaket では SMB の書き込みの戻り (`stat` = `directoryEntry(matching:)`) が、書いた綴りではない兄弟の metadata になった
(obaket issue 1387。probe + container の Samba で再現)。

## 対応

照合を 3 段にした (`Sources/SMBee/SMBClient.swift` の `SMBDirectoryEntrySelection`)。

1. UTF-8 のバイト一致
2. 大文字小文字だけを無視し、正規化の形を揃える一致 (`compare(_:options: [.caseInsensitive, .literal])`)
3. 大文字小文字と正規等価を無視する一致 (従来の 2 段目)

3 を残したのは、名前を正規化して保存する server で保存形を引くため (消すと canonical 名が nil になる)。
2 は、大文字小文字の違う兄弟しか無いとき (`É` の NFC と NFD が並ぶ) に、書いた綴りと同じ正規化の形を先に返すため。

## 検証

- unit: `testDirectoryEntrySelectionDistinguishesNormalizationFormSiblings` (列挙の順を両方試す)
- 変異 (2026-11-05、macOS の `swift test --filter DirectoryEntrySelection`):
  - 1 段目を `==` に戻す → red (NFC を引いて NFD が返る)
  - 2 段目の `.literal` を外す → red (大文字の兄弟で別の形が返る)
  - 3 段目を消す → red (正規化して保存する server の保存形が nil になる)
- 実 server: obaket の `make -C macOS test-smb-e2e` (container の Samba) に NFC / NFD の兄弟のケースを足した (obaket issue 1387)

## 残り

- 正規化して保存する server (macOS の共有など) で 3 段目に入ることは実機で確かめていない (unit の作った値だけ)
