#!/usr/bin/env bash
# B1: Go unit tests and integration tests against a disposable PostgreSQL.
# Requires Go; everything else comes from pinned images. The servers live in
# memory and listen on loopback only. A failure, Ctrl-C, SIGTERM or a closed terminal
# (SIGHUP) removes them and the private directory. SIGKILL cannot be handled: a started
# server still ends by itself after 30 minutes, but the directory with the synthetic
# passwords and a container that was created and not started remain. See
# docs/operations.md.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
require_cmd go docker
require_local_docker
umask 077
RUN=$(openssl rand -hex 16) WORK=$(mktemp -d)
export GOFLAGS=-mod=readonly
cleanup() {
  local rc=$? cid ids lock
  trap '' HUP INT TERM
  # Wait for a creation that is still under way, and keep the lock so that none begins.
  { exec {lock}>> "$WORK/creating" && flock -w 60 "$lock"; } || rc=1
  # Found by the random ID of this run, so that a container is also removed when
  # the interruption came between its creation and the next line. The Docker client
  # reacts to signals even if they are ignored here. Its own session keeps a repeated
  # Ctrl-C from ending the cleanup.
  ids=$(setsid -w docker ps -aq --no-trunc --filter "label=$LABEL_PREFIX/test-run=$RUN") || rc=1
  for cid in $ids; do setsid -w docker rm -f -v "$cid" >/dev/null || rc=1; done
  rm -rf -- "$WORK"
  exit "$rc"
}
trap cleanup EXIT
# Without a terminal there is nobody to tell, and writing to it could fail.
trap 'trap "" HUP INT TERM; exit 129' HUP
SECRETS=$WORK/secrets ROLES=(postgres owner api worker)
mkdir "$SECRETS"
for role in "${ROLES[@]}"; do openssl rand -hex 24 | tr -d '\n' > "$SECRETS/$role-password"; done

# new_container <docker arguments...>: docker create or docker run. The daemon completes
# a creation even if its client dies, possibly after the cleanup has looked. A signal to
# the process group therefore does not reach the client, and the cleanup waits for it.
# A client that gets the lock only after the cleanup finds no credentials and creates
# nothing.
new_container() (
  trap '' HUP INT TERM
  # shellcheck disable=SC2016  # expanded by the inner shell
  exec setsid -w flock -s "$WORK/creating" sh -c '[ -d "$0" ] && exec docker "$@"' "$SECRETS" "$@"
)

# start_server <name> <postgres arguments...>: sets CID and ADDR.
# Credentials are copied into the stopped container as files of the PostgreSQL
# account with mode 0400. On the host they never leave the private directory.
start_server() {
  local name=$1; shift
  CID=$(new_container create --rm --name "kyrn-test-$name-${RUN:0:8}" --label "$LABEL_PREFIX/test-run=$RUN" --memory 512m \
    --user 999:999 --cap-drop ALL --security-opt no-new-privileges -p 127.0.0.1::5432 --tmpfs /var/lib/postgresql:uid=999,gid=999,mode=0700 \
    -e "POSTGRES_DB=kyrn_test_$RUN" -e POSTGRES_PASSWORD_FILE=/run/secrets/kyrn/postgres-password \
    -e POSTGRES_INITDB_ARGS=--auth-host=scram-sha-256 --entrypoint timeout "$IMAGE_POSTGRES" -k 10 1800 docker-entrypoint.sh postgres "$@")
  tar -C "$SECRETS" --owner=999 --group=999 --mode=0400 --transform='s,^,secrets/kyrn/,' -cf - "${ROLES[@]/%/-password}" | docker cp - "$CID:/run" >/dev/null
  tar -C "$KYRN_ROOT/charts/reference-backend/files" --owner=0 --group=0 --mode=0555 -cf - init-roles.sh |
    docker cp - "$CID:/docker-entrypoint-initdb.d" >/dev/null
  docker start "$CID" >/dev/null
  ADDR=$(docker port "$CID" 5432/tcp)
}
# Initialization runs a temporary server without TCP, so probe over TCP.
pg_ready() { docker exec "$1" pg_isready -q -h 127.0.0.1 -U postgres; }
sql() { docker exec -i "$1" psql -X -At -v ON_ERROR_STOP=1 -U postgres -d "kyrn_test_$RUN"; }

