#!/usr/bin/env bash
# Show one instance without changing it.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
view_instance
cat <<OUT
instance    $INSTANCE ($PROFILE), created $CREATED_AT
identity    $INSTANCE_ID
gateway     http://127.0.0.1:$HTTP_PORT
kubeconfig  $KCFG

OUT
kc get nodes
echo
kc get pods -A
echo
kc get pvc -A
if [[ $STACK == gitops ]]; then
  echo
  kc -n argocd get applications.argoproj.io
fi
if [[ -n $STACK ]]; then
  echo
  kc get gateway,httproute -A
  printf '\nTry it:\n  curl http://api.kyrn.localhost:%s/version\n' "$HTTP_PORT"
fi
printf '\nInspect it, with the same identity checks as every other command:\n  INSTANCE=%s scripts/kubectl.sh get pods -A\n' "$INSTANCE"
