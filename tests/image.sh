#!/usr/bin/env bash
# C4, C5, C6, C7: build the candidate, scan it and prove that the same path
# refuses a vulnerable image. Publishes nothing. Needs Docker and Go.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
require_cmd go docker
require_local_docker
"$KYRN_ROOT/bootstrap/tools.sh" --supply
mkdir -p "$KYRN_CACHE/tmp"
W=$(mktemp -d -p "$KYRN_CACHE/tmp") REGISTRY='' BAD_IMAGE=''
cleanup() {
  local rc=$?
  [[ -z $REGISTRY ]] || kill "$REGISTRY" 2>/dev/null || true
  [[ -z $BAD_IMAGE ]] || docker image rm "$BAD_IMAGE" >/dev/null 2>&1 || true
  chmod -R u+w "$W"; rm -rf -- "$W"; exit "$rc"
}
trap cleanup EXIT
D=$W/candidate SCAN=$KYRN_ROOT/scripts/scan-image.sh
exits() { local want=$1 rc=0 out; shift; out=$("$@" 2>&1) || rc=$?; [[ $rc == "$want" ]] || { echo "status $rc instead of $want: $out"; return 1; }; tail -1 <<<"$out"; }

check C4 "the candidate builds" "$KYRN_ROOT/scripts/build-candidate.sh" "$D"
check C5 "the candidate passes the severity policy" exits 0 "$SCAN" "$D"
[[ -z ${EVIDENCE_DIR:-} ]] || cp "$D"/{digest,tag,report.json,sbom.spdx.json,scan-summary.txt} "$EVIDENCE_DIR/"
check C5 "findings, all severities" cat "$D/scan-summary.txt"
sbom_complete() {
  local gaps=0 m v
  while read -r m v; do
    jq -e --arg m "$m" --arg v "$v" 'any(.packages[];.name==$m and (.versionInfo==$v or .versionInfo==($v|ltrimstr("v"))))' "$D/sbom.spdx.json" >/dev/null || { echo "missing: $m $v"; gaps=1; }
  done < <(for b in api worker migrate; do go version -m "$W/bin/$b"; done | awk '$1=="dep"{print $2,$3}' | sort -u)
  ((gaps == 0)) && jq -r '"\(.spdxVersion), \(.packages|length) packages, every linked module listed"' "$D/sbom.spdx.json"
}
mkdir "$W/bin"; cid=$(docker create "kyrn.local/reference:$(< "$D/tag")"); docker cp "$cid:/usr/local/bin/." "$W/bin" >/dev/null; docker rm "$cid" >/dev/null
linked() { local n; n=$(for b in api worker migrate; do go version -m "$W/bin/$b"; done | grep -c $'^\tdep\t'); ((n >= 3)) && echo "$n module records"; }
check C6 "control: the programs name their modules" linked
check C6 "the SBOM lists every module linked into the programs" sbom_complete

PORT=$((20000 + RANDOM % 9000)); "$KYRN_BIN/crane" registry serve --address "127.0.0.1:$PORT" > "$W/registry.log" 2>&1 & REGISTRY=$!
eventually 10 curl -fsS "http://127.0.0.1:$PORT/v2/" >/dev/null
roundtrip() {
  local want ref; want=$(< "$D/digest"); ref=127.0.0.1:$PORT/x@$want
  "$KYRN_BIN/crane" push "$D/image.tar" "$ref" >/dev/null 2>&1
  equals "$("$KYRN_BIN/crane" digest "$ref")" "$want" && "$KYRN_BIN/crane" validate --remote "$ref" 2>&1 | tail -1
}
check C7 "the registry returns the scanned digest" roundtrip
config() { equals "$("$KYRN_BIN/crane" config "127.0.0.1:$PORT/x@$(< "$D/digest")" | jq -r '.config.Labels["kyrn.local/build-id"]')" "$(sed 's/^src-//' "$D/tag")"; }
check C7 "the published image carries its source identity" config

