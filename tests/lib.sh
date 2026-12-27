#!/usr/bin/env bash
# Assertion helpers. Every check appends one JSON line of evidence and the
# first failure ends the group with a nonzero status.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"

record() {  # <gate> <status> <milliseconds> <description> [detail]
  local detail=${5:-}
  jq -cn --arg t "$(date -u +%FT%TZ)" --arg run "${EVIDENCE_RUN:-none}" --arg group "${EVIDENCE_GROUP:-${0##*/}}" --arg gate "$1" \
    --arg status "$2" --argjson ms "$3" --arg check "$4" --arg detail "${detail:0:600}" \
    '{time:$t,run:$run,group:$group,gate:$gate,status:$status,ms:$ms,check:$check,detail:$detail}' >> "${EVIDENCE_FILE:-/dev/null}"
  printf '%-4s %-4s %s%s\n' "$2" "$1" "$4" "${detail:+  [${detail:0:160}]}" | tr '\n' ' ' >&2
  echo >&2
}

# measured <gate> <start in mono_ms> <description>: a duration, not a verdict.
measured() { local ms=$(($(mono_ms) - $2)); record "$1" INFO "$ms" "$3" "$ms ms"; }

# A check that could not observe what it needs returns this status. It is
# neither a pass nor a finding, and it ends the group like a failure.
INCONCLUSIVE=75

