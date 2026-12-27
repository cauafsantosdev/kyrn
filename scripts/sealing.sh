#!/usr/bin/env bash
# Sealed Secrets: the sealing key, the sealed files and their recovery copy.
# All of it is private state. The key pair is made here and not by the controller,
# so that a copy exists before the first secret depends on it.
#   <directory>/tls.key, tls.crt    the only valid key pair
#   <directory>/<ns>.<name>.json    one SealedSecret for each database Secret
# shellcheck disable=SC2154

SEALED_SECRETS=(kyrn-data/postgres-credentials kyrn-data/migrate-database kyrn-app/api-database kyrn-app/worker-database)
sealed_file() { printf '%s' "${1/\//.}.json"; }
offline_kubectl() { KUBECONFIG=/dev/null "$KYRN_BIN/kubectl" "$@"; }
kubeseal() { KUBECONFIG=/dev/null "$KYRN_BIN/kubeseal" "$@"; }

# The database Secrets, made from a directory with the four password files.
database_secret() {  # <namespace/name> <credential directory>
  local d=$2 args=()
  case $1 in
    kyrn-data/postgres-credentials) local r; for r in postgres owner api worker; do args+=("--from-file=$d/$r-password"); done ;;
    kyrn-data/migrate-database) args=("--from-file=password=$d/owner-password") ;;
    kyrn-app/api-database) args=("--from-file=password=$d/api-password") ;;
    kyrn-app/worker-database) args=("--from-file=password=$d/worker-password") ;;
    *) die "unknown Secret: $1" ;;
  esac
  offline_kubectl create secret generic "${1#*/}" -n "${1%/*}" "${args[@]}" --dry-run=client -o json
}

new_sealing_key() {  # <directory>
  (umask 077; openssl req -x509 -newkey rsa:4096 -nodes -days 3650 -subj "/CN=kyrn-sealing-key" \
    -keyout "$1/tls.key" -out "$1/tls.crt" 2>/dev/null)
}
sealing_key_id() { openssl x509 -in "$1/tls.crt" -noout -fingerprint -sha256 | sed 's/.*=//; s/://g' | tr 'A-F' 'a-f' | cut -c1-16; }

seal()   { kubeseal --cert "$1/tls.crt" --scope strict --format json; }  # <directory>; Secret on stdin
unseal() { kubeseal --recovery-unseal --recovery-private-key "$1/tls.key" --format json; }  # <directory>; SealedSecret on stdin
secret_data() { jq -ecS '[.metadata.namespace, .metadata.name, .data]'; }

# Print what is wrong with a sealing directory, nothing if every file opens.
sealing_problem() {  # <directory>
  local s f
  [[ -d $1 && ! -L $1 && -O $1 && $(stat -c %a -- "$1") == 700 ]] || { echo "the directory is missing or unsafe"; return; }
  for f in tls.key tls.crt; do
    [[ -f $1/$f && ! -L $1/$f && -O $1/$f && $(stat -c %a -- "$1/$f") == 600 ]] || { echo "$f is not a private regular file"; return; }
  done
  [[ $(openssl x509 -in "$1/tls.crt" -noout -pubkey 2>/dev/null) == "$(openssl pkey -in "$1/tls.key" -pubout 2>/dev/null)" ]] ||
    { echo "the certificate does not belong to the key"; return; }
  for s in "${SEALED_SECRETS[@]}"; do
    f=$1/$(sealed_file "$s")
    [[ -f $f && ! -L $f && -O $f ]] || { echo "${f##*/} is missing"; return; }
    [[ $(unseal "$1" < "$f" 2>/dev/null | jq -r '"\(.metadata.namespace)/\(.metadata.name)"') == "$s" ]] ||
      { echo "${f##*/} cannot be opened with the key"; return; }
  done
}

# Seal the credentials. A file that already holds the same data stays as it is,
# because sealing never gives the same text twice.
seal_credentials() {  # <sealing directory> <credential directory>
  local s f want have
  for s in "${SEALED_SECRETS[@]}"; do
    f=$1/$(sealed_file "$s")
    want=$(database_secret "$s" "$2" | secret_data)
    have=$([[ ! -f $f ]] || unseal "$1" < "$f" 2>/dev/null | secret_data) || have=''
    [[ $have != "$want" ]] || continue
    (umask 077; database_secret "$s" "$2" | seal "$1" > "$f.new")
    mv -f "$f.new" "$f"
  done
}

# Recover the password files from sealed files, without a cluster.
credentials_from_sealed() {  # <sealing directory> <new credential directory>
  local role value all
  all=$(unseal "$1" < "$1/$(sealed_file kyrn-data/postgres-credentials)")
  for role in postgres owner api worker; do
    value=$(jq -er --arg k "$role-password" '.data[$k]' <<<"$all")
    (umask 077; base64 -d <<<"$value" > "$2/$role-password")
  done
}

# --- recovery copy --------------------------------------------------------------
# It lies outside the instance directory, so that "make down" does not remove it.
recovery_dir() { printf '%s' "$KYRN_STATE_ROOT/recovery/$INSTANCE-${INSTANCE_ID%%-*}"; }

save_recovery() {  # <sealing directory>
  local to new problem; to=$(recovery_dir)
  problem=$(sealing_problem "$1"); [[ -z $problem ]] || die "refusing to save an unusable sealing key: $problem"
  if [[ -d $to ]] && diff -rq "$1" "$to" >/dev/null; then return 0; fi
  (umask 077; mkdir -p "$KYRN_STATE_ROOT/recovery")
  assert_private_dir "$KYRN_STATE_ROOT/recovery"
  new=$(mktemp -d "$KYRN_STATE_ROOT/recovery/.new.XXXXXX")
  cp -p "$1"/tls.key "$1"/tls.crt "$1"/*.json "$new/"
  [[ ! -e $to ]] || mv -T "$to" "$to.replaced-$(date -u +%Y%m%dT%H%M%SZ)"
  mv -T "$new" "$to"
  log "ok    recovery copy of the sealing key saved in ${to/#$HOME/\~}"
}
