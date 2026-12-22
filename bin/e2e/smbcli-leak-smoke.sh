#!/usr/bin/env bash
# usage: bin/e2e/smbcli-leak-smoke.sh [--advisory]
#
# Runs bin/e2e/smbcli-smoke.sh with an smbcli built with AddressSanitizer and LeakSanitizer on, against a Samba that is
# already up (issue 094). Linux only: Apple's toolchain has no LeakSanitizer. smbcli, not `swift test`: XCTest on Linux
# leaves hundreds of blocks behind per run, which hide a leak of SMBee.
#
# First it proves that a leak would be seen: a program that leaks a reference cycle must be reported in this environment,
# and smbcli must answer to ASAN_OPTIONS (it holds the sanitizer runtime).
#
# --advisory: a leak, or a smoke that failed, prints a GitHub ::warning:: and ends with rc 0. The build and the proof above
# still fail the run. Used by .github/workflows/e2e.yml (job e2e-cli-leaks) until the job becomes a required check.
#
# It reports few of the leaks there are: with a cycle put into every session, 2 of the smoke's smbcli runs were reported and
# the others ended clean, so no report is weak evidence. Does not see: `watch` (the smoke ends it with a signal, which skips the check at exit), an object still reachable at
# exit, what only an API caller reaches (Tests/SMBeeTests/SMBeeResourceLifecycleTests.swift covers release after close,
# cancellation and a failed connect).
#
# Env: those of smbcli-smoke.sh except SMBCLI; SMBEE_SWIFT_SCRATCH_PATH (a --scratch-path; .build/leak-smoke when unset).
# rc: 0 no leak; 1 a leak, or the proof failed; 2 usage; otherwise the rc of the build or the smoke.
unset CDPATH
set -euo pipefail

advisory=0
case "${1:-}" in
  '') ;;
  --advisory) advisory=1 ;;
  -h|--help) sed -n '2,22s/^# \{0,1\}//p' "$0"; exit 0 ;;
  *) sed -n '2s/^# //p' "$0" >&2; exit 2 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
cd "${REPO_ROOT}"

scratch="${SMBEE_SWIFT_SCRATCH_PATH:-.build/leak-smoke}"
# smbcli-smoke.sh expects rc 1 and rc 4 of some commands, and a sanitizer's own rc is 1: one that smbcli never uses.
leak_rc=99
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

swift build --sanitize=address --product smbcli --scratch-path "${scratch}"
SMBCLI="$(swift build --sanitize=address --product smbcli --scratch-path "${scratch}" --show-bin-path)/smbcli"
export SMBCLI

cat > "${work}/leak.swift" <<'SWIFT'
final class Node { var next: Node? }
@inline(never) func makeCycle() { let node = Node(); node.next = node }
for _ in 0..<8 { makeCycle() }
SWIFT
swiftc -sanitize=address -o "${work}/leak" "${work}/leak.swift"
rc=0
ASAN_OPTIONS="detect_leaks=1:exitcode=${leak_rc}" "${work}/leak" > "${work}/leak.log" 2>&1 || rc=$?
if [ "${rc}" -ne "${leak_rc}" ] || ! grep -F 'detected memory leaks' "${work}/leak.log" >/dev/null; then
  printf 'ERROR: LeakSanitizer does not report a leaked cycle here (rc %s):\n' "${rc}" >&2
  cat "${work}/leak.log" >&2
  exit 1
fi
ASAN_OPTIONS=help=1 "${SMBCLI}" --help > "${work}/help.log" 2>&1
if ! grep -F 'Available flags for AddressSanitizer' "${work}/help.log" >/dev/null; then
  printf 'ERROR: %s was not built with AddressSanitizer\n' "${SMBCLI}" >&2
  exit 1
fi

mkdir "${work}/reports"
rc=0
ASAN_OPTIONS="detect_leaks=1:exitcode=${leak_rc}:log_path=${work}/reports/asan" bin/e2e/smbcli-smoke.sh || rc=$?

shopt -s nullglob
reports=("${work}"/reports/*)
problem=''
if [ "${#reports[@]}" -gt 0 ]; then
  cat "${reports[@]}"
  problem="${#reports[@]} smbcli runs of the smoke ended with a sanitizer report"
  rc=1
elif [ "${rc}" -ne 0 ]; then
  problem="the smoke failed with rc ${rc} and no sanitizer report"
fi
if [ -z "${problem}" ]; then
  printf 'smbcli leak smoke: no sanitizer report\n'
  exit 0
fi
if [ "${advisory}" -eq 1 ]; then
  printf '::warning title=smbcli leak smoke::%s (issue 094)\n' "${problem}"
  exit 0
fi
printf 'ERROR: %s\n' "${problem}" >&2
exit "${rc}"
