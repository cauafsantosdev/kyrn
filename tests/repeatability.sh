#!/usr/bin/env bash
# A6: a second "make up" must not replace, duplicate or lose anything.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
open_instance
test_namespace rep true
kc -n "$TNS" apply -f - >/dev/null <<Y
{apiVersion: v1, kind: PersistentVolumeClaim, metadata: {name: data},
 spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 16Mi}}}}
Y
test_pod holder "$(expected_workers | tail -1)" idle '{"volumes":[{"name":"data","persistentVolumeClaim":{"claimName":"data"}}]}'
check A6 "fixture Pod with a claim is Ready" pods_ready holder
in_pod holder sh -c 'head -c 1048576 /dev/urandom > /data/payload; sync'
payload() { in_pod holder sha256sum /data/payload; }

# Identity, generation and restart count of everything setup manages.
fingerprint() {
  docker ps -aq --no-trunc --filter "label=io.x-k8s.kind.cluster=$CLUSTER" | sort
  local list; list=$(kc get nodes,namespaces,storageclasses,persistentvolumes,apiservices -o json)
  jq -r '.items[]|"\(.kind) \(.metadata.name) \(.metadata.uid)"' <<<"$list" | grep -v ' kyrn-test-' | sort
  kc get deployments,daemonsets,replicasets,secrets,configmaps,serviceaccounts -A -o json |
    jq -r '.items[]|select(.metadata.namespace|startswith("kyrn-test-")|not)|"\(.kind) \(.metadata.namespace)/\(.metadata.name) \(.metadata.uid) \(.metadata.generation // 0)"' | sort
  kc get pods -A -o json | jq -r --arg t "$TNS" '.items[]|select((.metadata.namespace|startswith("kyrn-test-")|not) or .metadata.namespace==$t)
    |"Pod \(.metadata.namespace)/\(.metadata.name) \(.metadata.uid) restarts=\([.status.containerStatuses[]?.restartCount]|add)"' | sort
}
# Every job, attempt and result, reduced to one digest.
records() {
  [[ -n $STACK ]] || { echo none; return 0; }
  kc -n kyrn-data exec postgres-0 -c postgres -- psql -X -At -U postgres -d kyrn -c "SELECT * FROM jobs ORDER BY id" \
    -c "SELECT * FROM job_attempts ORDER BY job_id, attempt" -c "SELECT * FROM job_results ORDER BY job_id" | { tee >(wc -l >&2) | sha256sum; } 2>&1 | xargs
}
BEFORE=$(fingerprint) SUM=$(payload) RECORDS=$(records)
check A6 "live state matches the desired state" "$KYRN_ROOT/scripts/diff.sh"
again() { local out; out=$("$KYRN_ROOT/bootstrap/up.sh" 2>&1) || { echo "$out"; return 1; }; tail -1 <<<"$out"; }
check A6 "second setup succeeds" again
DEPLOY=deploy; [[ $STACK != gitops ]] || DEPLOY=gitops
redeploy() { local out; out=$("$KYRN_ROOT/bootstrap/$DEPLOY.sh" 2>&1) || { echo "$out"; return 1; }; tail -1 <<<"$out"; }
[[ -z $STACK ]] || check B7 "second deployment succeeds" redeploy
same() { local now; now=$(fingerprint); if ! diff <(echo "$BEFORE") <(echo "$now"); then return 1; fi; echo "$(wc -l <<<"$now") identities unchanged"; }
check A6 "no replacement, duplicate or restart" same
check A6 "claim contents unchanged" equals "$(payload)" "$SUM"
[[ -z $STACK ]] || check B7 "database records unchanged" equals "$(records)" "$RECORDS"
check A6 "no drift after the second setup" "$KYRN_ROOT/scripts/diff.sh"

kc label storageclass kyrn-local kyrn.local/drift-control=x >/dev/null
kc -n kyrn-storage set env deployment/local-path-provisioner KYRN_DRIFT=1 >/dev/null
kc -n kyrn-storage scale deployment/local-path-provisioner --replicas=2 >/dev/null
check A6 "control: a changed replica count is reported as exactly that drift" drift_is Deployment/local-path-provisioner replicas
kc label storageclass kyrn-local kyrn.local/drift-control- >/dev/null
kc -n kyrn-storage set env deployment/local-path-provisioner KYRN_DRIFT- >/dev/null
kc -n kyrn-storage scale deployment/local-path-provisioner --replicas=1 >/dev/null
rollout kyrn-storage deployment/local-path-provisioner

# Tampered copies of the private state must not reach the cluster.
COPY=$(mktemp -d); mkdir -m 700 "$COPY/instances"
tampered() {  # <file> <sed expression> <expected message>
  local out
  # Control: the untouched copy is accepted, so the change is what is refused.
  rm -rf "${COPY:?}/instances/$INSTANCE"; cp -a "$STATE_DIR" "$COPY/instances/"
  KYRN_STATE_HOME=$COPY "$KYRN_ROOT/scripts/status.sh" >/dev/null 2>&1 || { echo "an exact copy was refused"; return 1; }
  rm -rf "${COPY:?}/instances/$INSTANCE"; cp -a "$STATE_DIR" "$COPY/instances/"
  sed -i "$2" "$COPY/instances/$INSTANCE/$1"
  if out=$(KYRN_STATE_HOME=$COPY "$KYRN_ROOT/scripts/status.sh" 2>&1); then echo "accepted tampered $1"; return 1; fi
  grep -F "$3" <<<"$out"
}
check A6 "wrong API endpoint is refused" tampered kubeconfig 's#https://127.0.0.1:[0-9]*#https://127.0.0.1:1#' "is not the owned control plane"
check A6 "wrong instance ID is refused" tampered instance.env "s/^INSTANCE_ID=.*/INSTANCE_ID=$(< /proc/sys/kernel/random/uuid)/" "does not carry this instance ID"
check A6 "wrong cluster UID is refused" tampered instance.env 's/^KUBE_SYSTEM_UID=.*/KUBE_SYSTEM_UID=00000000-0000-0000-0000-000000000000/' "cluster identity does not match"
rm -rf "$COPY"
