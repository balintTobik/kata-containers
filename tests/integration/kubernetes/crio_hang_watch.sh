#!/bin/bash
#
# Copyright (c) 2026 Kata Containers contributors
#
# SPDX-License-Identifier: Apache-2.0
#
# CI hang watcher for the CRI-O k8s test jobs.
#
# The nightly run-k8s-tests-crio jobs fail with a recurring signature: a
# workload pod wedges in ContainerCreating because kubelet's CreateContainer
# goes into CRI-O and never reaches the kata shim, and the unbounded
# `kubectl delete` in the test teardown then burns the whole step timeout
# with zero diagnostics (the CRI-O side of the journal is never collected).
#
# This watcher polls the test namespace in the background while the suite
# runs. When a pod has been stuck in ContainerCreating for at least
# CRIO_HANG_WATCH_SECONDS (default 600), it captures the evidence the
# normal teardown cannot, then unblocks the hung run:
#
#   1. pods/events/crictl state into $CRIO_HANG_OUT/hang-<ts>/
#   2. a SIGQUIT goroutine stack dump of CRI-O (the Go runtime prints every
#      goroutine to stderr -> journald before the process dies), which names
#      the exact line the wedged create is stuck on
#   3. the CRI-O, k0s (kubelet) and kata journal slices since the hang window
#
# It then kills the hung bats/kubectl processes so the step ends promptly,
# letting the `if: always()` report/diagnostics steps run. One shot: the
# watcher exits after collecting, deliberately - one repro with the smoking
# gun is all that is needed.
#
# Environment:
#   CRIO_HANG_WATCH_SECONDS  stuck-in-ContainerCreating threshold (default 600)
#   CRIO_HANG_NS             namespace to watch (default kata-containers-k8s-tests)
#   CRIO_HANG_OUT            output directory (default /tmp/crio-hang)
#
# Usage (background it before the test run):
#   nohup bash crio_hang_watch.sh >> /tmp/crio-hang-watch.log 2>&1 &

CRIO_HANG_WATCH_SECONDS="${CRIO_HANG_WATCH_SECONDS:-600}"
CRIO_HANG_NS="${CRIO_HANG_NS:-kata-containers-k8s-tests}"
CRIO_HANG_OUT="${CRIO_HANG_OUT:-/tmp/crio-hang}"

log() {
	echo "$(date '+%F %T') $*"
}

collect() {
	local pod="$1"
	local bundle
	local c
	local crio_pid

	bundle="${CRIO_HANG_OUT}/hang-$(date +%s)"
	mkdir -p "${bundle}"

	log "HANG: ${pod} stuck in ContainerCreating >= ${CRIO_HANG_WATCH_SECONDS}s, collecting ${bundle}"
	{
		echo "=== $(date) ==="
		kubectl -n "${CRIO_HANG_NS}" describe pods
		kubectl get events -A --sort-by=.metadata.creationTimestamp | tail -n 100
		crictl ps -a
		crictl images
		df -h
		free -m
	} > "${bundle}/state.txt" 2>&1 || true

	for c in $(crictl ps -a -q 2>/dev/null); do
		crictl inspect "${c}" > "${bundle}/inspect-${c}.json" 2>&1 || true
	done

	# CRI-O is Go: SIGQUIT makes the runtime dump every goroutine stack to
	# stderr (journald) before dying. That dump names the exact line the
	# wedged create is stuck on. CRI-O does not survive this; the run ends
	# here on purpose.
	crio_pid=$(pidof crio 2>/dev/null || true)
	if [[ -n "${crio_pid}" ]]; then
		log "sending SIGQUIT to crio (pid ${crio_pid}) for a goroutine dump"
		kill -SIGQUIT "${crio_pid}" || true
		sleep 15
	fi

	journalctl -u crio --since "-15 min" > "${bundle}/crio-journal.txt" 2>&1 || true
	journalctl -u k0scontroller --since "-15 min" > "${bundle}/k0s-journal.txt" 2>&1 || true
	journalctl -t kata --since "-15 min" > "${bundle}/kata-journal.txt" 2>&1 || true

	# Unblock the hung test run so the step finishes and the report and
	# diagnostics steps can run.
	pkill -f run_kubernetes_tests.sh 2>/dev/null || true
	pkill -f bats-exec 2>/dev/null || true
	pkill -x bats 2>/dev/null || true
	pkill -x kubectl 2>/dev/null || true

	log "evidence collection complete: ${bundle}"
}

log "watcher started (namespace ${CRIO_HANG_NS}, threshold ${CRIO_HANG_WATCH_SECONDS}s)"

while true; do
	sleep 30
	log "poll"
	while read -r pod created; do
		[[ -n "${pod}" ]] || continue
		# shellcheck disable=SC2312
		age=$(( $(date +%s) - $(date -d "${created}" +%s) ))
		log "${pod}: ContainerCreating for ${age}s"
		if (( age >= CRIO_HANG_WATCH_SECONDS )); then
			collect "${pod}"
			exit 0
		fi
	done < <(kubectl -n "${CRIO_HANG_NS}" get pods -o json 2>/dev/null | jq -r '
		.items[]
		| select([.status.containerStatuses[]?.state.waiting.reason] | index("ContainerCreating"))
		| "\(.metadata.name) \(.metadata.creationTimestamp)"')
done