# check <gate> <description> <command...>: pass when the command succeeds.
# Its standard output becomes the recorded observation. The command runs in a
# separate errexit shell so that a failure in the middle is never swallowed.
check() {
  local gate=$1 what=$2 start out rc; shift 2
  start=$(mono_ms)
  set +e; trap - ERR
  out=$(set -e; "$@" 2>&1); rc=$?
  set -e; trap on_err ERR
  if ((rc == 0)); then record "$gate" PASS $(($(mono_ms) - start)) "$what" "$out"; return 0; fi
  if ((rc == INCONCLUSIVE)); then record "$gate" INCONCLUSIVE $(($(mono_ms) - start)) "$what" "$out"
  else record "$gate" FAIL $(($(mono_ms) - start)) "$what" "status $rc: $out"; fi
  ((${#out} <= 150)) || printf '%s\n' "$out" >&2
  exit 1
}

skip() { record "$1" SKIP 0 "$2" "$3"; }

# refuses <expected message> <command...>: must fail, and for the stated reason.
refuses() {
  local want=$1 out; shift
  if out=$("$@" 2>&1); then echo "command unexpectedly succeeded: $*"; return 1; fi
  grep -F -m1 -- "$want" <<<"$out" || { echo "wrong reason: $out"; return 1; }
}

equals() { if [[ $1 == "$2" ]]; then echo "$1"; else echo "expected '$2', got '$1'"; return 1; fi; }

# yields <expected> <command...>: must succeed and print exactly this. "equals
# "$(command)" ..." would ignore the status, and a failed command that prints
# nothing would pass for an empty result.
yields() {
  local want=$1 out err rc; shift
  err=$(mktemp)
  set +e; out=$(set -e; "$@" 2> "$err"); rc=$?; set -e
  ((rc == 0)) || { echo "status $rc: $out $(< "$err")"; rm -f -- "$err"; return 1; }
  rm -f -- "$err"; equals "$out" "$want"
}

# eventually <seconds> <command...>: retry until success, then print its output.
eventually() {
  local limit=$1 start=$SECONDS out; shift
  while :; do
    if out=$("$@" 2>&1); then echo "$out"; return 0; fi
    if ((SECONDS - start >= limit)); then echo "not within ${limit}s: $out"; return 1; fi
    sleep 0.5
  done
}

# differs <value> <pattern> <other>: a negative control that needs a real,
# well-formed observation. An empty or malformed value is an error, not a pass.
differs() {
  [[ $1 =~ $2 ]] || { echo "no usable observation: '$1'"; return 1; }
  [[ $1 != "$3" ]] || { echo "the change was not detected: '$1'"; return 1; }
  echo "observed '$1' instead of '$3'"
}

# drift_is <kind/name> <field>: diff.sh must succeed in comparing (status 1, not
# 2) and name exactly this change.
drift_is() {
  local out rc=0 kind=${1%/*} name=${1#*/}
  out=$("${DIFF:-$KYRN_ROOT/scripts/diff.sh}" 2>/dev/null) || rc=$?
  ((rc == 1)) || { echo "status $rc instead of 1 (0: no drift, 2: comparison failed)"; return 1; }
  awk -v k="$kind" -v n="$name" -v f="$2" '
    /^diff / { here = index($0, "." k ".") && $0 ~ ("\\." n "$") }
    here && $0 ~ ("^-  *" f ": ") { minus = $0 } here && $0 ~ ("^[+]  *" f ": ") { plus = $0 }
    END { if (minus == "" || plus == "") { print "no change of " f " in " k "/" n; exit 1 } gsub(/ +/, " ", minus); gsub(/ +/, " ", plus); print k "/" n ": " minus " " plus }' <<<"$out"
}

# restarts_unchanged <before> <now>: compare "<Pod UID> <restart count>" lines. A
# Pod that appeared in between must not have restarted at all.
restarts_unchanged() {
  [[ -n $1 && -n $2 ]] || { echo "no Pods observed"; return 1; }
  awk 'NR == FNR { was[$1] = $2; next }
    { n++; if ($2 !~ /^[0-9]+$/ || $2 != (($1 in was) ? was[$1] : 0)) { print "Pod " $1 " restarted: " $2; bad = 1 } }
    END { if (bad) exit 1; print n " Pods, none restarted" }' <(echo "$1") <(echo "$2")
}

# tls_outcome <address:port> <CA file> <expected IP>: OK, UNTRUSTED or an error.
# Only the verification errors for an unknown issuer count as UNTRUSTED. OK needs
# a received certificate: s_client also prints "0 (ok)" when there was none. Its
# exit status is no help there, it depends on how the server hangs up.
tls_outcome() {
  local out rc=0
  out=$(timeout 5 openssl s_client -connect "$1" -CAfile "$2" -verify_ip "$3" -verify_return_error </dev/null 2>&1) || rc=$?
  if ((rc != 124)) && [[ $out == *"-----BEGIN CERTIFICATE-----"* && $out == *"Verify return code: 0 (ok)"* ]]; then echo OK
  elif ((rc != 0 && rc != 124)) && [[ $out =~ verify\ error:num=(19|20|21): ]]; then echo UNTRUSTED
  else echo "ERROR($rc): $(tail -c 200 <<<"$out" | tr '\n' ' ')"; fi
}

# Disposable namespace, deleted on exit whatever the outcome.
test_namespace() {
  TNS=kyrn-test-$1-$(printf '%04x%04x' $RANDOM $RANDOM)
  kc create namespace "$TNS" >/dev/null
  kc label namespace "$TNS" app.kubernetes.io/part-of=kyrn-tests pod-security.kubernetes.io/enforce=restricted >/dev/null
  trap 'rc=$?; ((rc == 0)) || kc -n "$TNS" get pods,pvc,events -o wide >&2; kc delete namespace "$TNS" --wait='"${2:-false}"' >/dev/null 2>&1; exit "$rc"' EXIT
}

# test_pod <name> <node> [server|idle] [extra pod spec JSON]
test_pod() {
  local args='["pause"]'; [[ ${3:-idle} == idle ]] || args='["netexec","--http-port=8080","--udp-port=8081"]'
  jq -n --arg n "$1" --arg node "$2" --arg img "$IMAGE_AGNHOST" --argjson args "$args" --argjson extra "${4:-{\}}" '
    {apiVersion:"v1",kind:"Pod",metadata:{name:$n,labels:{app:$n}},
     spec:({nodeSelector:{"kubernetes.io/hostname":$node},automountServiceAccountToken:false,terminationGracePeriodSeconds:0,
       securityContext:{runAsNonRoot:true,runAsUser:10001,runAsGroup:10001,fsGroup:10001,seccompProfile:{type:"RuntimeDefault"}},
       containers:[{name:"main",image:$img,imagePullPolicy:"IfNotPresent",args:$args,
         resources:{requests:{cpu:"10m",memory:"16Mi"},limits:{memory:"128Mi"}},
         securityContext:{allowPrivilegeEscalation:false,readOnlyRootFilesystem:true,capabilities:{drop:["ALL"]}}}]} * $extra)}' |
    jq 'if .spec.volumes then .spec.containers[0].volumeMounts=[.spec.volumes[]|{name,mountPath:"/data"}] else . end' |
    kc -n "$TNS" apply -f - >/dev/null
}

pods_ready() { KC_TIMEOUT=0 kc -n "$TNS" wait --for=condition=Ready pod "$@" --timeout=90s >/dev/null; }

in_pod() { local p=$1; shift; kc -n "$TNS" exec "$p" -- "$@"; }

# Classify an HTTP attempt so that a policy drop is never confused with a DNS
# failure, a closed port or an application error.
http_outcome() {  # <pod> <url>
  local rc
  rc=$(in_pod "$1" sh -c 'curl -s -o /dev/null --connect-timeout 2 -m 4 "$1"; echo $?' - "$2")
  case $rc in 0) echo OPEN ;; 28) echo TIMEOUT ;; 7) echo REFUSED ;; 6) echo DNS_FAILURE ;; *) echo "CURL_$rc" ;; esac
}
http_is() { equals "$(http_outcome "$1" "$2")" "$3"; }