cd "$KYRN_ROOT/apps/reference"
LOGS=${EVIDENCE_DIR:-$WORK}
# go_tests <log name> <arguments...>: complete output to the log, one record per test.
go_tests() {
  local log=$LOGS/$1.log rc=0 t; shift
  go test -race -count=1 -v "$@" > "$log" 2>&1 || rc=$?
  t=$(grep -cE '^ *--- PASS' "$log" || true)
  if ((rc != 0)); then grep -E '^ *--- FAIL|^FAIL|^panic|^ +[a-z_]+\.go:|refusing' "$log" | sed -n 1,40p; return "$rc"; fi
  ((t > 0)) || { echo "no test ran"; return 1; }
  echo "$t tests and subtests passed"
}
each_test() {  # <log name>
  local line
  while read -r line; do
    [[ $line =~ ^---\ (PASS|SKIP):\ ([^ ]+)\ \(([0-9]+)\.([0-9]{2})s\)$ ]] || continue
    record B1 "${BASH_REMATCH[1]}" $((10#${BASH_REMATCH[3]}${BASH_REMATCH[4]} * 10)) "$1: ${BASH_REMATCH[2]}" 2>/dev/null
  done < "$LOGS/$1.log"
}
formatted() { equals "$(gofmt -l .)" ""; }
modules() { go mod verify && go mod tidy -diff; }
vet() { go vet ./... && go vet -tags integration ./... && echo "no findings"; }
check B1 "sources are formatted" formatted
check B1 "module checksums verify and go.mod is tidy" modules
check B1 "Go toolchain" go env GOVERSION
check B1 "go vet" vet
check B1 "unit tests with the race detector" go_tests unit ./...
each_test unit

start_server main -c "kyrn.test_run=$RUN"
MAIN=$CID MAIN_ADDR=$ADDR
check B1 "disposable PostgreSQL accepts connections" eventually 60 pg_ready "$MAIN"

# --- credentials ----------------------------------------------------------------
host_private() {
  local f
  equals "$(stat -c '%a %u' "$WORK" "$SECRETS" | sort -u)" "700 $(id -u)" >/dev/null
  for f in "$SECRETS"/*; do equals "$(stat -c '%a %u' "$f")" "600 $(id -u)" >/dev/null; done
  equals "$(for f in "$SECRETS"/*; do sha256sum < "$f"; done | sort -u | wc -l)" 4 >/dev/null
  echo "directory 700, files 600, 4 distinct passwords"
}
# as_uid <uid> <shell command>: an unprivileged process of that UID sees the host directory at /s.
as_uid() {
  new_container run --rm --network none --user "$1" --cap-drop ALL --security-opt no-new-privileges --label "$LABEL_PREFIX/test-run=$RUN" \
    -v "$SECRETS:/s:ro" --entrypoint sh "$IMAGE_POSTGRES" -c "$2" 2>&1
}
host_denied() {
  local out rc=0
  equals "$(as_uid "$(id -u)" 'test -r /s/api-password && echo readable')" readable >/dev/null || return 1
  out=$(as_uid 65534 'cat /s/api-password >/dev/null') || rc=$?
  [[ $rc -ne 0 && $out == *"Permission denied"* ]] && echo "UID 65534 is denied; control: the owner can read"
}
server_private() {
  local out rc=0
  equals "$(docker exec "$MAIN" sh -c 'cd /run/secrets/kyrn && stat -c "%a %u" * | sort -u && test -r owner-password && id -u' | paste -sd' ')" "400 999 999" >/dev/null || return 1
  out=$(docker exec -u 65534 "$MAIN" cat /run/secrets/kyrn/owner-password 2>&1 >/dev/null) || rc=$?
  [[ $rc -ne 0 && $out == *"Permission denied"* ]] && echo "readable only by the PostgreSQL account"
}
no_leak() {
  local f source
  for f in "$SECRETS"/*; do cat "$f"; echo; done > "$WORK/patterns"
  docker inspect "$MAIN" > "$WORK/seen-inspect"; docker logs "$MAIN" > "$WORK/seen-logs" 2>&1
  docker top "$MAIN" -eo pid,args > "$WORK/seen-arguments"
  for source in inspect logs arguments; do
    [[ -s $WORK/seen-$source ]] || { echo "nothing captured from $source"; return 1; }
    if grep -qFf "$WORK/patterns" "$WORK/seen-$source"; then echo "a password appears in $source"; return 1; fi
  done
  # The control proves that the comparison would find one.
  cat "$SECRETS/api-password" >> "$WORK/seen-logs"; grep -qFf "$WORK/patterns" "$WORK/seen-logs" || return 1
  rm -f "$WORK"/seen-* "$WORK/patterns"
  echo "no password in container metadata, logs or process arguments"
}
own_password() {
  local role other out
  for role in owner api worker; do for other in owner api worker; do
    # shellcheck disable=SC2016  # expanded in the container
    out=$(docker exec "$MAIN" sh -c 'PGPASSWORD=$(cat "/run/secrets/kyrn/$2-password") psql -X -At -h 127.0.0.1 -U "kyrn_$1" -d "$3" -c "SELECT 1"' - "$role" "$other" "kyrn_test_$RUN" 2>&1) || true
    if [[ $role == "$other" ]]; then equals "$out" 1 >/dev/null; else [[ $out == *"password authentication failed"* ]]; fi || { echo "$role with the password of $other: $out"; return 1; }
  done; done
  echo "every role accepts its own password only"
}
check B1 "credentials are private on the host" host_private
check B1 "another account cannot read them on the host" host_denied
check B1 "another account cannot read them in the server" server_private
check B1 "credentials leave no trace in metadata, logs or arguments" no_leak
check B1 "roles have separate passwords" own_password

# --- the suite refuses every server that is not its own ----------------------------
# Decoys carry data with the names that the tests truncate and drop.
decoy() {  # <name> <postgres arguments...>
  start_server "$1" -c autovacuum=off "${@:2}"
  eventually 60 pg_ready "$CID" >/dev/null
  sql "$CID" >/dev/null <<'SQL'
SET ROLE kyrn_owner;
CREATE TABLE jobs (id int, note text); CREATE TABLE job_attempts (id int); CREATE TABLE job_results (id int);
CREATE SCHEMA migration_test; CREATE TABLE migration_test.keep (note text);
INSERT INTO jobs SELECT i, 'sentinel ' || i FROM generate_series(1, 100) i; INSERT INTO job_results VALUES (1);
INSERT INTO migration_test.keep VALUES ('sentinel');
SQL
}
# Contents, and the next transaction ID: it moves with any write whatsoever.
state_of() {
  docker exec "$1" pg_dump -U postgres --inserts "kyrn_test_$RUN" | grep -vE '^\\(un)?restrict ' | sha256sum
  sql "$1" <<<'SELECT pg_snapshot_xmax(pg_current_snapshot())'
}
suite() { KYRN_TEST_ADDR=$1 KYRN_TEST_RUN=$2 KYRN_TEST_SECRETS=$SECRETS go test -count=1 -tags integration ./internal/store; }
untouched() {  # <container> <address> <expected reason>
  local before after out
  before=$(state_of "$1"); [[ $(wc -l <<<"$before") == 2 ]] || return 1
  out=$(refuses "refusing to run integration tests: $3" suite "$2" "$RUN") || { echo "$out"; return 1; }
  after=$(state_of "$1")
  equals "$after" "$before" >/dev/null && echo "$out; contents and transaction counter unchanged"
}
decoy unmarked; check B1 "direct go test refuses a server without a marker" untouched "$CID" "$ADDR" "the server carries no ownership marker"
decoy foreign -c "kyrn.test_run=$(openssl rand -hex 16)"
check B1 "direct go test refuses the server of another run" untouched "$CID" "$ADDR" "the server belongs to another test run"
check B1 "direct go test refuses to run without a target" refuses "KYRN_TEST_ADDR must be a loopback address" go test -count=1 -tags integration ./internal/store
check B1 "direct go test refuses a remote address" refuses "KYRN_TEST_ADDR must be a loopback address" suite 192.0.2.1:5432 "$RUN"

export KYRN_TEST_ADDR=$MAIN_ADDR KYRN_TEST_RUN=$RUN KYRN_TEST_SECRETS=$SECRETS
check B1 "integration tests with the race detector" go_tests integration -tags integration ./internal/store
each_test integration
check B1 "a used database is refused as well" untouched "$MAIN" "$MAIN_ADDR" "the database is not empty"
