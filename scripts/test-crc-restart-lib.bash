#!/bin/bash
# +-------------------------------------------------------------------+
# | Copyright IBM Corp. 2026                                          |
# | SPDX-License-Identifier: Apache-2.0                               |
# +-------------------------------------------------------------------+
# Usage: bash scripts/test-crc-restart-lib.bash
# Tests scripts/crc-restart-lib.bash with a fake oc and a fake clock: no cluster, no CRC, no waiting.
set -o pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/crc-restart-lib.bash
source "${HERE}/crc-restart-lib.bash"

PASS=0
FAIL=0

# ── fakes ──────────────────────────────────────────────────────────────────────

# The clock: _sleep moves it, _now reads it. Nothing really sleeps.
FAKE_CLOCK=0
_now() { echo "${FAKE_CLOCK}"; }
_sleep() { FAKE_CLOCK=$((FAKE_CLOCK + $1)); }

# oc: prints the next line of SNAPSHOTS (one per call, the last one repeats) or, for the line "DOWN", fails like an
# API server that does not answer. It checks that the call has a time limit, and counts the calls.
# The library calls oc inside $(...), which is a subshell: a variable would not survive, so the count is in a file.
SNAPSHOTS=()
OC_COUNT_FILE=$(mktemp)
trap 'rm -f "${OC_COUNT_FILE}"' EXIT
oc_calls() { cat "${OC_COUNT_FILE}"; }
oc() {
	local arg limited=0
	for arg in "$@"; do
		case "${arg}" in --request-timeout=*) limited=1 ;; esac
	done
	if [ "${limited}" != 1 ]; then
		echo "oc called without --request-timeout: $*" >&2
		return 99
	fi
	local n last=$((${#SNAPSHOTS[@]} - 1)) i
	n=$(cat "${OC_COUNT_FILE}")
	i=${n}
	[ "${i}" -gt "${last}" ] && i=${last}
	echo $((n + 1)) >"${OC_COUNT_FILE}"
	[ "${SNAPSHOTS[${i}]}" = "DOWN" ] && return 1
	echo "${SNAPSHOTS[${i}]}"
}

# snap SPEC STATUS UPDATED DEGRADED UPDATED_MACHINES MACHINES SOURCES -> a line like mcp_snapshot prints
snap() { local IFS='|'; echo "$*"; }

reset() {
	FAKE_CLOCK=0
	echo 0 >"${OC_COUNT_FILE}"
	SNAPSHOTS=()
	OUT=""
}

assert() {
	local name="$1" cond="$2"
	if eval "${cond}"; then
		echo "  PASS: ${name}"
		PASS=$((PASS + 1))
	else
		echo "  FAIL: ${name}   (${cond})"
		echo "        output: ${OUT}"
		FAIL=$((FAIL + 1))
	fi
}

# run FUNCTION ARGS...: runs it, keeps its output in OUT and its exit status in RC, and keeps the fake clock.
# (The clock must not be in a subshell, so the output goes through a file.)
run() {
	local f
	f=$(mktemp)
	"$@" >"${f}" 2>&1
	RC=$?
	OUT=$(cat "${f}")
	rm -f "${f}"
}

MC=50-spyre-device-plugin-selinux-minimal
BASE="00-master 99-master-ssh"
WITH="00-master ${MC} 99-master-ssh"

# ── _lists ─────────────────────────────────────────────────────────────────────

echo "=== TEST: _lists matches whole words only ==="
assert "word in the middle" '_lists "a b c" b'
assert "first word" '_lists "a b c" a'
assert "last word" '_lists "a b c" c'
assert "prefix of a word is not a match" '! _lists "50-spyre-device-plugin-selinux-minimal-2" "${MC}"'
assert "empty list" '! _lists "" "${MC}"'

# ── mcp_snapshot ───────────────────────────────────────────────────────────────

echo "=== TEST: mcp_snapshot passes a time limit to oc and the pool name ==="
reset
SNAPSHOTS=("rendered-a|rendered-a|True|False|1|1|${BASE}")
run mcp_snapshot
assert "snapshot is what oc printed" '[ "${OUT}" = "rendered-a|rendered-a|True|False|1|1|${BASE}" ]'
assert "oc was called once" '[ "$(oc_calls)" = 1 ]'

# ── wait_for_mcp_render ────────────────────────────────────────────────────────

echo "=== TEST: wait_for_mcp_render returns at once when the MachineConfig is already rendered ==="
reset
SNAPSHOTS=("rendered-b|rendered-a|True|False|1|1|${WITH}")
run wait_for_mcp_render "${MC}" 120
assert "succeeds" '[ "${RC}" = 0 ]'
assert "no time passed" '[ "${FAKE_CLOCK}" = 0 ]'
assert "result line says rendered" 'echo "${OUT}" | grep -q "^CRC-RESTART: mcp-render result=rendered elapsed=0s"'

echo "=== TEST: wait_for_mcp_render waits for the pool to notice the MachineConfig ==="
reset
SNAPSHOTS=("rendered-a|rendered-a|True|False|1|1|${BASE}" "rendered-a|rendered-a|True|False|1|1|${BASE}" "rendered-b|rendered-a|True|False|1|1|${WITH}")
run wait_for_mcp_render "${MC}" 120
assert "succeeds" '[ "${RC}" = 0 ]'
assert "it waited (2 polls of 2 s)" '[ "${FAKE_CLOCK}" = 4 ]'
assert "result line has the elapsed time" 'echo "${OUT}" | grep -q "result=rendered elapsed=4s"'

echo "=== TEST: wait_for_mcp_render survives an API server that does not answer ==="
reset
SNAPSHOTS=("DOWN" "DOWN" "rendered-b|rendered-a|True|False|1|1|${WITH}")
run wait_for_mcp_render "${MC}" 120
assert "succeeds" '[ "${RC}" = 0 ]'

echo "=== TEST: wait_for_mcp_render gives up at the time limit ==="
reset
SNAPSHOTS=("rendered-a|rendered-a|True|False|1|1|${BASE}")
run wait_for_mcp_render "${MC}" 10
assert "fails" '[ "${RC}" = 1 ]'
assert "stopped at the limit and not much later" '[ "${FAKE_CLOCK}" -ge 10 ] && [ "${FAKE_CLOCK}" -le 12 ]'
assert "result line says timeout" 'echo "${OUT}" | grep -q "result=timeout elapsed=.*limit=10s"'

echo "=== TEST: wait_for_mcp_render does not take a similar name for the MachineConfig ==="
reset
SNAPSHOTS=("rendered-b|rendered-a|True|False|1|1|00-master ${MC}-2")
run wait_for_mcp_render "${MC}" 6
assert "fails" '[ "${RC}" = 1 ]'

# ── wait_for_mcp_updated ───────────────────────────────────────────────────────

echo "=== TEST: wait_for_mcp_updated is not fooled by Updated=True before the pool noticed the new config ==="
# The real sequence after unpausing: first the pool still says it is updated (with the config it had), then it
# starts updating, the node reboots (API server down), and it ends with the new config on the machine.
reset
SNAPSHOTS=(
	"rendered-b|rendered-a|True|False|1|1|${WITH}"  # unpaused, nothing noticed yet: Updated=True but status != spec
	"rendered-b|rendered-a|False|False|0|1|${WITH}" # updating
	"DOWN"                                          # node rebooting
	"DOWN"
	"rendered-b|rendered-a|False|False|0|1|${WITH}"
	"rendered-b|rendered-b|True|False|1|1|${WITH}" # done
)
run wait_for_mcp_updated "${MC}" 600
assert "succeeds" '[ "${RC}" = 0 ]'
assert "it did not stop at the first Updated=True" '[ "$(oc_calls)" = 6 ]'
assert "result line names the config that was rolled out" 'echo "${OUT}" | grep -q "result=updated .*config=rendered-b"'
assert "progress is shown" 'echo "${OUT}" | grep -q "pool master: spec=rendered-b status=rendered-a updated=False"'
assert "API server down is shown as ?" 'echo "${OUT}" | grep -q "spec=? status=?"'

echo "=== TEST: wait_for_mcp_updated needs the machines to be updated too ==="
reset
SNAPSHOTS=("rendered-b|rendered-b|True|False|0|1|${WITH}" "rendered-b|rendered-b|True|False|1|1|${WITH}")
run wait_for_mcp_updated "${MC}" 600
assert "succeeds on the second poll" '[ "${RC}" = 0 ] && [ "$(oc_calls)" = 2 ]'

echo "=== TEST: wait_for_mcp_updated does not accept a config without the MachineConfig ==="
reset
SNAPSHOTS=("rendered-a|rendered-a|True|False|1|1|${BASE}")
run wait_for_mcp_updated "${MC}" 20
assert "fails at the limit" '[ "${RC}" = 1 ] && [ "${FAKE_CLOCK}" -ge 20 ]'
assert "result line says timeout and shows the state" 'echo "${OUT}" | grep -q "result=timeout .*limit=20s.*spec=rendered-a"'

echo "=== TEST: wait_for_mcp_updated prints a progress line only when something changed, or every minute ==="
reset
SNAPSHOTS=("rendered-b|rendered-a|False|False|0|1|${WITH}")
run wait_for_mcp_updated "${MC}" 130
lines=$(echo "${OUT}" | grep -c "^  \[")
assert "3 progress lines in 130 s (at 0 s, ~60 s, ~120 s), not one per poll" '[ "${lines}" = 3 ]'

echo "=== TEST: wait_for_mcp_updated reports a degraded pool ==="
reset
SNAPSHOTS=("rendered-b|rendered-a|False|True|0|1|${WITH}")
run wait_for_mcp_updated "${MC}" 5
assert "degraded=True is in the output" 'echo "${OUT}" | grep -q "degraded=True"'

# ── ssh into the VM ────────────────────────────────────────────────────────────

echo "=== TEST: the ssh command to the VM ==="
reset
SANDBOX=$(mktemp -d)
mkdir -p "${SANDBOX}/machines/crc" "${SANDBOX}/cache/crc_libvirt_4.22.14_amd64"
: >"${SANDBOX}/machines/crc/id_ed25519"
: >"${SANDBOX}/cache/crc_libvirt_4.22.14_amd64/id_ecdsa_crc"
# A fake ssh in front of the real one: it prints its arguments.
mkdir -p "${SANDBOX}/bin"
printf '#!/bin/bash\necho "ssh $*"\n' >"${SANDBOX}/bin/ssh"
chmod +x "${SANDBOX}/bin/ssh"
OLD_PATH=${PATH}
PATH="${SANDBOX}/bin:${PATH}"
CRC_HOME_SAVED=${CRC_HOME}
CRC_HOME=${SANDBOX}
run crc_vm_ssh uptime
assert "port 2222 on 127.0.0.1 as core" 'echo "${OUT}" | grep -q -- "-p 2222 core@127.0.0.1 uptime"'
assert "the key of the VM is used" 'echo "${OUT}" | grep -q -- "-i ${SANDBOX}/machines/crc/id_ed25519"'
assert "the key of the bundle is used" 'echo "${OUT}" | grep -q -- "-i ${SANDBOX}/cache/crc_libvirt_4.22.14_amd64/id_ecdsa_crc"'
assert "a key that does not exist is left out" '! echo "${OUT}" | grep -q -- "id_ecdsa "'
assert "no stdin for a command" 'echo "${OUT}" | grep -q -- "^ssh -n "'
assert "never asks anything" 'echo "${OUT}" | grep -q -- "BatchMode=yes"'
run crc_vm_script </dev/null
assert "a script gets stdin and runs bash -s" 'echo "${OUT}" | grep -q -- "^ssh -T .* bash -s"'
CRC_HOME=${CRC_HOME_SAVED}
PATH=${OLD_PATH}
rm -rf "${SANDBOX}"

# ── wait_for_vm_api ────────────────────────────────────────────────────────────

echo "=== TEST: wait_for_vm_api answers after a while ==="
reset
VM_CALLS=0
crc_vm_api_ready() {
	VM_CALLS=$((VM_CALLS + 1))
	[ "${VM_CALLS}" -ge 4 ]
}
run wait_for_vm_api 300
assert "succeeds" '[ "${RC}" = 0 ]'
assert "result line says answers, with the time" 'echo "${OUT}" | grep -q "vm-api result=answers elapsed=15s"'

echo "=== TEST: wait_for_vm_api gives up at the time limit ==="
reset
crc_vm_api_ready() { return 1; }
run wait_for_vm_api 30
assert "fails" '[ "${RC}" = 1 ]'
assert "result line says timeout" 'echo "${OUT}" | grep -q "vm-api result=timeout elapsed=30s limit=30s"'

# ── diagnostics ────────────────────────────────────────────────────────────────

echo "=== TEST: crc_capture shows the output and never fails, also under set -e ==="
reset
DIAG_FILE=$(mktemp)
run crc_capture "a title" bash -c 'echo hello; exit 3'
assert "returns 0" '[ "${RC}" = 0 ]'
assert "shows the title, the output and the status" 'echo "${OUT}" | grep -q "=== a title ===" && echo "${OUT}" | grep -q "^hello" && echo "${OUT}" | grep -q "(exit status 3)"'
assert "keeps a copy in DIAG_FILE" 'grep -q "^hello" "${DIAG_FILE}"'
run bash -c 'set -e; source "'"${HERE}"'/crc-restart-lib.bash"; crc_capture t false; echo still-running'
assert "does not stop a script that runs with set -e" 'echo "${OUT}" | grep -q "still-running"'
run crc_capture "slow" timeout 1 sleep 5
assert "says when the time limit stopped a command" 'echo "${OUT}" | grep -q "(timed out)"'
rm -f "${DIAG_FILE}"
unset DIAG_FILE

echo "=== TEST: capture_vm_diagnostics gives up quickly when the VM does not answer ==="
reset
SSH_CALLS=0
crc_vm_ssh() {
	SSH_CALLS=$((SSH_CALLS + 1))
	return 255
}
DIAG_FILE=$(mktemp)
run capture_vm_diagnostics "test"
assert "returns 0" '[ "${RC}" = 0 ]'
assert "tried the VM once, not once per capture" '[ "${SSH_CALLS}" = 1 ]'
assert "says why there is nothing" 'echo "${OUT}" | grep -q "The VM does not answer over ssh"'
assert "also in DIAG_FILE" 'grep -q "The VM does not answer over ssh" "${DIAG_FILE}"'
rm -f "${DIAG_FILE}"
unset DIAG_FILE

echo "=== TEST: capture_vm_diagnostics runs every capture when the VM answers ==="
reset
SCRIPTS_RUN=0
crc_vm_ssh() { return 0; }
crc_vm_script() {
	SCRIPTS_RUN=$((SCRIPTS_RUN + 1))
	cat >/dev/null
	echo "(script ${SCRIPTS_RUN} ran)"
}
DIAG_FILE=$(mktemp)
run capture_vm_diagnostics "after the failed crc start, attempt 1"
assert "returns 0" '[ "${RC}" = 0 ]'
assert "the label is in the output" 'echo "${OUT}" | grep -q "VM diagnostics: after the failed crc start, attempt 1"'
assert "5 scripts ran (load, units, logs, journal, cluster)" '[ "$(echo "${OUT}" | grep -c "ran)")" = 5 ]'
rm -f "${DIAG_FILE}"
unset DIAG_FILE

echo "=== TEST: capture_host_diagnostics returns 0 ==="
reset
run capture_host_diagnostics
assert "returns 0" '[ "${RC}" = 0 ]'

# ── the scripts that go to the VM must be valid bash ───────────────────────────

echo "=== TEST: the scripts that are sent to the VM have no syntax errors ==="
reset
# Takes every here-document that feeds crc_vm_script out of the library and checks it with bash -n.
awk '
  /crc_vm_script <<.EOF.$/ { n++; inside = 1; next }
  inside && /^EOF$/        { inside = 0; next }
  inside                   { print > ("/tmp/crc-vm-script-" n ".sh") }
' "${HERE}/crc-restart-lib.bash"
bad=0
count=0
for f in /tmp/crc-vm-script-*.sh; do
	[ -e "${f}" ] || continue
	count=$((count + 1))
	bash -n "${f}" || bad=$((bad + 1))
	rm -f "${f}"
done
assert "found the 5 scripts" '[ "${count}" = 5 ]'
assert "none has a syntax error" '[ "${bad}" = 0 ]'

# ── the action only uses what the library defines ──────────────────────────────

echo "=== TEST: every library function that the action calls exists ==="
reset
ACTION="${HERE}/../.github/actions/apply-machineconfig/action.yaml"
missing=""
used=0
for fn in $(grep -o -E '\b(crc_[a-z_]+|wait_for_[a-z_]+|capture_[a-z_]+|mcp_[a-z_]+)\b' "${ACTION}" | sort -u); do
	# Words in comments and in strings that merely look like a function ("crc_note" is one, "wait_for_vm_api" in
	# a comment is another) are fine: the check is that a name used as a command is defined.
	if grep -q -E "(^|[;&|(]|then|do|!)[[:space:]]*${fn}( |$)" "${ACTION}"; then
		used=$((used + 1))
		declare -F "${fn}" >/dev/null || missing="${missing} ${fn}"
	fi
done
assert "the action calls at least 6 library functions" '[ "${used}" -ge 6 ]'
assert "all of them are defined (missing:${missing:- none})" '[ -z "${missing}" ]'

# ── result ─────────────────────────────────────────────────────────────────────

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[ "${FAIL}" = 0 ]
