#!/usr/bin/env bash
# Run kubectl against one instance after the same identity checks as every
# other command, holding the instance lock while it runs.
# Usage: INSTANCE=dev scripts/kubectl.sh <kubectl arguments>
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
for arg in "$@"; do
  case $arg in
    --) break ;;
    --kubeconfig | --kubeconfig=* | --context | --context=* | --cluster | --cluster=* | --server | --server=* | -s | -s?* | --user | --user=*)
      die "$arg would bypass the verified connection" ;;
  esac
done
open_instance
KC_TIMEOUT=${KC_TIMEOUT:-0} kc "$@"
