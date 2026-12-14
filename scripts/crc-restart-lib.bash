#!/bin/bash
# +-------------------------------------------------------------------+
# | Copyright IBM Corp. 2026                                          |
# | SPDX-License-Identifier: Apache-2.0                               |
# +-------------------------------------------------------------------+
#
# Helpers for restarting the CRC (OpenShift Local) VM in the e2e workflow. Source this file:
#
#   source scripts/crc-restart-lib.bash
#
# Nothing here exits the calling shell, and everything is safe under "set -e". The wait_for_* functions return 0
# when the thing they wait for happened and 1 when the time limit ran out; the callers decide what that means.
# Every call that can block has a time limit.
#
# Lines starting with "CRC-RESTART:" are the results of the waits and of the starts. They are meant to be
# grepped across runs, to see how long things take and how often a limit is hit.
#
# Tests: scripts/test-crc-restart-lib.bash

CRC_HOME="${CRC_HOME:-${HOME}/.crc}"
MCP_NAME="${MCP_NAME:-master}"
# Time limit of every oc call against the cluster. The API server is down while the node reboots.
OC_LIMIT="${OC_LIMIT:-15s}"
# Time limit, in seconds, of one ssh session into the VM.
VM_SSH_LIMIT="${VM_SSH_LIMIT:-60}"

# The two functions below exist so that the tests can replace the clock.
_now() { date +%s; }
_sleep() { sleep "$1"; }

crc_note() { echo "CRC-RESTART: $*"; }

# _lists "a b c" b: succeeds when the space separated list contains the word (the whole word).
_lists() {
	case " $1 " in
	*" $2 "*) return 0 ;;
	esac
	return 1
}

# ── MachineConfigPool ──────────────────────────────────────────────────────────

# mcp_snapshot prints, from one oc call so that the values belong together:
#   spec|status|updated|degraded|updatedMachineCount|machineCount|sources
# spec and status are the names of the rendered configs that the pool wants and has. sources are the names of the
# MachineConfigs that the wanted config is rendered from. Prints nothing, and fails, when the API server does not
# answer.
mcp_snapshot() {
	oc get mcp "${MCP_NAME}" --request-timeout="${OC_LIMIT}" -o jsonpath='{.spec.configuration.name}{"|"}{.status.configuration.name}{"|"}{.status.conditions[?(@.type=="Updated")].status}{"|"}{.status.conditions[?(@.type=="Degraded")].status}{"|"}{.status.updatedMachineCount}{"|"}{.status.machineCount}{"|"}{.spec.configuration.source[*].name}' 2>/dev/null
}

