#!/usr/bin/env bash
unset CDPATH
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

cd "${REPO_ROOT}"

SMBCLI="${SMBCLI:-.build/debug/smbcli}"
SMBEE_E2E_HOST="${SMBEE_E2E_HOST:-127.0.0.1}"
SMBEE_E2E_PORT="${SMBEE_E2E_PORT:-445}"
SMBEE_E2E_USERNAME="${SMBEE_E2E_USERNAME:-smbee}"
SMBEE_E2E_PASSWORD="${SMBEE_E2E_PASSWORD:-${SMB_PASSWORD:-smbee}}"
SMBEE_E2E_SHARE="${SMBEE_E2E_SHARE:-public}"
SMBEE_E2E_SMOKE_ROOT="${SMBEE_E2E_SMOKE_ROOT:-smbee-cli-smoke-$$}"

SMB_URL="smb://${SMBEE_E2E_USERNAME}@${SMBEE_E2E_HOST}:${SMBEE_E2E_PORT}/${SMBEE_E2E_SHARE}"
SMB_SERVER_URL="smb://${SMBEE_E2E_USERNAME}@${SMBEE_E2E_HOST}:${SMBEE_E2E_PORT}"
local_dir="$(mktemp -d)"
watch_pid=""

cleanup() {
  if [ -n "${watch_pid}" ]; then
    kill "${watch_pid}" >/dev/null 2>&1 || true
    wait "${watch_pid}" >/dev/null 2>&1 || true
  fi
  SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" rm -r "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}" >/dev/null 2>&1 || true
  rm -rf "${local_dir}"
}
trap cleanup EXIT

mkdir -p "${local_dir}/dir/child"
mkdir -p "${local_dir}/batch-source" "${local_dir}/batch-plan" "${local_dir}/batch-download" "${local_dir}/batch-none"
printf "hello smbee command smoke\n" > "${local_dir}/file.txt"
printf "nested payload\n" > "${local_dir}/dir/child/nested.txt"
printf "batch one\n" > "${local_dir}/batch-source/one.txt"
printf "batch two\n" > "${local_dir}/batch-source/two.txt"
mkdir -p "${local_dir}/batch-taken"
printf "other one\n" > "${local_dir}/batch-taken/ONE.txt"
printf "not a dir\n" > "${local_dir}/batch-taken/dir.txt"

SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" ls "${SMB_URL}"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" ls --json "${SMB_URL}" | grep -F '"name":"known.txt"'
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" shares "${SMB_SERVER_URL}" | grep -Fx "${SMBEE_E2E_SHARE}"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" shares --json "${SMB_SERVER_URL}" | grep -F "\"name\":\"${SMBEE_E2E_SHARE}\""
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" ping "${SMB_URL}"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mkdir "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mput --dry-run --json "${local_dir}/batch-source" "*.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch" | grep -F '"command":"mput"' | grep -F '"dryRun":true'
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mput --json "${local_dir}/batch-source" "*.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch" | grep -F '"command":"mput"' | grep -F '"action":"uploaded"'
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mput --no-overwrite --json "${local_dir}/batch-source" "*.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch" | grep -F '"command":"mput"' | grep -F '"skipped":2'
# --no-overwrite lets the server decide whether the name is taken (issue 140): a name that differs only in case, and a
# remote directory with the name, are skipped instead of stopping the batch, both through the upload's CREATE (plain, -r)
# and through the stat a dry run sends.
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mkdir "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch/dir.txt"
for flag in "" "--recursive" "--dry-run"; do
  # shellcheck disable=SC2086 # the empty flag must vanish
  SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mput --no-overwrite --json ${flag} "${local_dir}/batch-taken" "*.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch" | grep -F '"command":"mput"' | grep -F '"skipped":2'
