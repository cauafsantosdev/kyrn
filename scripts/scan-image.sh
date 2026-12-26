#!/usr/bin/env bash
# Scan an image archive, write report.json and sbom.spdx.json beside it, and
# apply the severity policy: HIGH and CRITICAL findings with a fix are refused
# unless policies/supply-chain/exceptions.yaml accepts them.
# Usage: scripts/scan-image.sh <directory with image.tar>
# Exit status: 0 accepted, 3 refused, anything else: the scan itself failed.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
(($# == 1)) && [[ -s $1/image.tar ]] || die "usage: scripts/scan-image.sh <directory with image.tar>"
REFUSED=3 DIR=$(realpath "$1") EXCEPTIONS=$(realpath "${KYRN_EXCEPTIONS:-$KYRN_ROOT/policies/supply-chain/exceptions.yaml}")
"$KYRN_ROOT/bootstrap/tools.sh" --supply
# An empty working directory and configuration: no trivy.yaml or .trivyignore counts.
EMPTY=$(mktemp -d); trap 'rc=$?; rmdir "$EMPTY"; exit "$rc"' EXIT
trivy() { cd "$EMPTY" && TRIVY_CACHE_DIR=$KYRN_CACHE/trivy TMPDIR=$KYRN_CACHE/tmp timeout 300 "$KYRN_BIN/trivy" --config /dev/null "$@"; }
mkdir -p "$KYRN_CACHE/tmp"

for i in 1 2 3; do
  trivy image --download-db-only --quiet && break
  ((i < 3)) || die "the vulnerability database could not be downloaded"
  sleep 5
done
updated=$(jq -er .UpdatedAt "$KYRN_CACHE/trivy/db/metadata.json")
age=$((($(date +%s) - $(date -d "$updated" +%s)) / 3600))
((age >= 0 && age <= 48)) || die "the vulnerability database is $age hours old"

scan=(image --skip-db-update --quiet --input "$DIR/image.tar")
trivy "${scan[@]}" --scanners vuln --list-all-pkgs --format json -o "$DIR/report.json" & p1=$!
trivy "${scan[@]}" --format spdx-json -o "$DIR/sbom.spdx.json" & p2=$!
wait_all $p1 $p2 || die "the scan failed"
# A scanner that recognizes nothing finds nothing. The parts must be there.
jq -e '[.Results[]?|select((.Packages|length)>0)|.Type+":"+(.Target|split(" ")[0])] as $r
  |all(("usr/local/bin/api","usr/local/bin/worker","usr/local/bin/migrate");IN($r[];"gobinary:"+.)) and any($r[];startswith("debian:"))' "$DIR/report.json" >/dev/null ||
  die "the scan did not recognize the base system and all three programs"
jq -r '[.Results[]|.Vulnerabilities[]?]|"\(length) findings, \(map(select(.FixedVersion//""!=""))|length) with a fix; "
  +([group_by(.Severity)[]|"\(.[0].Severity) \(length)"]|join(", "))' "$DIR/report.json" | sed "s/^/$(date -u +%FT%TZ) database $updated: /" | tee "$DIR/scan-summary.txt" >&2

rc=0
trivy "${scan[@]}" --scanners vuln --severity HIGH,CRITICAL --ignore-unfixed --ignorefile "$EXCEPTIONS" --exit-code "$REFUSED" --format table >&2 || rc=$?
case $rc in
  0) log "ok    accepted by the severity policy" ;;
  "$REFUSED") log "REFUSED: fixable HIGH or CRITICAL findings, see above" ;;
  *) die "the policy scan failed with status $rc" ;;
esac
exit "$rc"
