#!/usr/bin/env bash
# The client half of bin/e2e/container-samba.sh: probe, the E2E suites of the profile, the required-tests check and the
# smbcli smoke, against a Samba that is already up. container-samba.sh runs it on the host, or (SMBEE_E2E_CLIENT=linux-container)
# inside the Linux swift container of bin/linux-test, so both clients go through the same steps (issue 270). The CI jobs
# e2e-api (.github/workflows/e2e.yml) and samba-compat (.github/workflows/samba-compat.yml) run it too, inside the swift
# image, with SMBEE_E2E_REQUIRE_PROFILE_LIST=1 and without the smbcli smoke (e2e.yml runs it in the job e2e-cli; samba-compat
# does not run it).
#
# Env (set by container-samba.sh): SMBEE_E2E_HOST / PORT / PROFILE / USERNAME / PASSWORD / SHARE, SMBEE_E2E_TEST_FILTER,
# SMBEE_E2E_SKIP_EXTRA_API_TESTS, SMBEE_E2E_SKIP_REQUIRED_TESTS, SMBEE_E2E_SKIP_CLI_SMOKE, XCTEST_LOG (every `swift test`
# appends here), and SMBEE_SWIFT_SCRATCH_PATH (a --scratch-path for every swift command; empty uses .build).
# SMBEE_E2E_REQUIRED_TESTS_LIST names the list of required tests (test/e2e/required-tests/<profile>.txt when unset; samba-compat
# runs a wider filter than e2e-api and passes its own). SMBEE_E2E_REQUIRE_PROFILE_LIST=1 (CI) fails a missing list instead of warning.
unset CDPATH
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
cd "${REPO_ROOT}"

: "${XCTEST_LOG:?XCTEST_LOG is required}"
: "${SMBEE_E2E_HOST:?}" "${SMBEE_E2E_PORT:?}" "${SMBEE_E2E_PROFILE:?}"
SMBEE_E2E_TEST_FILTER="${SMBEE_E2E_TEST_FILTER:-SMBeeE2ETests}"

scratch_args=()
build_dir=.build
if [ -n "${SMBEE_SWIFT_SCRATCH_PATH:-}" ]; then
  scratch_args=(--scratch-path "${SMBEE_SWIFT_SCRATCH_PATH}")
  build_dir="${SMBEE_SWIFT_SCRATCH_PATH}"
fi

export SMBEE_E2E=1

printf '\n== Probe negotiated parameters ==\n'
SMBEE_DEBUG=1 swift run ${scratch_args[@]+"${scratch_args[@]}"} smbcli probe "smb://${SMBEE_E2E_HOST}:${SMBEE_E2E_PORT}"

printf '\n== Samba-backed API E2E tests ==\n'
SMBEE_DEBUG=1 swift test ${scratch_args[@]+"${scratch_args[@]}"} --filter "${SMBEE_E2E_TEST_FILTER}" 2>&1 | tee -a "${XCTEST_LOG}"

if [ "${SMBEE_E2E_SKIP_EXTRA_API_TESTS:-0}" = "1" ]; then
  printf '\n== Supplemental API E2E tests skipped ==\n'
else
  printf '\n== Operational coverage E2E tests ==\n'
  SMBEE_DEBUG=1 swift test ${scratch_args[@]+"${scratch_args[@]}"} --filter SMBOperationalCoverageE2ETests 2>&1 | tee -a "${XCTEST_LOG}"

  printf '\n== Unicode path E2E tests ==\n'
  SMBEE_DEBUG=1 swift test ${scratch_args[@]+"${scratch_args[@]}"} --filter SMBUnicodePathE2ETests 2>&1 | tee -a "${XCTEST_LOG}"

  if [ "${SMBEE_E2E_PROFILE}" = "smb311-signing-required" ]; then
    # Raw signed CREATE with a separator before a combining mark (issue 103); needs the unencrypted profile.
    printf '\n== Path separator server-behavior E2E tests ==\n'
    SMBEE_DEBUG=1 swift test ${scratch_args[@]+"${scratch_args[@]}"} --filter SMBPathSeparatorE2ETests 2>&1 | tee -a "${XCTEST_LOG}"
  fi

  if [ "${SMBEE_E2E_PROFILE}" = "smb302-encrypted-required" ]; then
    printf '\n== Shared-session ranged-read cancellation E2E tests ==\n'
    SMBEE_DEBUG=1 swift test ${scratch_args[@]+"${scratch_args[@]}"} --filter SMBeeSharedSessionRangedReadE2ETests 2>&1 | tee -a "${XCTEST_LOG}"

    printf '\n== Operation deadline E2E tests ==\n'
    SMBEE_DEBUG=1 swift test ${scratch_args[@]+"${scratch_args[@]}"} --filter SMBeeOperationDeadlineE2ETests 2>&1 | tee -a "${XCTEST_LOG}"
  fi