done
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" rm "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch/dir.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mget --dry-run --json "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch" "*.txt" "${local_dir}/batch-plan" | grep -F '"command":"mget"' | grep -F '"dryRun":true'
# A pattern that matches nothing still ends with the summary (issue 229).
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mget --json "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch" "*.none" "${local_dir}/batch-none" | grep -F '"command":"mget"' | grep -F '"count":0'
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mget --json "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch" "*.txt" "${local_dir}/batch-download" | grep -F '"command":"mget"' | grep -F '"action":"downloaded"'
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mget --no-overwrite --json "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch" "*.txt" "${local_dir}/batch-download" | grep -F '"command":"mget"' | grep -F '"skipped":2'
cmp "${local_dir}/batch-source/one.txt" "${local_dir}/batch-download/one.txt"
cmp "${local_dir}/batch-source/two.txt" "${local_dir}/batch-download/two.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" put "${local_dir}/file.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" stat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" | grep -Fx "size: 26"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" stat --json "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" | grep -F '"size":26'
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" stat --json "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" | grep -F '"allocationSize"'
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" lock --offset 0 --length 1 --json "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" | grep -F '"command":"lock"'
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" df --json "${SMB_URL}" | grep -F '"filesystemName"'
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" acl --resolve-sids --json "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" | grep -F '"dacl"'
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" | cmp "${local_dir}/file.txt" -
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cat --range 6-10 "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" | cmp <(printf "smbee") -
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" get "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" "${local_dir}/downloaded.txt"
cmp "${local_dir}/file.txt" "${local_dir}/downloaded.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" get --verify hash "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" "${local_dir}/hash-verified.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" put --verify hash "${local_dir}/file.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/hash-verified-upload.txt"
# --skip-existing keeps an existing destination of a single-file get / put (issue 324).
printf "keep me\n" > "${local_dir}/kept.txt"
cp "${local_dir}/kept.txt" "${local_dir}/kept-copy.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" get --skip-existing --json "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" "${local_dir}/kept.txt" | grep -F '"action":"skip"'
cmp "${local_dir}/kept.txt" "${local_dir}/kept-copy.txt"
for flag in "" "--atomic-replace"; do
  # shellcheck disable=SC2086 # the empty flag must vanish
  SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" put --skip-existing --json ${flag} "${local_dir}/kept.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" | grep -F '"action":"skip"'
done
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" | cmp "${local_dir}/file.txt" -
printf "hello " > "${local_dir}/resumed.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" get --resume "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" "${local_dir}/resumed.txt"
cmp "${local_dir}/file.txt" "${local_dir}/resumed.txt"
printf "hello " > "${local_dir}/upload-resumed.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" put "${local_dir}/upload-resumed.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/upload-resumed.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" put --resume "${local_dir}/file.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/upload-resumed.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/upload-resumed.txt" | cmp "${local_dir}/file.txt" -
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cp "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/copied.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/copied.txt" | cmp "${local_dir}/file.txt" -
# --atomic-replace (issue 251): put, cp, and mput replace existing destinations through a renamed .smbee-<UUID>.tmp.
printf "atomic replacement\n" > "${local_dir}/atomic-source.txt"
printf "batch one, replaced\n" > "${local_dir}/batch-source/one.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" put "${local_dir}/file.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/atomic.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" put --atomic-replace "${local_dir}/atomic-source.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/atomic.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/atomic.txt" | cmp "${local_dir}/atomic-source.txt" -
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cp --replace --atomic-replace "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/atomic.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/atomic.txt" | cmp "${local_dir}/file.txt" -
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mput --atomic-replace "${local_dir}/batch-source" "one.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch/one.txt" | cmp "${local_dir}/batch-source/one.txt" -
for atomic_check in "${SMBEE_E2E_SMOKE_ROOT}:atomic.txt" "${SMBEE_E2E_SMOKE_ROOT}/batch:one.txt"; do
  atomic_dir="${atomic_check%%:*}"
  atomic_listing="$(SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" ls --json "${SMB_URL}/${atomic_dir}")"
  grep -F "\"name\":\"${atomic_check#*:}\"" <<<"${atomic_listing}" >/dev/null
  if grep -F '.smbee-' <<<"${atomic_listing}"; then
    echo "--atomic-replace left a temporary file in ${atomic_dir}" >&2
    exit 1
  fi
