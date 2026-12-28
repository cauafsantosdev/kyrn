#!/usr/bin/env bash
# B2: tests of the tests. A negative check may only pass for the intended
# reason, so every classifier is shown broken tools, unreachable servers,
# timeouts and empty answers. Needs no cluster.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
W=$(mktemp -d) PIDS=()
cleanup() { local rc=$? p; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done; rm -rf -- "$W"; exit "$rc"; }
trap cleanup EXIT
fails_with() { refuses "$@"; }
returns() { local rc=0 out; out=$("${@:2}" 2>&1) || rc=$?; equals "$rc" "$1" >/dev/null || { echo "status $rc: $out"; return 1; }; echo "status $rc: $out"; }
# script <name> <body>: a small executable
script() { printf '#!/usr/bin/env bash\n%s\n' "$2" > "$W/$1"; chmod +x "$W/$1"; }

# --- absence of an object ------------------------------------------------------
# shellcheck disable=SC2034  # read by kc
KCFG=/dev/null KCTX=none KYRN_BIN=$W
answers() { script kubectl "echo '$2' >&2; exit $1"; }
answers 1 'Error from server (NotFound): persistentvolumes "pv-1" not found'; check B2 "M04 control: NotFound from the server is absence" returns 0 absent pv pv-1
for message in 'Unable to connect to the server: dial tcp 127.0.0.1:1: connect: connection refused' 'Unable to connect to the server: net/http: request canceled (Client.Timeout exceeded)' \
  'error: You must be logged in to the server (Unauthorized)' 'Error from server (Forbidden): persistentvolumes "pv-1" is forbidden' \
  'error: the server doesn'\''"'\''"'\''t have a resource type "pv"' 'Error from server (NotFound): the server could not find the requested resource' ''; do
  answers 1 "$message"; check B2 "M04: '${message:0:70}' is not absence" returns 2 absent pv pv-1
done
script kubectl 'echo persistentvolume/pv-1'; check B2 "M04: an existing object is not absent" returns 1 absent pv pv-1
script kubectl ''; check B2 "M04: an empty successful answer is not absence" returns 1 absent pv pv-1
rm "$W/kubectl"; check B2 "M04: a missing tool is not absence" returns 2 absent pv pv-1

