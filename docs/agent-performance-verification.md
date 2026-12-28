# AI agent performance verification

Codex、Claude Code、その他のagentがpushした場合、作業完了前に次を実行する。

```sh
bin/ci/verify-agent-push
```

引数を省略すると`HEAD`を検証する。commitを明示する場合:

```sh
bin/ci/verify-agent-push <full-commit-sha>
```

このコマンドは対象SHAの`Test`、`E2E`、`Performance` workflowを並行して待つ。失敗時は
失敗jobとlogのエラー要点を表示し、成功時はPerformance artifactをダウンロードして次を機械的に検証する。

`issues/`だけを変えたpushでは、この3 workflowは起動しない（`paths-ignore`）。対象SHAが`issues/`だけの
commitなら、親をたどって最初に`issues/`以外を変えたcommitまでを候補にし、runのある最も新しい候補で3 workflow
を検証する（候補とのtreeの差は`issues/`だけ）。`Issues` workflow（issue規約の検査）は毎回のpushで
起動し、対象SHA自身でのsuccessを常に要求する。

- 3 workflowと必須jobがsuccess
- workflowと必須stepがsuccess
- current/referenceを同一CPUで20ペア測定
- ペア順がAB/BA交互
- regression gateがsuccess
- current/reference双方のraw logとJSONL artifactが存在
- artifactからpaired effect、95% CI、Holm補正p値を再計算してgateがPASS

表の読み方（`Same code` の列と p 値）は [testing.md](testing.md)「Push 後の performance regression 確認」にある。

`The list of Performance runs is in doubt: …`と出たrunは、比べる相手をcacheのbuildから選んでいる。差を読む前に、その相手を確かめる。
実際の相手は、同じwarningの`This run is compared with <commit>`にある。正しい相手は、そのrunのIDを渡して次で出す。

```sh
run=<runのID>
env GITHUB_REPOSITORY=jiikko/swift-smbee GITHUB_RUN_ID="$run" PERFORMANCE_REFERENCE_READINGS=1 \
  $(gh run view "$run" --json headSha,number,attempt \
    -q '"GITHUB_SHA=\(.headSha) GITHUB_RUN_NUMBER=\(.number) GITHUB_RUN_ATTEMPT=\(.attempt)"') \
  bin/ci/performance-reference-commit
```

- 終了コードが0でwarningが無ければ、出たcommitが正しい相手（このrunより前で最後に成功した、masterのpushのcommit）。何も出なければ、成功したpushが1本も無く、確かめるものは無い
- `The list of Performance runs …`のerrorかwarningが出たら、一覧が欠けていて決められない。そこに出たcommitを正しい相手と読まない。30分以上あけて打ち直す（GitHubが公表した一覧の遅れの例が最大25分。issue 0343）。
  messageが案内するjobの再実行と「History comparison」の手順は、落ちたjobのためのものなので、ここでは行わない
- 打ち直しても決められなければ（消したrunや終わらないrunがあると、待っても変わらない）、一覧を目で読んで決めない。差は読まず、比べた相手を確かめられていないとユーザーに伝える
- ほかの失敗（runのIDの誤り、`gh`の認証切れなど）は、待っても直らない。出力を読んで直す
- 相手が違えば、正しいcommitを`reference_sha`に渡したdispatchで測り直す。相手がdispatchの測ったcommitのときも同じ。間のpushの差分が、正しいcommitと比べられたとは限らない。
  2つのcommitの差が`issues/`だけなら、測るコードは同じなので要らない
- 測り直すのはmasterの先端なので、このrunの後のpushの差分も混ざる（[performance-resource-baseline.md](performance-resource-baseline.md)「History comparison」）

`verify-agent-push`の終了コードが0になるまで、agentはpush後の作業を完了扱いにしてはいけない。失敗時はrun URLと
失敗stepを調査・修正して再pushし、replacement runに対して再実行する。比較不能・gate skipは成功として扱わない。

`bin/ci/verify-agent-performance`はPerformanceだけを再検証する低レベルコマンドとして残す。通常は
workflow探索、失敗log取得、最終状態確認の往復を省ける`verify-agent-push`を使う。

performance-sensitiveに含むもの:

- `Sources/SMBee/`のtransport、framing、codec、session、signing、encryption
- READ / WRITE / streaming / transfer chunking / credit accounting
- performance benchmark、集計script、threshold、Performance workflow
- CPU、memory、allocation、copy回数、I/O command数に影響し得る最適化

Performanceの詳細検証は、`issues/`だけを変えたpushを除く全pushで実行される。agentが変更種別を
判断して省略しない。
