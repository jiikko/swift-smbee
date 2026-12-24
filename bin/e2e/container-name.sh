# shellcheck shell=bash
# Sourced by bin/e2e/container-samba.sh, bin/e2e/smoke-all and bin/e2e/smoke-agent, which share the name of their Samba
# container (issue 0344).
# Regression tests: bin/ci/test-e2e-launchers.

# smbee_e2e_hold_container_name
# Takes SMBEE_E2E_CONTAINER_NAME for this run, or fails while another run on this Mac has it. So a container of that name
# that already exists was left by a run that has ended, and no other run replaces the one that this run starts.
#
# The run has the name as long as descriptor 9 is locked. The processes that a script starts inherit the descriptor: when
# only the script is killed, the name stays taken until its client has ended. Then the kernel frees it.
# The file must stay. A run that removed it would let the next one lock a new file beside a run that still has the old one.
smbee_e2e_hold_container_name() {
  export SMBEE_E2E_CONTAINER_NAME="${SMBEE_E2E_CONTAINER_NAME:-smbee-samba-container-e2e}"
  # Not in the checkout or in TMPDIR, which can differ between two runs on one Mac.
  local lock="${HOME}/Library/Caches/smbee-e2e/${SMBEE_E2E_CONTAINER_NAME}.lock" pid='' rc=0
  # The scripts that smoke-agent and smoke-all start inherit the lock. A second lock of the same file would be refused.
  if [[ "${SMBEE_E2E_HELD_NAME:-}" != "${SMBEE_E2E_CONTAINER_NAME}" ]]; then
    pid="$$"
    mkdir -p "${lock%/*}" || return 1
    exec 9>>"${lock}"
  fi
  python3 - "${lock}" "${pid}" <<'PY' || rc=$?
import fcntl
import os
import sys

lock, pid = sys.argv[1:]
# When the lock could not be opened, or SMBEE_E2E_HELD_NAME is left over, descriptor 9 can be a file of the caller.
if not os.path.samestat(os.fstat(9), os.stat(lock)):
    sys.exit("descriptor 9 is another file")
try:
    fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(75)
if pid:
    os.ftruncate(9, 0)
    os.write(9, pid.encode())
PY
  case "${rc}" in
    0) ;;
    75)
      printf 'ERROR: container %s belongs to an E2E run that is still going (pid %s).\n' "${SMBEE_E2E_CONTAINER_NAME}" "$(<"${lock}")" >&2
      printf 'ERROR: wait for it, or pass another SMBEE_E2E_CONTAINER_NAME and SMBEE_E2E_PORT.\n' >&2
      return 1
      ;;
    *)
      printf 'ERROR: could not lock %s\n' "${lock}" >&2
      return 1
      ;;
  esac
  export SMBEE_E2E_HELD_NAME="${SMBEE_E2E_CONTAINER_NAME}"
}
