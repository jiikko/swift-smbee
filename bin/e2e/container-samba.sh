#!/usr/bin/env bash
unset CDPATH
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

SAMBA_CONFIG="${SAMBA_CONFIG:-test/e2e/smb/smb302-encrypted-required.conf}"
SMBEE_E2E_HOST="${SMBEE_E2E_HOST:-127.0.0.1}"
SMBEE_E2E_PORT="${SMBEE_E2E_PORT:-1445}"
SMBEE_E2E_PROFILE="${SMBEE_E2E_PROFILE:-smb302-encrypted-required}"
SMBEE_E2E_USERNAME="${SMBEE_E2E_USERNAME:-smbee}"
SMBEE_E2E_PASSWORD="${SMBEE_E2E_PASSWORD:-smbee}"
SMBEE_E2E_SHARE="${SMBEE_E2E_SHARE:-public}"
SMBEE_E2E_KEEP_CONTAINER="${SMBEE_E2E_KEEP_CONTAINER:-0}"
# Unset or empty, the test filter and the Samba image are those of the profile's row in the CI job e2e-api, so a run of one
# profile checks the cases CI runs there (issue 312; its required-tests list names them). A profile with no row there
# runs SMBeeE2ETests on ubuntu:24.04. bin/e2e/smoke-all sets both itself.
ci_profile_value() {
  local value rc=0
  value="$("${REPO_ROOT}/bin/e2e/ci-profile-value" "${SMBEE_E2E_PROFILE}" "$1")" || rc=$?
  case "${rc}" in
    0) printf '%s\n' "${value}" ;;
    3|4) printf '%s\n' "$2" ;;
    *) exit 1 ;;
  esac
}
if [ -z "${SMBEE_E2E_TEST_FILTER:-}" ]; then
  SMBEE_E2E_TEST_FILTER="$(ci_profile_value test_filter SMBeeE2ETests)"
  printf 'SMBEE_E2E_TEST_FILTER (from the e2e-api row of %s, or SMBeeE2ETests without one): %s\n' "${SMBEE_E2E_PROFILE}" "${SMBEE_E2E_TEST_FILTER}"
fi
if [ -z "${SAMBA_BASE_IMAGE:-}" ]; then
  SAMBA_BASE_IMAGE="$(ci_profile_value samba_base_image ubuntu:24.04)"
fi
SMBEE_E2E_SKIP_EXTRA_API_TESTS="${SMBEE_E2E_SKIP_EXTRA_API_TESTS:-0}"
SMBEE_E2E_SKIP_CLI_SMOKE="${SMBEE_E2E_SKIP_CLI_SMOKE:-0}"
# 1 skips the check that the profile's named tests ran (test/e2e/required-tests/). For a hand-run narrowed with
# SMBEE_E2E_TEST_FILTER; bin/e2e/smoke-all always passes 0, so a value left in the shell cannot reach the marker (issue 198).
SMBEE_E2E_SKIP_REQUIRED_TESTS="${SMBEE_E2E_SKIP_REQUIRED_TESTS:-0}"
# The required-tests list of bin/e2e/client-steps.sh (empty: the profile's) and its CI switch, passed on to the client.
SMBEE_E2E_REQUIRED_TESTS_LIST="${SMBEE_E2E_REQUIRED_TESTS_LIST:-}"
SMBEE_E2E_REQUIRE_PROFILE_LIST="${SMBEE_E2E_REQUIRE_PROFILE_LIST:-0}"
# Where the client steps (bin/e2e/client-steps.sh) run: host (swift on this Mac), or linux-container (the Linux swift
# container of bin/linux-test, for a Mac without Xcode, which cannot build the test target). A host-built client cannot
# reach an Apple container's IP (EHOSTUNREACH; issue 270), so linux-container reaches Samba on its container IP instead of
# a published host port.
SMBEE_E2E_CLIENT="${SMBEE_E2E_CLIENT:-host}"
case "${SMBEE_E2E_CLIENT}" in
  host|linux-container) ;;
  *)
    printf 'SMBEE_E2E_CLIENT must be host or linux-container; got %s\n' "${SMBEE_E2E_CLIENT}" >&2
    exit 1
    ;;
esac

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
# shellcheck source=bin/e2e/container-name.sh
source "${REPO_ROOT}/bin/e2e/container-name.sh"
smbee_e2e_resolve_samba_config "${REPO_ROOT}" "${SAMBA_CONFIG}" || exit 1
smbee_e2e_load_container_init "${REPO_ROOT}" || exit 1

if ! container system status >/dev/null 2>&1; then
  printf 'Starting Apple container system service...\n'
  if ! container system start; then
    printf 'container system start failed. Complete container first-run setup, then retry.\n' >&2
    exit 1
  fi
fi

smbee_e2e_hold_container_name || exit 1
CONTAINER_NAME="${SMBEE_E2E_CONTAINER_NAME}"