done
# cp --skip-existing keeps an existing destination, also with --replace, and mget --skip-existing keeps a dangling link (issue 0347).
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" put "${local_dir}/kept.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/cp-kept.txt"
for flag in "" "--atomic-replace"; do
  # shellcheck disable=SC2086 # the empty flag must vanish
  SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cp --replace --skip-existing --json ${flag} "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/cp-kept.txt" | grep -F '"action":"skip"'
done
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/cp-kept.txt" | cmp "${local_dir}/kept.txt" -
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cp --replace --skip-existing "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/file.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/cp-new.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/cp-new.txt" | cmp "${local_dir}/file.txt" -
mkdir -p "${local_dir}/mget-skip"
ln -s nowhere "${local_dir}/mget-skip/one.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mget --skip-existing --json "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch" "*.txt" "${local_dir}/mget-skip" | grep -F '"command":"mget"' | grep -F '"count":1' | grep -F '"skipped":1'
test "$(readlink "${local_dir}/mget-skip/one.txt")" = nowhere
# get -r --skip-existing keeps a dangling link too, and a dry run plans the skip (issue 0348).
mkdir -p "${local_dir}/get-r-skip"
ln -s nowhere "${local_dir}/get-r-skip/one.txt"
for flag in "--dry-run" ""; do
  # shellcheck disable=SC2086 # the empty flag must vanish
  SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" get -r --skip-existing --json ${flag} "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/batch" "${local_dir}/get-r-skip" | grep -F '"action":"skip"' | grep -F '"relativePath":"one.txt"'
done
test "$(readlink "${local_dir}/get-r-skip/one.txt")" = nowhere
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mv "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/copied.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/moved.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/moved.txt" | cmp "${local_dir}/file.txt" -
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" rm "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/moved.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mkdir "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/empty-dir"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" rm --directory "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/empty-dir"
stat_rc=0
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" stat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/empty-dir" >/dev/null || stat_rc=$?
if [ "${stat_rc}" -ne 4 ]; then
  echo "stat of the deleted empty-dir exited ${stat_rc}, expected 4 (not found)" >&2
  exit 1
fi
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mkdir "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/full-dir"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" put "${local_dir}/file.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/full-dir/kept.txt"
rm_rc=0
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" rm --directory "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/full-dir" || rm_rc=$?
if [ "${rm_rc}" -ne 1 ]; then
  echo "rm --directory of a directory that is not empty exited ${rm_rc}, expected 1 (directoryNotEmpty)" >&2
  exit 1
fi
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/full-dir/kept.txt" | cmp "${local_dir}/file.txt" -
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" rm --recursive "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/full-dir"
watch_output="${local_dir}/watch.jsonl"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" watch --json "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}" > "${watch_output}" &
watch_pid="$!"
sleep 2
printf "watch payload\n" > "${local_dir}/watched.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" put "${local_dir}/watched.txt" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/watched.txt"
for _ in $(seq 1 40); do
  if grep -F '"type":"changes"' "${watch_output}" | grep -F '"name":"watched.txt"' >/dev/null; then
    break
  fi
  sleep 0.25
done
grep -F '"type":"changes"' "${watch_output}" | grep -F '"name":"watched.txt"'
kill "${watch_pid}" >/dev/null 2>&1 || true
wait "${watch_pid}" >/dev/null 2>&1 || true
watch_pid=""
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" put -r "${local_dir}/dir" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/uploaded-dir"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" ls "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/uploaded-dir/child"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" get -r "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/uploaded-dir" "${local_dir}/downloaded-dir"
cmp "${local_dir}/dir/child/nested.txt" "${local_dir}/downloaded-dir/child/nested.txt"
mkdir -p "${local_dir}/mget-recursive"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" mget --recursive "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/uploaded-dir" "*.txt" "${local_dir}/mget-recursive"
cmp "${local_dir}/dir/child/nested.txt" "${local_dir}/mget-recursive/child/nested.txt"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cp -r "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/uploaded-dir" "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/copied-dir"
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" cat "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}/copied-dir/child/nested.txt" | cmp "${local_dir}/dir/child/nested.txt" -
SMB_PASSWORD="${SMBEE_E2E_PASSWORD}" "${SMBCLI}" rm -r "${SMB_URL}/${SMBEE_E2E_SMOKE_ROOT}"
