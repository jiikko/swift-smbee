#!/usr/bin/env bash
unset CDPATH
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

CONTAINER_NAME="${SMBEE_E2E_CONTAINER_NAME:-smbee-samba-container-e2e}"
SAMBA_BASE_IMAGE="${SAMBA_BASE_IMAGE:-ubuntu:24.04}"
SAMBA_CONFIG="${SAMBA_CONFIG:-test/e2e/smb/smb302-encrypted-required.conf}"
SMBEE_E2E_HOST="${SMBEE_E2E_HOST:-127.0.0.1}"
SMBEE_E2E_PORT="${SMBEE_E2E_PORT:-1445}"
SMBEE_E2E_PROFILE="${SMBEE_E2E_PROFILE:-smb302-encrypted-required}"
SMBEE_E2E_USERNAME="${SMBEE_E2E_USERNAME:-smbee}"
SMBEE_E2E_PASSWORD="${SMBEE_E2E_PASSWORD:-smbee}"
SMBEE_E2E_SHARE="${SMBEE_E2E_SHARE:-public}"
SMBEE_E2E_KEEP_CONTAINER="${SMBEE_E2E_KEEP_CONTAINER:-0}"
SMBEE_E2E_TEST_FILTER="${SMBEE_E2E_TEST_FILTER:-SMBeeE2ETests}"
SMBEE_E2E_SKIP_EXTRA_API_TESTS="${SMBEE_E2E_SKIP_EXTRA_API_TESTS:-0}"
SMBEE_E2E_SKIP_CLI_SMOKE="${SMBEE_E2E_SKIP_CLI_SMOKE:-0}"
# 1 skips the check that the profile's named tests ran (test/e2e/required-tests/). For a hand-run narrowed with
# SMBEE_E2E_TEST_FILTER; bin/e2e/smoke-all always passes 0, so a value left in the shell cannot reach the marker (issue 198).
SMBEE_E2E_SKIP_REQUIRED_TESTS="${SMBEE_E2E_SKIP_REQUIRED_TESTS:-0}"

cd "${REPO_ROOT}"

# NOTE: この環境のコンテナランタイムは Apple `container` CLI のみ。Docker Desktop /
# colima / podman は使わない (インストールもしない)。`docker` が無いのは正常。
if ! command -v container >/dev/null 2>&1; then
  printf 'Apple container CLI is required but was not found in PATH.\n' >&2
  printf 'Install it with: brew install container\n' >&2
  printf '(Do NOT install Docker Desktop; this repo uses Apple container only.)\n' >&2
  exit 1
fi

if ! [[ "${SMBEE_E2E_PORT}" =~ ^[0-9]+$ ]] || [ "${SMBEE_E2E_PORT}" -lt 1 ] || [ "${SMBEE_E2E_PORT}" -gt 65535 ]; then
  printf 'SMBEE_E2E_PORT must be a TCP port from 1 to 65535; got %s\n' "${SMBEE_E2E_PORT}" >&2
  exit 1
fi

# shellcheck source=test/e2e/launcher-common.sh
source "${REPO_ROOT}/test/e2e/launcher-common.sh"
smbee_e2e_resolve_samba_config "${REPO_ROOT}" "${SAMBA_CONFIG}" || exit 1
smbee_e2e_load_container_init "${REPO_ROOT}" || exit 1

if ! container system status >/dev/null 2>&1; then
  printf 'Starting Apple container system service...\n'
  if ! container system start; then
    printf 'container system start failed. Complete container first-run setup, then retry.\n' >&2
    exit 1
  fi
fi

# Every `swift test` below appends here, so the required-tests check reads what this run printed (issue 198).
XCTEST_LOG_DIR="$(mktemp -d)"
XCTEST_LOG="${XCTEST_LOG_DIR}/swift-test.log"

