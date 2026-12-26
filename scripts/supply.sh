#!/usr/bin/env bash
# Trust in published images: the approved identity, verification and publishing.
# Sourced by verify-image.sh, publish-image.sh and the tests.
# shellcheck disable=SC2154

REFUSED=3   # the answer is clear and negative; every other nonzero status is an error
DIGEST_RE='sha256:[0-9a-f]{64}'
IDENTITY_KEYS=(ISSUER REPOSITORY WORKFLOW REF IMAGE)

refuse() { log "REFUSED $*"; return "$REFUSED"; }

# load_identity <file>: every key exactly once, nothing else, no patterns.
load_identity() {
  local file=$1 line key value seen=' '
  [[ -f $file ]] || die "no identity file: $file"
  while IFS= read -r line || [[ -n $line ]]; do
    [[ -n $line && $line != \#* ]] || continue
    key=${line%%=*} value=${line#*=}
    [[ " ${IDENTITY_KEYS[*]} " == *" $key "* && $line == *=* ]] || die "unexpected line in $file: ${key:0:40}"
    [[ $seen != *" $key "* ]] || die "$key appears twice in $file"
    seen+="$key "
    printf -v "ID_$key" '%s' "$value"
  done < "$file"
  for key in "${IDENTITY_KEYS[@]}"; do [[ $seen == *" $key "* ]] || die "$key is missing in $file"; done
  [[ $ID_ISSUER =~ ^https://[a-z0-9.-]+(/[A-Za-z0-9._/-]*)?$ ]] || die "invalid ISSUER"
  [[ $ID_REPOSITORY =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || die "invalid REPOSITORY"
  [[ $ID_WORKFLOW =~ ^\.github/workflows/[a-z0-9-]+\.yaml$ ]] || die "invalid WORKFLOW"
  [[ $ID_REF =~ ^refs/(heads|tags)/[A-Za-z0-9._/-]+$ ]] || die "invalid REF"
  [[ $ID_IMAGE =~ ^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)+$ ]] || die "invalid IMAGE (lower case, no tag)"
  CERTIFICATE_IDENTITY=https://github.com/$ID_REPOSITORY/$ID_WORKFLOW@$ID_REF
}

cosign() { TUF_ROOT=$KYRN_CACHE/sigstore timeout 120 "$KYRN_BIN/cosign" "$@"; }

# trusted <verify|verify-attestation> <image> [option...]: prints the verified
# records. The status of cosign depends on the storage format of the signature: 10 and
# 12 for the older one, 1 for bundles. For status 1 only its exact words count, and
# any other message is an error.
trusted() {
  local what=$1 ref=$2 out err rc=0; shift 2
  err=$(mktemp)
  out=$(cosign "$what" "$ref" --certificate-identity "$CERTIFICATE_IDENTITY" --certificate-oidc-issuer "$ID_ISSUER" "$@" 2> "$err") || rc=$?
  local message; message=$(grep -m1 '^Error: ' "$err" || tail -1 "$err"); rm -f "$err"
  case $rc:$message in
    0:*) printf '%s\n' "$out" ;;
    12:* | 1:*"no matching CertificateIdentity found"* | 1:*"none of the expected identities matched"*)
      refuse "$what: not the approved identity: $message" ;;
    10:* | 1:"Error: no matching attestations: " | 1:"Error: no matching attestations:" | 1:"Error: none of the attestations matched the predicate type"*)
      refuse "$what: no signature: $message" ;;
    *) log "ERROR $what failed with status $rc: $message"; return 1 ;;
  esac
}

# verify_image <image@digest>: signature and SBOM attestation of the approved
# identity. There is deliberately no option to relax or skip a part.
verify_image() {
  local ref=$1 digest sbom
  [[ $ref =~ ^(.+)@($DIGEST_RE)$ ]] || { refuse "an image needs a digest, a tag can change: $ref"; return; }
  digest=${BASH_REMATCH[2]}
  [[ ${BASH_REMATCH[1]} == "$ID_IMAGE" ]] || { refuse "not the approved repository $ID_IMAGE: ${BASH_REMATCH[1]}"; return; }
  # An unreachable registry or a missing image must not look like a missing signature.
  [[ $(timeout 60 "$KYRN_BIN/crane" digest "$ref") == "$digest" ]] || { log "ERROR the registry does not return $ref"; return 1; }
  trusted verify "$ref" >/dev/null || return
  sbom=$(trusted verify-attestation "$ref" --type spdxjson) || return
  jq -ers --arg d "${digest#sha256:}" '[.[]|.payload|@base64d|fromjson|select(.predicateType=="https://spdx.dev/Document" and any(.subject[];.digest.sha256==$d))]
    |if length>0 then "ok" else error("no SBOM for this digest") end' <<<"$sbom" >/dev/null || { log "ERROR the attestation could not be read"; return 1; }
  log "ok    $ref"
  log "ok    signed by $CERTIFICATE_IDENTITY, SBOM attested"
}

# tag_digest <image:tag>: prints the digest, or nothing if the tag does not exist.
# GHCR answers DENIED for a package that does not exist yet. Taking a real denial for
# absence is harmless: the push is then denied too, before anything is signed.
tag_digest() {
  local out err rc=0
  err=$(mktemp); out=$(timeout 60 "$KYRN_BIN/crane" digest "$1" 2> "$err") || rc=$?
  local message; message=$(tail -1 "$err"); rm -f "$err"
  if ((rc == 0)); then printf '%s\n' "$out"; return 0; fi
  case $message in
    *MANIFEST_UNKNOWN* | *NAME_UNKNOWN* | *"404 Not Found"*) ;;
    *"DENIED: requested access to the resource is denied"*) log "no readable package at ${1%:*} yet, the registry answers DENIED" ;;
    *) log "ERROR the registry cannot be read: $message"; return 1 ;;
  esac
}

