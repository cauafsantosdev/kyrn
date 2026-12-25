#!/usr/bin/env bash
# Restore the local database credentials of an instance from its cluster.
# Changes only files in the private state, and only after the running database
# has accepted every password. Replaced files are kept next to the new ones.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
# shellcheck source=bootstrap/workload.sh
source "$KYRN_ROOT/bootstrap/workload.sh"
open_instance
d=$STATE_DIR/credentials

theirs=$(cluster_credentials) || die "the cluster has no usable Secret kyrn-data/postgres-credentials; see docs/operations.md"
new=$(mktemp -d "$STATE_DIR/.credentials.XXXXXX")
trap 'rc=$?; rm -rf -- "$new"; exit "$rc"' EXIT
for role in "${CREDENTIAL_ROLES[@]}"; do
  value=$(awk -v k="$role-password" '$1 == k {print $2}' <<<"$theirs")
  (umask 077; base64 -d <<<"$value" > "$new/$role-password")
done
problem=$(credential_problem "$new")
[[ -z $problem ]] || die "the Secret in the cluster is unusable: $problem"

# The password travels on standard input, never as an argument.
accepted() {
  # shellcheck disable=SC2016  # expanded by the shell in the Pod
  kc -n kyrn-data exec -i postgres-0 -c postgres -- sh -c 'read -r PGPASSWORD; export PGPASSWORD
    exec psql -X -At -h 127.0.0.1 -U "$1" -d kyrn -c "SELECT 1"' - "$1" 2>/dev/null
}
for role in "${CREDENTIAL_ROLES[@]}"; do
  user=kyrn_$role; [[ $role != postgres ]] || user=postgres
  answer=$({ cat "$new/$role-password"; echo; } | accepted "$user") || true
  [[ $answer == 1 ]] || die "the database does not accept the password of $user from the cluster; nothing was changed"
done

current=$(credential_problem "$d")
if [[ -z $current && $(local_credentials "$d") == $(local_credentials "$new") ]]; then
  log "local credentials are complete and correct; nothing to do"
  exit 0
fi
if [[ -e $d || -L $d ]]; then
  kept=$d.replaced-$(date -u +%Y%m%dT%H%M%SZ)
  mv -T "$d" "$kept"
  log "previous files kept in ${kept##*/}"
fi
mv -T "$new" "$d"
trap - EXIT
log "local credentials restored and verified against the database"