cleanup() {
  if [ "${SMBEE_E2E_KEEP_CONTAINER}" = "1" ]; then
    printf 'Keeping the swift test log %s because SMBEE_E2E_KEEP_CONTAINER=1\n' "${XCTEST_LOG}"
    printf 'Keeping container %s because SMBEE_E2E_KEEP_CONTAINER=1\n' "${CONTAINER_NAME}"
    return
  fi
  rm -rf -- "${XCTEST_LOG_DIR}"
  container rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

container rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true

printf 'Starting Samba container %s on %s:%s -> container:445\n' "${CONTAINER_NAME}" "${SMBEE_E2E_HOST}" "${SMBEE_E2E_PORT}"
container run -d --name "${CONTAINER_NAME}" -p "${SMBEE_E2E_HOST}:${SMBEE_E2E_PORT}:445" \
  -v "${SAMBA_CONFIG_PATH}:/tmp/smbee-smb.conf:ro" \
  "${SAMBA_BASE_IMAGE}" \
  bash -lc "${CONTAINER_INIT}" >/dev/null

# Readiness predicate is runtime specific: the port alone opens before smbd has
# finished loading shares under Apple container, so also require the smbd log line.
# shellcheck disable=SC2329  # invoked indirectly by smbee_e2e_wait_until_ready.
samba_ready() {
  nc -z "${SMBEE_E2E_HOST}" "${SMBEE_E2E_PORT}" >/dev/null 2>&1 &&
    container logs "${CONTAINER_NAME}" 2>/dev/null | grep -q 'waiting for connections'
}
print_progress_dot() { printf '.'; }

printf 'Waiting for SMB port %s:%s' "${SMBEE_E2E_HOST}" "${SMBEE_E2E_PORT}"
if ! smbee_e2e_wait_until_ready samba_ready print_progress_dot; then
  printf '\nSamba did not become ready. Recent logs:\n' >&2
  container logs "${CONTAINER_NAME}" 2>/dev/null | tail -n 120 >&2 || true
  exit 1
fi
printf '\nSamba is ready.\n'

export SMBEE_E2E=1
export SMBEE_E2E_HOST
export SMBEE_E2E_PORT
export SMBEE_E2E_PROFILE
export SMBEE_E2E_USERNAME
export SMBEE_E2E_PASSWORD
export SMBEE_E2E_SHARE

printf '\n== Probe negotiated parameters ==\n'
SMBEE_DEBUG=1 swift run smbcli probe "smb://${SMBEE_E2E_HOST}:${SMBEE_E2E_PORT}"

printf '\n== Samba-backed API E2E tests ==\n'
SMBEE_DEBUG=1 swift test --filter "${SMBEE_E2E_TEST_FILTER}" 2>&1 | tee -a "${XCTEST_LOG}"

if [ "${SMBEE_E2E_SKIP_EXTRA_API_TESTS}" = "1" ]; then
  printf '\n== Supplemental API E2E tests skipped ==\n'
else
  printf '\n== Operational coverage E2E tests ==\n'
  SMBEE_DEBUG=1 swift test --filter SMBOperationalCoverageE2ETests 2>&1 | tee -a "${XCTEST_LOG}"

  printf '\n== Unicode path E2E tests ==\n'
  SMBEE_DEBUG=1 swift test --filter SMBUnicodePathE2ETests 2>&1 | tee -a "${XCTEST_LOG}"

  if [ "${SMBEE_E2E_PROFILE}" = "smb311-signing-required" ]; then
    # Raw signed CREATE with a separator before a combining mark (issue 103); needs the unencrypted profile.
    printf '\n== Path separator server-behavior E2E tests ==\n'
    SMBEE_DEBUG=1 swift test --filter SMBPathSeparatorE2ETests 2>&1 | tee -a "${XCTEST_LOG}"
  fi

  if [ "${SMBEE_E2E_PROFILE}" = "smb302-encrypted-required" ]; then
    printf '\n== Shared-session ranged-read cancellation E2E tests ==\n'
    SMBEE_DEBUG=1 swift test --filter SMBeeSharedSessionRangedReadE2ETests 2>&1 | tee -a "${XCTEST_LOG}"

    printf '\n== Operation deadline E2E tests ==\n'
    SMBEE_DEBUG=1 swift test --filter SMBeeOperationDeadlineE2ETests 2>&1 | tee -a "${XCTEST_LOG}"
  fi
fi

# `swift test` exits 0 when the filter matches nothing or every case XCTSkips, so require the profile's named
# tests to have passed (the same lists the CI E2E jobs read).
if [ "${SMBEE_E2E_SKIP_REQUIRED_TESTS}" = "1" ]; then
  printf '\n== Required-tests check skipped (SMBEE_E2E_SKIP_REQUIRED_TESTS=1) ==\n'
else
  printf '\n== Required tests ran ==\n'
  required_lists=()
  profile_list="test/e2e/required-tests/${SMBEE_E2E_PROFILE}.txt"
  if [ -f "${profile_list}" ]; then
    required_lists+=(--from "${profile_list}")
  else
    # Only the profiles of bin/e2e/smoke-all need a list (smoke-all refuses to start without one); a hand-run of
    # another profile still checks the supplemental case below, and says what it did not check.
    printf 'WARNING: no %s; the named tests of profile %s are not checked\n' "${profile_list}" "${SMBEE_E2E_PROFILE}" >&2
  fi
  if [ "${SMBEE_E2E_SKIP_EXTRA_API_TESTS}" != "1" ]; then
    required_lists+=(--from test/e2e/required-tests/supplemental.txt)
  fi
  if [ "${#required_lists[@]}" -gt 0 ]; then
    bin/ci/require-xctest-passed "${XCTEST_LOG}" "${required_lists[@]}"
  fi
fi

if [ "${SMBEE_E2E_SKIP_CLI_SMOKE}" = "1" ]; then
  printf '\n== smbcli command smoke skipped ==\n'
else
  printf '\n== Build smbcli ==\n'
  swift build --product smbcli

  printf '\n== smbcli command smoke ==\n'
  SMBEE_E2E_SMOKE_ROOT="smbee-local-container-cli-$$" bin/e2e/smbcli-smoke.sh
fi

printf '\nLocal container E2E completed successfully.\n'
