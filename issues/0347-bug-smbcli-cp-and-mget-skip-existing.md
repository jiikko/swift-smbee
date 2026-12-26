# 0347 (bug): smbcli の cp と mget が、--skip-existing で残すはずのものを上書き・失敗する

起票日: 2026-12-26

`-r` の無い `cp --replace --skip-existing` は既存のファイルを上書きし、`mget --skip-existing` は壊れたリンクと転送中に現れたファイルで失敗する (本文は実装と一緒に入れる)。
