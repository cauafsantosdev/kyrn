#!/usr/bin/env bash
# C8 many times over: the first answers of Kyverno after a start of its process, on an
# existing instance. Every sample stays in the evidence, whatever the result is.
# Usage: INSTANCE=<name> admission-recovery.sh [rounds]     two starts per round
# The version under test is the one that runs in the instance. An instance that was
# created from another revision of the repository compares that one with this test.
# The instance must be disposable and have been handed to Argo CD.
# shellcheck source=experiments/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
rounds=${1:-30}
unset EVIDENCE_DIR
open_instance; export INSTANCE
evidence_open "recovery-$INSTANCE" "experiments/admission-recovery.sh $rounds"
"$KYRN_ROOT/experiments/etcd.sh" "$CLUSTER" "$EVIDENCE_DIR/etcd.csv" & ETCD=$!
trap 'kill "$ETCD" 2>/dev/null; wait "$ETCD"; "$KYRN_ROOT/experiments/etcd.sh" --summary "$EVIDENCE_DIR/etcd.csv" | tee "$EVIDENCE_DIR/etcd.summary" >&2' EXIT
end_on_signals
rc=0; run_group gitops/recovery --interrupt "$rounds" || rc=1
evidence_close "$rc"
exit "$EVIDENCE_STATUS"
