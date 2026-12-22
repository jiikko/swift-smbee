# Repository agent workflow

The agent instructions for this repository are in [`CLAUDE.md`](CLAUDE.md). They apply to every
agent, not only to Claude. Read that file before changing anything: it says when to run the
container Samba smoke, how to verify a push and the performance gate, where issues live
(`issues/*.md`, not GitHub Issues), and which lint and build checks to run.

Two of its rules are repeated here because breaking them wastes a CI run:

- After pushing, run `bin/ci/verify-agent-push <full-commit-sha>` and do not report completion
  until it exits 0.
- If you push several commits in a row, run it once, on the last tip. A push that changes
  anything outside `issues/` cancels the unfinished Test, E2E and Performance runs of the
  previous one (`cancel-in-progress`), and any push cancels its unfinished Issues run, so a
  verify of an intermediate commit can fail.