# wait_for_mcp_render MACHINECONFIG TIMEOUT
# Waits until the pool has rendered MACHINECONFIG into the config it wants. The render controller does this also
# while the pool is paused. It replaces "sleep 10": in 2 of the 37 runs with a restart (2-19 Nov 2026) that was
# not long enough, and the pool was unpaused before it had rendered anything.
wait_for_mcp_render() {
	local mc="$1" limit="$2" start elapsed snap sources
	start=$(_now)
	while :; do
		snap=$(mcp_snapshot) || snap=""
		sources=${snap##*|}
		elapsed=$(($(_now) - start))
		if _lists "${sources}" "${mc}"; then
			crc_note "mcp-render result=rendered elapsed=${elapsed}s pool=${MCP_NAME} machineconfig=${mc}"
			return 0
		fi
		if [ "${elapsed}" -ge "${limit}" ]; then
			crc_note "mcp-render result=timeout elapsed=${elapsed}s limit=${limit}s pool=${MCP_NAME} machineconfig=${mc}"
			return 1
		fi
		_sleep 2
	done
}

# wait_for_mcp_updated MACHINECONFIG TIMEOUT
# Waits until the pool has rolled out the config that contains MACHINECONFIG to all its machines. It replaces
# "sleep 60" before "crc stop". With the sleep, the first "crc stop" took 121-124 s and ended in a forced power-off
# in 37 of 37 runs (2-19 Nov 2026), while the 14 stops that came later, after a failed "crc start", took 6-61 s and
# were clean. The later stops differ in more than the pool (the cluster had not come up), so this is a lead, not a
# proof, that the machine-config-daemon was still draining or rebooting the node. The "crc-stop" line that the
# action prints tells, from the next runs on, whether waiting for the pool made the stop clean.
#
# The pool says Updated=True also in the moment between unpausing and noticing the new config, so that is not
# enough: the config it has must be the one it wants, and that one must contain MACHINECONFIG.
# The API server goes away while the node reboots; that is not an error here, the wait goes on.
wait_for_mcp_updated() {
	local mc="$1" limit="$2" start elapsed snap state last="" last_print=0
	local spec status updated degraded upd cnt sources
	start=$(_now)
	while :; do
		snap=$(mcp_snapshot) || snap=""
		spec="" status="" updated="" degraded="" upd="" cnt="" sources=""
		IFS='|' read -r spec status updated degraded upd cnt sources <<<"${snap}"
		elapsed=$(($(_now) - start))
		if [ -n "${spec}" ] && [ "${spec}" = "${status}" ] && [ "${updated}" = "True" ] &&
			[ -n "${cnt}" ] && [ "${upd}" = "${cnt}" ] && _lists "${sources}" "${mc}"; then
			crc_note "mcp-updated result=updated elapsed=${elapsed}s pool=${MCP_NAME} config=${status}"
			return 0
		fi
		# '?' is a value that the API server did not give: it is down, probably because the node is rebooting.
		state="spec=${spec:-?} status=${status:-?} updated=${updated:-?} degraded=${degraded:-?} machines=${upd:-?}/${cnt:-?}"
		if [ "${state}" != "${last}" ] || [ $((elapsed - last_print)) -ge 60 ]; then
			echo "  [${elapsed}s] pool ${MCP_NAME}: ${state}"
			last="${state}"
			last_print=${elapsed}
		fi
		if [ "${elapsed}" -ge "${limit}" ]; then
			crc_note "mcp-updated result=timeout elapsed=${elapsed}s limit=${limit}s pool=${MCP_NAME} ${state}"
			return 1
		fi
		_sleep 5
	done
}

# ── The CRC VM ─────────────────────────────────────────────────────────────────

# crc_cmd COMMAND...: runs a command as the user that set CRC up, in a fresh login shell. The libvirt group was
# added to that user after the job started; without it crc says "Unable to connect to kvm driver".
crc_cmd() { sudo -su "${USER}" "$@"; }

# CRC on the runners uses vsock networking ("Setting up vsock support" in the log of "crc setup"): the VM is
# 127.0.0.1, ssh port 2222, user core (pkg/crc/constants and pkg/crc/machine/virtualmachine.go in CRC 2.64.0).
# Without vsock the VM has an address of its own and port 22: set these two then.
CRC_VM_SSH_HOST="${CRC_VM_SSH_HOST:-127.0.0.1}"
CRC_VM_SSH_PORT="${CRC_VM_SSH_PORT:-2222}"

# _crc_vm_ssh_run STDIN_OPTION COMMAND...: STDIN_OPTION is -n (the command gets no stdin) or -T (it reads ours).
# The keys are the three that CRC itself tries, in its order: the one it makes for the VM, the older ecdsa one,
# and the one of the bundle (the only one that works until crc has installed its own early in "crc start").
# A key file that does not exist is left out.
_crc_vm_ssh_run() {
	local stdin_option="$1" key
	local -a keys=()
	shift
	for key in "${CRC_HOME}/machines/crc/id_ed25519" "${CRC_HOME}/machines/crc/id_ecdsa" "${CRC_HOME}"/cache/*/id_ecdsa_crc; do
		if [ -r "${key}" ]; then
			keys+=(-i "${key}")
		fi
	done
	timeout --kill-after=5 "${VM_SSH_LIMIT}" ssh "${stdin_option}" ${keys[@]+"${keys[@]}"} \
		-o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
		-o LogLevel=ERROR -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=2 \
		-p "${CRC_VM_SSH_PORT}" "core@${CRC_VM_SSH_HOST}" "$@"
}

# crc_vm_ssh COMMAND...: runs COMMAND in the VM, as the user core.
crc_vm_ssh() { _crc_vm_ssh_run -n "$@"; }

# crc_vm_script: runs the script on stdin in the VM (bash -s).
crc_vm_script() { _crc_vm_ssh_run -T bash -s; }

# crc_vm_api_ready: the check that "crc start" repeats while it waits for the API server: oc inside the VM.
crc_vm_api_ready() {
	VM_SSH_LIMIT=20 crc_vm_ssh timeout 5s oc get nodes --context admin --cluster crc --kubeconfig /opt/kubeconfig >/dev/null 2>&1
}

# wait_for_vm_api TIMEOUT
# "crc start" gives up on the API server after about 4 minutes and exits, but the VM keeps running. Waits for the
# API server in the VM to answer after all. The result line says whether a failed start was slow (it answers, and
# after how long) or stuck (it never does). The caller still stops and starts the VM afterwards: a second
# "crc start" on a VM that is running returns at once and does not run the steps that come after the API server
# (pull secret, passwords, kubeconfig, waiting for the operators), so it cannot take the place of the restart.
wait_for_vm_api() {
	local limit="$1" start elapsed
	start=$(_now)
	while :; do
		elapsed=$(($(_now) - start))
		if crc_vm_api_ready; then
			crc_note "vm-api result=answers elapsed=${elapsed}s (after crc start gave up)"
			return 0
		fi
		if [ "${elapsed}" -ge "${limit}" ]; then
			crc_note "vm-api result=timeout elapsed=${elapsed}s limit=${limit}s (the API server did not answer after crc start gave up)"
			return 1
		fi
		_sleep 5
	done
}

# ── Diagnostics ────────────────────────────────────────────────────────────────
# They only look. DIAG_FILE, when set, receives a copy of what they print.

# crc_capture TITLE COMMAND [ARG...]: shows the output of COMMAND under a title. Never fails, also under "set -e".
crc_capture() {
	local title="$1"
	shift
	{
		echo ""
		echo "=== ${title} ==="
		local status=0
		"$@" 2>&1 || status=$?
		case "${status}" in
		0) ;;
		124) echo "(timed out)" ;;
		*) echo "(exit status ${status})" ;;
		esac
	} | tee -a "${DIAG_FILE:-/dev/null}"
	return 0
}

# capture_host_diagnostics: is the runner short of CPU or memory? The VM gets 16 vCPUs and 15.2 GB of it.
capture_host_diagnostics() {
	crc_capture "runner: cpus, memory, load" bash -c 'nproc; free -m; uptime'
	crc_capture "runner: busiest processes" bash -c 'ps -eo pid,pcpu,pmem,rss,etime,comm --sort=-pcpu | head -n 12'
	crc_capture "runner: kernel messages about memory pressure" bash -c "sudo dmesg 2>/dev/null | grep -i -E 'out of memory|oom-kill|killed process|hung task' | tail -n 20; true"
	return 0
}

# capture_vm_diagnostics LABEL: what the VM says, over ssh. The VM has its own kubeconfig, so the cluster is
# looked at even though the kubeconfig of the runner has no crc entries ("crc stop" removes them and a failed
# "crc start" does not write them back).
capture_vm_diagnostics() {
	local label="$1"
	{
		echo ""
		echo "##### VM diagnostics: ${label} #####"
	} | tee -a "${DIAG_FILE:-/dev/null}"
	# One short probe first: a VM that does not answer would otherwise cost the time limit for every capture below.
	if ! VM_SSH_LIMIT=20 crc_vm_ssh true >/dev/null 2>&1; then
		echo "The VM does not answer over ssh: no VM diagnostics" | tee -a "${DIAG_FILE:-/dev/null}"
		return 0
	fi

	crc_capture "VM: cpus, memory, load" crc_vm_script <<'EOF'
uptime
nproc
free -m
EOF

	crc_capture "VM: failed units, kubelet and cri-o, containers" crc_vm_script <<'EOF'
echo "--- failed units"
systemctl --failed --no-legend | head -n 20
echo "--- kubelet, crio"
systemctl is-active kubelet crio
echo "--- containers"
sudo crictl ps -a 2>&1 | head -n 60
EOF

	crc_capture "VM: logs of etcd, kube-apiserver, machine-config-daemon, kubelet" crc_vm_script <<'EOF'
for n in etcd kube-apiserver machine-config-daemon; do
  id=$(sudo crictl ps -a --name "^${n}\$" -q 2>/dev/null | head -n 1)
  echo "--- ${n} container: ${id:-none}"
  [ -n "${id}" ] && sudo crictl logs --tail 25 "${id}" 2>&1
done
echo "--- kubelet journal"
sudo journalctl -u kubelet --no-pager -n 40 -o short-iso 2>&1
EOF

	crc_capture "VM: journal lines about memory, machine-config and ostree; ostree status" crc_vm_script <<'EOF'
sudo journalctl -b --no-pager -q 2>/dev/null | grep -i -E 'out of memory|oom-kill|machine-config|ostree' | tail -n 30
echo "--- rpm-ostree status"
timeout 20 sudo rpm-ostree status 2>&1 | head -n 20
EOF

	crc_capture "VM: cluster, with the kubeconfig of the VM" crc_vm_script <<'EOF'
export KUBECONFIG=/opt/kubeconfig
for what in nodes clusteroperators mcp; do
  echo "--- oc get ${what}"
  timeout 25 oc get ${what} --context admin --cluster crc --request-timeout=20s 2>&1 | head -n 40
done
echo "--- pods that are not Running or Completed"
timeout 25 oc get pods -A --context admin --cluster crc --request-timeout=20s 2>&1 | grep -v -E ' Running | Completed ' | head -n 40
EOF
	return 0
}
