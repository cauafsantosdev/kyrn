#!/usr/bin/env bash
# C8: the published image against the approved identity and against every single
# deviation from it. Set PUBLISHED_DIGEST to sha256:... Read-only.
# shellcheck source=tests/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"
"$KYRN_ROOT/bootstrap/tools.sh" --publish
W=$(mktemp -d); trap 'rc=$?; rm -rf -- "$W"; exit "$rc"' EXIT
ID=$KYRN_ROOT/policies/supply-chain/identity.env VERIFY=$KYRN_ROOT/scripts/verify-image.sh
IMAGE=$(sed -n 's/^IMAGE=//p' "$ID")@${PUBLISHED_DIGEST:?set it to the published sha256 digest}
trusted_image() { "$VERIFY" "$IMAGE" 2>&1 | tail -1; }
[[ -z ${EVIDENCE_DIR:-} ]] || echo "$IMAGE" > "$EVIDENCE_DIR/published-image"
check C8 "the published digest has the approved identity and an SBOM" trusted_image
deviates() {  # <key> <value>
  local rc=0 out; sed "s#^$1=.*#$1=$2#" "$ID" > "$W/id"
  cmp -s "$ID" "$W/id" && { echo "nothing changed"; return 1; }
  out=$("$VERIFY" "$IMAGE" "$W/id" 2>&1) || rc=$?
  [[ $rc == 3 ]] || { echo "status $rc instead of 3: $out"; return 1; }
  grep -F -m1 "not the approved identity" <<<"$out" || { echo "wrong reason: $out"; return 1; }
}
check C8 "another issuer is refused" deviates ISSUER https://accounts.google.com
check C8 "another repository is refused" deviates REPOSITORY someone/kyrn
check C8 "another workflow is refused" deviates WORKFLOW .github/workflows/ci.yaml
check C8 "another branch is refused" deviates REF refs/heads/feature
check C8 "a tag as ref is refused" deviates REF refs/tags/v0.3.0
