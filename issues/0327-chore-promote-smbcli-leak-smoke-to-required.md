# 0327 (chore): `e2e-cli-leaks` を必須に上げるか、やめるかを決める

起票日: 2026-12-23

`e2e.yml` の `e2e-cli-leaks` は、漏れと smoke の失敗を warning の注記に落とす（094）。job は緑のままなので、誰かが注記を見ないと届かない。

- [ ] master の push の run が 20 回たまったら、`smbcli leak smoke` の注記の数と中身を数える
  （`gh api repos/jiikko/swift-smbee/check-runs/<job id>/annotations`。job id は `gh run view <run id> --json jobs`）
- 0 回なら `--advisory` を外して必須にする
- 本物の漏れなら直してから数え直す。原因が runner や `sleep 2` の待ちで揺れるなら `workflow_dispatch` に落とす