# made_from <image@digest> <source tag>: the image itself names these sources. The tag
# alone proves nothing, because it can be moved to an older image that is also signed.
made_from() {
  local label; label=$(timeout 60 "$KYRN_BIN/crane" config "$1" | jq -r '.config.Labels["kyrn.local/build-id"] // ""') || { log "ERROR the configuration of $1 cannot be read"; return 1; }
  [[ src-$label == "$2" ]] || refuse "$1 was built from other sources: ${label:-no label}"
}

sum_is() {
  if ! [[ $2 =~ ^[0-9a-f]{64}$ ]] || ! sha256sum -c --status <<<"$2  $1"; then die "$(basename "$1") is not the file that was built and scanned"; fi
}

# publish_image <directory> <digest> <sha256 of image.tar> <of sbom.spdx.json> <source tag>
# The tag comes last: it only ever names an image that is signed, attested and
# verified. A digest is signed only if this run built it.
publish_image() {
  local dir=$1 digest=$2 tag=$5 ref known rc=0
  [[ $digest =~ ^$DIGEST_RE$ && $tag =~ ^src-[0-9a-f]{40}$ ]] || die "invalid digest or tag"
  sum_is "$dir/image.tar" "$3"; sum_is "$dir/sbom.spdx.json" "$4"
  [[ $("$KYRN_BIN/crane" digest --tarball "$dir/image.tar") == "$digest" ]] || die "the archive does not have the expected digest"
  known=$(tag_digest "$ID_IMAGE:$tag") || die "cannot tell whether $tag exists"
  if [[ -n $known ]]; then
    { verify_image "$ID_IMAGE@$known" && made_from "$ID_IMAGE@$known" "$tag"; } || rc=$?
    case $rc in
      0) PUBLISHED=$known OUTCOME=already-published; log "ok    these sources are already published; nothing was signed"; return 0 ;;
      "$REFUSED") log "$tag names an image that is not trusted; it will not be signed, the tag will move" ;;
      *) die "the published image could not be checked" ;;
    esac
  fi
  ref=$ID_IMAGE@$digest
  "$KYRN_BIN/crane" push "$dir/image.tar" "$ref" >/dev/null
  [[ $("$KYRN_BIN/crane" digest "$ref") == "$digest" ]] || die "the registry returned another digest"
  made_from "$ref" "$tag" || die "the image does not name these sources"
  cosign sign --yes "$ref" >/dev/null || die "signing failed"
  cosign attest --yes --type spdxjson --predicate "$dir/sbom.spdx.json" "$ref" >/dev/null || die "the attestation failed"
  verify_image "$ref" || die "the published image does not verify"
  "$KYRN_BIN/crane" tag "$ref" "$tag"
  [[ $(tag_digest "$ID_IMAGE:$tag") == "$digest" ]] || die "the tag does not name the published image"
  # shellcheck disable=SC2034  # read by publish-image.sh
  PUBLISHED=$digest OUTCOME=published
}