# --- a vulnerable program in the same kind of image ------------------------------------
# golang.org/x/text v0.3.0 has old HIGH findings with a fix.
mkdir "$W/vulnerable" "$W/ctx" "$W/bad"
printf 'module example.test/vulnerable\n\ngo 1.27.0\n\nrequire golang.org/x/text v0.3.0\n' > "$W/vulnerable/go.mod"
printf 'golang.org/x/text v0.3.0 h1:g61tztE5qeGQ89tm6NTjjM9VPIm088od1l6aSorWRWg=\ngolang.org/x/text v0.3.0/go.mod h1:NqM8EUOU14njkJ3fqMW+pc6Ldnwhi/IjpwHt7yyuwOQ=\n' > "$W/vulnerable/go.sum"
printf 'package main\n\nimport "golang.org/x/text/language"\n\nfunc main() { println(language.English.String()) }\n' > "$W/vulnerable/main.go"
vulnerable() {
  (cd "$W/vulnerable" && CGO_ENABLED=0 GOFLAGS=-mod=readonly go build -trimpath -o "$W/ctx/api" .)
  cp "$W/ctx/api" "$W/ctx/worker"; cp "$W/ctx/api" "$W/ctx/migrate"
  printf 'FROM %s@%s\nCOPY api worker migrate /usr/local/bin/\n' "$(image_repo "$IMAGE_RUNTIME")" "$(image_digest "$IMAGE_RUNTIME")" > "$W/ctx/Dockerfile"
  docker build -q --platform linux/amd64 --provenance=false -t "$BAD_IMAGE" "$W/ctx" && docker save -o "$W/bad/image.tar" "$BAD_IMAGE"
}
BAD_IMAGE=kyrn.local/test-vulnerable:$(openssl rand -hex 8)
check C5 "a vulnerable fixture builds" vulnerable
check C5 "the same scan refuses the vulnerable image" exits 3 "$SCAN" "$W/bad"
ids() { jq -r '[.Results[].Vulnerabilities[]?|select((.Severity=="HIGH" or .Severity=="CRITICAL") and (.FixedVersion//"")!="")|.VulnerabilityID]|unique[]' "$W/bad/report.json"; }
mapfile -t BAD < <(ids)
except() {  # <id...>
  echo "vulnerabilities:"; local i; for i; do printf '  - id: %s\n    purls: ["pkg:golang/golang.org/x/text@v0.3.0"]\n    statement: test fixture, never deployed\n    expired_at: %s\n' "$i" "$(date -u -d '+30 days' +%F)"; done
}
except "${BAD[@]}" > "$W/all.yaml"; except "${BAD[@]:1}" > "$W/but-one.yaml"; except "${BAD[@]}" | sed "s/expired_at: .*/expired_at: 2020-01-01/" > "$W/expired.yaml"
sed 's/x.text@v0.3.0/x\/text@v0.2.0/' "$W/all.yaml" > "$W/other.yaml"
# The cases do not depend on each other. Each scans its own copy at the same time.
start() {  # <case>
  mkdir "$W/run-$1"; ln "$W/bad/image.tar" "$W/run-$1/image.tar"
  (rc=0; KYRN_EXCEPTIONS=$W/$1.yaml "$SCAN" "$W/run-$1" > "$W/run-$1/out" 2>&1 || rc=$?; echo "$rc" > "$W/run-$1/status") & CASES+=($!)
}
CASES=(); for c in all but-one expired other; do start "$c"; done; wait "${CASES[@]}"
with() { equals "$(< "$W/run-$2/status")" "$1" >/dev/null || { cat "$W/run-$2/out"; return 1; }; tail -1 "$W/run-$2/out"; }
check C5 "control: exceptions for all ${#BAD[@]} findings are honoured" with 0 all
check C5 "an exception covers only its own finding" with 3 but-one
check C5 "an expired exception has no effect" with 3 expired
check C5 "an exception for another package version has no effect" with 3 other
mkdir "$W/garbage"; echo nothing > "$W/garbage/image.tar"
check C5 "an unreadable archive is an error, not a verdict" exits 1 "$SCAN" "$W/garbage"
empty() { mkdir "$W/empty"; tar -C "$W/vulnerable" -cf "$W/plain.tar" go.sum; "$KYRN_BIN/crane" append --oci-empty-base -f "$W/plain.tar" -t example.test/x:1 -o "$W/empty/image.tar" >/dev/null 2>&1; refuses "did not recognize the base system" "$SCAN" "$W/empty"; }
check C5 "an image that the scanner does not recognize is an error" empty
