#!/usr/bin/env bash
# Print the identity of every Docker object, of the default kubeconfig and the
# presence of ~/.kube, as they were before a run. "compare" fails if any of them changed or vanished.
# Usage: snapshot.sh save <file> | snapshot.sh compare <file>
set -Eeuo pipefail
take() {
  docker ps -aq --no-trunc | xargs -r docker inspect -f 'container {{.Id}} {{.State.StartedAt}} {{.RestartCount}} {{json .HostConfig.PortBindings}}'
  docker volume ls -q | sed 's/^/volume /'
  docker network ls -q --no-trunc | xargs -r docker network inspect -f 'network {{.Id}} {{.Name}}'
  docker images -aq --no-trunc | sort -u | sed 's/^/image /'
  if [[ -f $HOME/.kube/config ]]; then echo "kubeconfig $(sha256sum < "$HOME/.kube/config")"; else echo "kubeconfig absent"; fi
  if [[ -e $HOME/.kube ]]; then echo "kube-directory present"; else echo "kube-directory absent"; fi
}
case $1 in
  save) take | LC_ALL=C sort > "$2" ;;
  compare)
    now=$(mktemp); trap 'rm -f "$now"' EXIT
    take | LC_ALL=C sort > "$now"
    missing=$(LC_ALL=C comm -23 "$2" "$now")
    [[ -z $missing ]] || { echo "changed or missing:"; echo "$missing"; exit 1; }
    added=$(LC_ALL=C comm -13 "$2" "$now" | grep -vE '^image ' || true)
    [[ -z $added ]] || { echo "left behind:"; echo "$added"; exit 1; }
    echo "$(wc -l < "$2") prior objects unchanged, nothing left behind" ;;
  *) exit 2 ;;
esac