# --- drift --------------------------------------------------------------------
D='diff -u -N /tmp/LIVE-1/apps.v1.Deployment.kyrn-storage.local-path-provisioner /tmp/MERGED-1/apps.v1.Deployment.kyrn-storage.local-path-provisioner'
O='diff -u -N /tmp/LIVE-1/apps.v1.Deployment.kyrn-storage.other /tmp/MERGED-1/apps.v1.Deployment.kyrn-storage.other'
CHANGE='-  replicas: 2
+  replicas: 1'
drifts() { script diff "cat <<'X'
$2
X
exit $1"; }
intended() { DIFF=$W/diff drift_is Deployment/local-path-provisioner replicas; }
drifts 1 "$D"$'\n'"$CHANGE"; check B2 "M04 control: the intended change is recognized" intended
drifts 0 ""; check B2 "M04: no drift does not pass" fails_with "status 0 instead of 1" intended
drifts 2 "$D"$'\n'"$CHANGE"; check B2 "M04: a failed comparison does not pass" fails_with "status 2 instead of 1" intended
drifts 1 ""; check B2 "M04: an empty difference does not pass" fails_with "no change of replicas" intended
drifts 1 "$O"$'\n'"$CHANGE"; check B2 "M04: the same change of another object does not pass" fails_with "no change of replicas" intended
drifts 1 "$D"$'\n-  image: a\n+  image: b'; check B2 "M04: another change of the object does not pass" fails_with "no change of replicas" intended
rm "$W/diff"; check B2 "M04: a missing tool does not pass" fails_with "status 127 instead of 1" intended

# --- certificate verification -----------------------------------------------------
cd "$W"
ca() { openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$1.key" -out "$1.crt" -days 2 -subj "/CN=$1" 2>/dev/null; }
leaf() {  # <name> <ca> <not after>
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$1.key" -out "$1.csr" -subj "/CN=$1" 2>/dev/null
  openssl x509 -req -in "$1.csr" -CA "$2.crt" -CAkey "$2.key" -out "$1.crt" -not_before 20200101000000Z -not_after "$3" -extfile <(echo subjectAltName=IP:127.0.0.1) 2>/dev/null
}
ca right; ca wrong; leaf good right 20990101000000Z; leaf expired right 20200201000000Z
port_of() {  # wait until the server says where it listens
  local p; p=$(sed -n 's/^ACCEPT 127.0.0.1:\([0-9]*\)$/\1/p' "$1.log"); [[ -n $p ]] && echo "$p"
}
# -www: without it the server hangs up as soon as its own standard input ends.
serve() { openssl s_server -www -accept 127.0.0.1:0 -cert "$1.crt" -key "$1.key" > "$1.log" 2>&1 & PIDS+=($!); PORT=$(eventually 10 port_of "$1"); }
outcome() { local o; o=$(tls_outcome "${@:2}"); [[ $o == "$1"* ]] || { echo "outcome: $o"; return 1; }; echo "$o"; }
serve good; GOOD=$PORT; serve expired; EXPIRED=$PORT
check B2 "M04 control: the right CA verifies" outcome OK "127.0.0.1:$GOOD" right.crt 127.0.0.1
check B2 "M04 control: an unrelated CA is UNTRUSTED" outcome UNTRUSTED "127.0.0.1:$GOOD" wrong.crt 127.0.0.1
check B2 "M04: an expired certificate is another error" outcome "ERROR" "127.0.0.1:$EXPIRED" right.crt 127.0.0.1
check B2 "M04: a wrong address is another error" outcome "ERROR" "127.0.0.1:$GOOD" right.crt 127.0.0.2
check B2 "M04: a missing CA file is another error" outcome "ERROR" "127.0.0.1:$GOOD" none.crt 127.0.0.1
check B2 "M04: a refused connection is another error" outcome "ERROR" 127.0.0.1:1 wrong.crt 127.0.0.1
openssl s_server -accept 127.0.0.1:0 -nocert > none.log 2>&1 & PIDS+=($!); NONE=$(eventually 10 port_of none)
check B2 "M04: a handshake without a certificate is another error" outcome "ERROR" "127.0.0.1:$NONE" right.crt 127.0.0.1
kill -STOP "${PIDS[0]}"; check B2 "M04: a timeout is another error" outcome "ERROR(124)" "127.0.0.1:$GOOD" wrong.crt 127.0.0.1; kill -CONT "${PIDS[0]}"
cd "$KYRN_ROOT"

# --- values, restarts and the assertion helper itself ---------------------------------
HEX='^[0-9a-f]{4}$'
check B2 "M04 control: a real difference is detected" differs 00ff "$HEX" 00fe
check B2 "M04: an unchanged value does not pass" fails_with "the change was not detected" differs 00ff "$HEX" 00ff
check B2 "M04: an empty value does not pass" fails_with "no usable observation" differs "" "$HEX" 00ff
check B2 "M04: an error message does not pass as a value" fails_with "no usable observation" differs "command failed" "$HEX" 00ff
check B2 "M08 control: unchanged restart counts, one Pod replaced" restarts_unchanged $'a 0\nb 2' $'b 2\nc 0'
check B2 "M08: a restart hidden by a replacement is found" fails_with "Pod c restarted" restarts_unchanged $'a 1\nb 2' $'b 2\nc 1'
check B2 "M08: missing observations do not pass" fails_with "no Pods observed" restarts_unchanged "a 0" ""
recorded() {  # <expected status> <shell text>: in a process of its own, like a real group
  local rc=0; : > "$W/r.jsonl"
  script group "source '$KYRN_ROOT/tests/lib.sh'
probe() { $2; }
check X probe probe; echo reached >> '$W/r.jsonl.after'"
  rm -f "$W/r.jsonl.after"
  EVIDENCE_FILE=$W/r.jsonl "$W/group" >/dev/null 2>&1 || rc=$?
  equals "$(jq -r .status "$W/r.jsonl") $rc $([[ -e $W/r.jsonl.after ]] && echo continued || echo ended)" "$1"
}
check B2 "control: a passing check is recorded as PASS" recorded "PASS 0 continued" true
check B2 "a failure in the middle of a check is a failure" recorded "FAIL 1 ended" "false; echo hidden"
check B2 "an inconclusive check ends its group" recorded "INCONCLUSIVE 1 ended" "return $INCONCLUSIVE"

# --- open-loop prober ------------------------------------------------------------
prober=$KYRN_ROOT/tests/workload/prober.sh
sample() {  # <name> <seconds> <command>: run the prober and end it regularly
  "$prober" run "$W/$1" 100 bash -c "$3" & local p=$!
  sleep "$2"; kill -TERM "$p"; wait "$p"
}
summary() { "$prober" summary "$W/$1" 100; }
healthy() { sample ok 1.5 'echo 200'; summary ok | grep -E '^1[2-6] requests in .* 0 failed in 0 window'; }
check B2 "M08 control: uninterrupted service" healthy
outage() {
  sample outage 3 "s=\$(cut -d' ' -f1 /proc/uptime); [[ -e '$W/t0' ]] || echo \$s > '$W/t0'; awk -v s=\$s -v t=\$(cat '$W/t0') 'BEGIN{d=s-t; print (d>=1 && d<2) ? 503 : 200}'"
  local out; out=$(summary outage); [[ $out =~ ,\ ([0-9]+)\ failed\ in\ 1\ window\(s\),\ longest\ ([0-9]+)\ ms ]] || { echo "$out"; return 1; }
  ((BASH_REMATCH[1] >= 8 && BASH_REMATCH[1] <= 12 && BASH_REMATCH[2] >= 800 && BASH_REMATCH[2] <= 1200)) && echo "$out"
}
check B2 "M08: one second of failure is counted and measured" outage
slow() { sample slow 1.5 'sleep 1; echo 200'; summary slow | grep -E '^1[2-6] requests .*slowest answer 1[0-9]{3} ms'; }
check B2 "M08: slow answers do not reduce the number of requests" slow
empty_status() { sample none 1 'exit 7'; summary none | grep -E 'status error: [0-9]+'; }
check B2 "M08: a request without any status is a failure" empty_status
inconclusive() { returns "$INCONCLUSIVE" summary "$1"; }
killed() { "$prober" run "$W/killed" 100 echo 200 & local p=$!; sleep 1; kill -KILL "$p"; wait "$p" || true; inconclusive killed; }
check B2 "M08: a killed prober is inconclusive" killed
paused() { "$prober" run "$W/paused" 100 echo 200 & local p=$!; sleep 0.6; kill -STOP "$p"; sleep 1.2; kill -CONT "$p"; sleep 0.4; kill -TERM "$p"; wait "$p"; inconclusive paused; }
check B2 "M08: a gap in the requests is inconclusive" paused
tampered() { sed "$1" "$W/ok" > "$W/tampered"; inconclusive tampered; }
check B2 "M08: a missing result is inconclusive" tampered '/^result 3 /d'
check B2 "M08: a missing request is inconclusive" tampered '/^start 5 /d'
: > "$W/nothing"; check B2 "M08: no samples are inconclusive" inconclusive nothing

# --- evidence ------------------------------------------------------------------
copy=$W/copy; mkdir -p "$copy/tests" "$copy/scripts"
cp "$KYRN_ROOT/versions.env" "$copy/"; cp "$KYRN_ROOT"/scripts/{lib,source-files}.sh "$copy/scripts/"; cp "$KYRN_ROOT"/tests/{run,evidence,lib}.sh "$copy/tests/"
# shellcheck disable=SC2016  # expanded by the generated scripts
for g in good bad; do printf '#!/usr/bin/env bash\nsource "$(dirname -- "$0")/lib.sh"\ncheck X "%s" %s\n' $g "$([[ $g == good ]] && echo true || echo false)" > "$copy/tests/$g.sh"; done
chmod +x "$copy"/tests/*.sh
run_groups() {  # <expected status> <expected summary> <group...>
  local rc=0; rm -rf "$W/ev"
  env -u EVIDENCE_RUN -u EVIDENCE_FILE -u EVIDENCE_GROUP EVIDENCE_DIR="$W/ev" KYRN_STATE_HOME="$W/st/kyrn" "$copy/tests/run.sh" "${@:3}" >/dev/null 2>&1 || rc=$?
  equals "$rc $(jq -r '"\(.exit_status) \(.summary) \(.sources_unchanged)"' "$W/ev/run.json")" "$1 $1 $2 true"
  equals "$(jq -r .run "$W/ev/results.jsonl" | sort -u)" "$(jq -r .run "$W/ev/run.json")" >/dev/null
}
check B2 "M10 control: a passing run" run_groups 0 "PASS=1" good
check B2 "M10: an early failure is not hidden by a later success" run_groups 1 "FAIL=1 PASS=1" bad good
check B2 "M10: a late failure is reported as well" run_groups 1 "FAIL=1 PASS=1" good bad

# Sources that change while a run is going on. The results stay, the run does not count.
mkdir "$copy/etc"; echo one > "$copy/etc/setting"; cp "$copy/etc/setting" "$copy/etc/other"; echo text > "$copy/etc/note.md"
ln -s setting "$copy/etc/link"
invalidated() {  # <changed file> <command in the copy, run by a test group>
  local rc=0; rm -rf "$W/ev"
  # shellcheck disable=SC2016  # expanded by the generated script
  printf '#!/usr/bin/env bash\nsource "$(dirname -- "$0")/lib.sh"\ncheck X "group" true\ncd "$KYRN_ROOT"\n%s\n' "$2" > "$copy/tests/edit.sh"; chmod +x "$copy/tests/edit.sh"
  env -u EVIDENCE_RUN -u EVIDENCE_FILE -u EVIDENCE_GROUP EVIDENCE_DIR="$W/ev" KYRN_STATE_HOME="$W/st/kyrn" "$copy/tests/run.sh" edit good >/dev/null 2>&1 || rc=$?
  equals "$rc $(jq -r '"\(.exit_status) \(.summary) \(.sources_unchanged) \(.changed_sources|join(","))"' "$W/ev/run.json")" "75 75 INCONCLUSIVE=1 PASS=2 false $1" || return 1
  equals "$(jq -r 'select(.gate=="SRC").detail' "$W/ev/results.jsonl")" "$1" >/dev/null
}
check B2 "sources: a changed file invalidates a run that passed" invalidated etc/setting 'echo two > etc/setting'
check B2 "sources: a file that is changed and changed back is noticed" invalidated etc/setting 'cp etc/setting /dev/shm/k.$$; echo three > etc/setting; cat /dev/shm/k.$$ > etc/setting; rm /dev/shm/k.$$'
check B2 "sources: a changed file mode is noticed" invalidated etc/other 'chmod +x etc/other'
check B2 "sources: another target of a link is noticed, also with equal content" invalidated etc/link 'cp etc/setting etc/other2; ln -sfn other etc/link; rm etc/other2'
check B2 "sources: a new file is noticed" invalidated etc/new 'echo new > etc/new'
check B2 "sources: a removed file is noticed" invalidated etc/new 'rm etc/new'
# The files inside keep their content, mode and times.
check B2 "sources: a directory that is replaced and put back is noticed" invalidated etc/ 'mv etc away; cp -a away etc; echo other > etc/setting; rm -r etc; mv away etc'
check B2 "sources: a file that is added and removed again is noticed" invalidated etc/ 'echo x > etc/extra; rm etc/extra'
check B2 "sources: a project directory that is replaced and put back is noticed" invalidated . 'mv ../copy ../away; cp -a ../away ../copy; rm -r ../copy; mv ../away ../copy'
check B2 "sources: a link that leaves the tree is noticed" invalidated "(source-files: absolute link: etc/link)" 'ln -sfn /etc/hostname etc/link'
ln -sfn setting "$copy/etc/link"
# shellcheck disable=SC2016  # expanded by the generated script
printf '#!/usr/bin/env bash\nsource "$(dirname -- "$0")/lib.sh"\ncheck X "prose" true\necho more >> "$KYRN_ROOT/etc/note.md"\n' > "$copy/tests/prose.sh"; chmod +x "$copy/tests/prose.sh"
check B2 "sources control: prose does not count" run_groups 0 "PASS=1" prose
mkdir "$copy/doc"; echo a > "$copy/doc/a.md"
# shellcheck disable=SC2016  # expanded by the generated script
printf '#!/usr/bin/env bash\nsource "$(dirname -- "$0")/lib.sh"\ncheck X "output" true\ncd "$KYRN_ROOT"\ntouch doc/b.md out; rm doc/b.md out\n' > "$copy/tests/output.sh"; chmod +x "$copy/tests/output.sh"
check B2 "sources control: prose and local output that come and go do not count" run_groups 0 "PASS=1" output
rm -r "$copy/doc"
# A run that is told to stop: the group cleans up, its observations stay, and the run
# neither passes nor looks unfinished.
interrupted() {  # <signal> <status>
  local rc=0 p; rm -rf "$W/ev"
  # shellcheck disable=SC2016  # expanded by the generated script
  printf '#!/usr/bin/env bash\nsource "$(dirname -- "$0")/lib.sh"\ntrap "echo cleaned >> $EVIDENCE_DIR/long.samples" EXIT\ncheck X "group" true\necho sample > "$EVIDENCE_DIR/long.samples"\ncheck X "long" sleep 30\n' > "$copy/tests/long.sh"; chmod +x "$copy/tests/long.sh"
  env -u EVIDENCE_RUN -u EVIDENCE_FILE -u EVIDENCE_GROUP EVIDENCE_DIR="$W/ev" KYRN_STATE_HOME="$W/st/kyrn" setsid "$copy/tests/run.sh" long good >/dev/null 2>&1 & p=$!
  eventually 20 test -s "$W/ev/long.samples" >/dev/null || return 1
  kill "-$1" "$p"; wait "$p" || rc=$?
  equals "$rc $(jq -r '"\(.exit_status) \(.summary) \(has("finished"))"' "$W/ev/run.json") $(paste -sd, "$W/ev/long.samples")" "$2 $2 INCONCLUSIVE=1 PASS=1 true sample,cleaned" || return 1
  equals "$(find "$W/ev" -name '.*' -type f -o -name '.*' -type p | wc -l)" 0 >/dev/null
}
check B2 "evidence: an interrupted run keeps its observations and is closed" interrupted TERM 143
failed_too() {
  local rc=0; rm -rf "$W/ev"
  env -u EVIDENCE_RUN -u EVIDENCE_FILE -u EVIDENCE_GROUP EVIDENCE_DIR="$W/ev" KYRN_STATE_HOME="$W/st/kyrn" "$copy/tests/run.sh" bad edit >/dev/null 2>&1 || rc=$?
  equals "$rc $(jq -r '"\(.exit_status) \(.summary) \(.sources_unchanged)"' "$W/ev/run.json")" "1 1 FAIL=1 INCONCLUSIVE=1 PASS=1 false"
}
check B2 "sources: a failed run stays failed when it is invalidated as well" failed_too
ln -sfn setting "$copy/etc/link"

# --- the list of sources ----------------------------------------------------------
lists() { (cd "$1" && scripts/source-files.sh); }
manifest_of() { env KYRN_STATE_HOME="$W/st/kyrn" bash -c 'source "$1/scripts/lib.sh"; source_manifest' - "$1"; }
exported() {  # the project itself, copied without Git
  mkdir "$W/export"; (cd "$KYRN_ROOT" && scripts/source-files.sh | tar -cf - -T -) | tar -xf - -C "$W/export"
  diff <(manifest_of "$KYRN_ROOT") <(manifest_of "$W/export") | head -5
  cmp -s <(manifest_of "$KYRN_ROOT") <(manifest_of "$W/export") && echo "$(lists "$W/export" | wc -l) files, $(find "$W/export" -type l | wc -l) links"
}
check B2 "sources: an exported copy has the same files, links, modes and contents" exported
repo=$W/repo; mkdir -p "$repo/scripts" "$repo/a"; cp "$KYRN_ROOT/scripts/source-files.sh" "$repo/scripts/"
echo x > "$repo/a/plain"; echo x > "$repo/a/näme with space"; echo '*.log' > "$repo/.gitignore"; echo x > "$repo/a/out.log"; ln -s plain "$repo/a/good"
git -C "$repo" init -q; git -C "$repo" add -A
WANT=$'.gitignore\na/good\na/näme with space\na/plain\nscripts/source-files.sh'
check B2 "sources control: links and unusual names are listed" yields "$WANT" lists "$repo"
omits() {  # <expected error> <command in a/ that spoils the tree>
  (cd "$repo/a" && eval "$2"); local rc=0
  refuses "$1" lists "$repo" || rc=1
  rm -rf "$repo/a/bad" "$repo/a/"$'x\ny'; return "$rc"
}
check B2 "sources: an absolute link is refused" omits "absolute link: a/bad" "ln -s '$repo/a/plain' bad"
check B2 "sources: a link out of the tree is refused" omits "does not lead to a listed file: a/bad" 'ln -s ../../nothing bad; echo x > ../../nothing'
check B2 "sources: a dead link is refused" omits "leads nowhere: a/bad" 'ln -s missing bad'
check B2 "sources: a link to an ignored file is refused" omits "does not lead to a listed file: a/bad" 'ln -s out.log bad'
check B2 "sources: a link to a directory is refused" omits "does not lead to a listed file: a/bad" 'ln -s ../scripts bad'
check B2 "sources: a name with a line break is refused" omits "unsupported name" 'touch "x
y"'
rm -rf "$repo/.git" "$repo/a/out.log"
check B2 "sources: a special file in an exported copy is refused" omits "neither a regular file nor a link: a/bad" 'mkfifo bad'
check B2 "sources control: the exported copy lists the same" yields "$WANT" lists "$repo"
