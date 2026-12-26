#!/usr/bin/env bash
# Build the reference image once and keep it as an archive with a known digest.
# Usage: scripts/build-candidate.sh <new directory>
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
# shellcheck source=bootstrap/workload.sh
source "$KYRN_ROOT/bootstrap/workload.sh"
(($# == 1)) || die "usage: scripts/build-candidate.sh <new directory>"
[[ -z ${KYRN_BUILD_SALT:-} ]] || die "a candidate must have the identity of its sources; unset KYRN_BUILD_SALT"
mkdir -p "$1"; STATE_DIR=$(realpath "$1")
[[ ! -e $STATE_DIR/image.tar ]] || die "$1 already holds a candidate"
"$KYRN_ROOT/bootstrap/tools.sh" --publish
require_local_docker
reference_image
build_reference_image
docker save -o "$STATE_DIR/image.tar" "$IMAGE_REFERENCE"
"$KYRN_BIN/crane" digest --tarball "$STATE_DIR/image.tar" > "$STATE_DIR/digest"
printf '%s\n' "$SOURCE_TAG" > "$STATE_DIR/tag"
log "ok    candidate $(< "$STATE_DIR/digest") from $SOURCE_TAG"