# Every `swift test` of the client steps appends here, so the required-tests check reads what this run printed
# (issue 198). The linux-container client writes it through the repo mount, so it lives under the repo's tmp/ there.
if [ "${SMBEE_E2E_CLIENT}" = linux-container ]; then
  mkdir -p "${REPO_ROOT}/tmp"
  XCTEST_LOG_DIR="$(mktemp -d "${REPO_ROOT}/tmp/container-samba-xctest.XXXXXX")"
else
  XCTEST_LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/container-samba-xctest.XXXXXX")"
fi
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

if [ "${SMBEE_E2E_CLIENT}" = linux-container ]; then
  printf 'Starting Samba container %s (reached on its container IP)\n' "${CONTAINER_NAME}"
  container run -d --name "${CONTAINER_NAME}" \
    -v "${SAMBA_CONFIG_PATH}:/tmp/smbee-smb.conf:ro" \
    "${SAMBA_BASE_IMAGE}" \
    bash -lc "${CONTAINER_INIT}" >/dev/null
  # The address is the container's, not SMBEE_E2E_HOST; 445 inside the container network.
  SMBEE_E2E_HOST="$(container inspect "${CONTAINER_NAME}" |
    sed -n 's/.*"ipv4Address" *: *"\([0-9.]*\)\/[0-9]*".*/\1/p' | sed -n 1p)"
  SMBEE_E2E_PORT=445
  if [ -z "${SMBEE_E2E_HOST}" ]; then
    printf 'Could not read the IPv4 address of container %s from container inspect\n' "${CONTAINER_NAME}" >&2
    exit 1
  fi
else
  printf 'Starting Samba container %s on %s:%s -> container:445\n' "${CONTAINER_NAME}" "${SMBEE_E2E_HOST}" "${SMBEE_E2E_PORT}"
  container run -d --name "${CONTAINER_NAME}" -p "${SMBEE_E2E_HOST}:${SMBEE_E2E_PORT}:445" \
    -v "${SAMBA_CONFIG_PATH}:/tmp/smbee-smb.conf:ro" \
    "${SAMBA_BASE_IMAGE}" \
    bash -lc "${CONTAINER_INIT}" >/dev/null
fi

# Readiness predicate is runtime specific: the port alone opens before smbd has
# finished loading shares under Apple container, so also require the smbd log line.
# shellcheck disable=SC2329  # invoked indirectly by smbee_e2e_wait_until_ready.
samba_ready() {
  nc -z "${SMBEE_E2E_HOST}" "${SMBEE_E2E_PORT}" >/dev/null 2>&1 &&
    container logs "${CONTAINER_NAME}" 2>/dev/null | grep 'waiting for connections' > /dev/null
}
print_progress_dot() { printf '.'; }

printf 'Waiting for SMB port %s:%s' "${SMBEE_E2E_HOST}" "${SMBEE_E2E_PORT}"
if ! smbee_e2e_wait_until_ready samba_ready print_progress_dot; then
  printf '\nSamba did not become ready. Recent logs:\n' >&2
  container logs "${CONTAINER_NAME}" 2>/dev/null | tail -n 120 >&2 || true
  exit 1
fi
printf '\nSamba is ready.\n'

export SMBEE_E2E_HOST SMBEE_E2E_PORT SMBEE_E2E_PROFILE SMBEE_E2E_USERNAME SMBEE_E2E_PASSWORD SMBEE_E2E_SHARE
export SMBEE_E2E_TEST_FILTER SMBEE_E2E_SKIP_EXTRA_API_TESTS SMBEE_E2E_SKIP_REQUIRED_TESTS SMBEE_E2E_SKIP_CLI_SMOKE
export SMBEE_E2E_REQUIRED_TESTS_LIST SMBEE_E2E_REQUIRE_PROFILE_LIST

if [ "${SMBEE_E2E_CLIENT}" = linux-container ]; then
  XCTEST_LOG="/workspace/${XCTEST_LOG#"${REPO_ROOT}/"}" \
    "${REPO_ROOT}/bin/linux-test" run \
    -e SMBEE_E2E_HOST -e SMBEE_E2E_PORT -e SMBEE_E2E_PROFILE -e SMBEE_E2E_USERNAME -e SMBEE_E2E_PASSWORD \
    -e SMBEE_E2E_SHARE -e SMBEE_E2E_TEST_FILTER -e SMBEE_E2E_SKIP_EXTRA_API_TESTS -e SMBEE_E2E_SKIP_REQUIRED_TESTS \
    -e SMBEE_E2E_SKIP_CLI_SMOKE -e SMBEE_E2E_REQUIRED_TESTS_LIST -e SMBEE_E2E_REQUIRE_PROFILE_LIST -e XCTEST_LOG \
    -- bin/e2e/client-steps.sh
else
  XCTEST_LOG="${XCTEST_LOG}" bin/e2e/client-steps.sh
fi

printf '\nLocal container E2E completed successfully.\n'
