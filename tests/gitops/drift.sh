#!/usr/bin/env bash
# C6 (EXP-08): a changed field returns to the value in Git within five minutes, and
# the replica count of an autoscaler is left alone although Argo CD keeps the rest of
# the same Deployment.
# shellcheck source=tests/gitops/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
APP=kyrn-app
trap 'rc=$?; remove_test_apps; exit "$rc"' EXIT
field() { kc -n $APP get deployment "$1" -o jsonpath='{.spec.revisionHistoryLimit}'; }
change() { kc -n $APP patch deployment "$1" --type=merge -p '{"spec":{"revisionHistoryLimit":7}}' >/dev/null; equals "$(kc -n $APP get deployment "$1" --show-managed-fields -o json | jq -r '[.metadata.managedFields[]|select(.manager=="kubectl-patch")]|length')" 1; }

want=$(field worker) images_before=$(images)
t0=$(mono_ms)
check C6 "control: a field of the worker is changed by hand" change worker
healed() { equals "$(field "$1")" "$2"; }
check C6 "Argo CD restores the value from Git within 300 s" eventually 300 healed worker "$want"
measured C6 "$t0" "manual change to restored field"
check C6 "no other field of the workload changed" equals "$(images | sed -E 's/worker [0-9]+/worker N/')" "$(sed -E 's/worker [0-9]+/worker N/' <<<"$images_before")"

# The Pods of this service never become Ready, because the database does not accept
# their identity. Neither the autoscaler minimum nor the synchronization needs that.
service=$(git_source charts/http-service | jq -c --arg r "$ID_IMAGE" --arg d "${IMAGE_PUBLISHED#*@}" '.helm={releaseName:"kyrn-test-hpa",valuesObject:{
  image:{repository:$r,digest:$d},command:["/usr/local/bin/api"],autoscaling:{enabled:true,minReplicas:2,maxReplicas:3},
  env:{KYRN_DB_HOST:"postgres.kyrn-data.svc.cluster.local",KYRN_DB_USER:"kyrn_api",KYRN_DB_PASSWORD_FILE:"/run/secrets/database/password"},
  secretMounts:[{secretName:"api-database",mountPath:"/run/secrets/database"}]}}')
test_app hpa reference $APP "$service"
check C6 "control: a disposable service with an autoscaler is synchronized" eventually 180 test_app_synced hpa
name=$(kc -n $APP get hpa -o json | jq -er '[.items[].spec.scaleTargetRef.name]|if length==1 then .[0] else error("not exactly one autoscaler") end')
replicas() { kc -n $APP get deployment "$name" -o jsonpath='{.spec.replicas}'; }
replicas_are() { equals "$(replicas)" "$1"; }
check C6 "the autoscaler raises the replicas from 1 to its minimum" eventually 90 replicas_are 2
generation=$(kc -n $APP get deployment "$name" -o jsonpath='{.metadata.generation}')
check C6 "control: another field of the same Deployment is changed by hand" change "$name"
check C6 "Argo CD restores that field" eventually 300 healed "$name" "$want"
check C6 "and leaves the replicas of the autoscaler alone" replicas_are 2
compared() { local at; at=$(test_app_json hpa | jq -r .status.reconciledAt); [[ $at > $1 ]] && echo "compared again at $at"; }
at=$(test_app_json hpa | jq -r .status.reconciledAt)
sleep 1.1   # that time has full seconds, and a comparison takes less than one
kc -n argocd annotate applications.argoproj.io "kyrn-test-$RUN-hpa" argocd.argoproj.io/refresh=hard --overwrite >/dev/null
check C6 "a further full comparison takes place" eventually 90 compared "$at"
check C6 "it reports no drift" test_app_synced hpa
check C6 "the replicas are still those of the autoscaler" replicas_are 2
check C6 "only the two changes of that field touched the Deployment" equals "$(kc -n $APP get deployment "$name" -o jsonpath='{.metadata.generation}')" $((generation + 2))