fi

if [ "${SMBEE_E2E_PROFILE}" = "guest" ]; then
  printf '\n== smbcli anonymous read ==\n'
  SMBEE_DEBUG=1 swift run ${scratch_args[@]+"${scratch_args[@]}"} smbcli ls "smb://${SMBEE_E2E_HOST}:${SMBEE_E2E_PORT}/public"
  SMBEE_DEBUG=1 swift run ${scratch_args[@]+"${scratch_args[@]}"} smbcli cat "smb://${SMBEE_E2E_HOST}:${SMBEE_E2E_PORT}/public/known.txt" --guest
fi

# `swift test` exits 0 when the filter matches nothing or every case XCTSkips, so require the profile's named
# tests to have passed (the same lists the CI E2E jobs read).
if [ "${SMBEE_E2E_SKIP_REQUIRED_TESTS:-0}" = "1" ]; then
  printf '\n== Required-tests check skipped (SMBEE_E2E_SKIP_REQUIRED_TESTS=1) ==\n'
else
  printf '\n== Required tests ran ==\n'
  required_lists=()
  profile_list="${SMBEE_E2E_REQUIRED_TESTS_LIST:-test/e2e/required-tests/${SMBEE_E2E_PROFILE}.txt}"
  if [ -n "${SMBEE_E2E_REQUIRED_TESTS_LIST:-}" ] && [ ! -f "${profile_list}" ]; then
    # A list asked for by name and missing would otherwise check nothing at all on a local run.
    printf 'ERROR: SMBEE_E2E_REQUIRED_TESTS_LIST names %s, which does not exist (paths are from the repository root)\n' "${profile_list}" >&2
    exit 1
  fi
  if [ -f "${profile_list}" ]; then
    required_lists+=(--from "${profile_list}")
  elif [ "${SMBEE_E2E_REQUIRE_PROFILE_LIST:-0}" = "1" ]; then
    printf 'ERROR: %s must name the tests of profile %s\n' "${profile_list}" "${SMBEE_E2E_PROFILE}" >&2
    exit 1
  else
    # Every profile of the CI matrix has a list; a hand-run of a new profile still checks the supplemental cases below,
    # and says what it did not check.
    printf 'WARNING: no %s; the named tests of profile %s are not checked\n' "${profile_list}" "${SMBEE_E2E_PROFILE}" >&2
  fi
  if [ "${SMBEE_E2E_SKIP_EXTRA_API_TESTS:-0}" != "1" ]; then
    required_lists+=(--from test/e2e/required-tests/supplemental.txt)
  fi
  if [ "${#required_lists[@]}" -gt 0 ]; then
    bin/ci/require-xctest-passed "${XCTEST_LOG}" "${required_lists[@]}"
  fi
fi

if [ "${SMBEE_E2E_SKIP_CLI_SMOKE:-0}" = "1" ]; then
  printf '\n== smbcli command smoke skipped ==\n'
else
  printf '\n== Build smbcli ==\n'
  swift build ${scratch_args[@]+"${scratch_args[@]}"} --product smbcli

  printf '\n== smbcli command smoke ==\n'
  SMBCLI="${SMBCLI:-${build_dir}/debug/smbcli}" SMBEE_E2E_SMOKE_ROOT="smbee-local-container-cli-$$" bin/e2e/smbcli-smoke.sh
fi
