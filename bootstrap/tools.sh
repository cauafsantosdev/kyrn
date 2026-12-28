#!/usr/bin/env bash
# Download pinned tools and manifests into the project cache and verify them.
# Without an option: everything an instance needs. --dev adds the linters,
# --supply only crane, cosign, trivy and actionlint, --publish only crane and cosign.
# shellcheck source=scripts/lib.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../scripts/lib.sh"
require_cmd curl sha256sum tar flock

mkdir -p "$KYRN_BIN" "$KYRN_CACHE/downloads" "$KYRN_CACHE/manifests"
exec 8> "$KYRN_CACHE/.tools.lock"
flock -w 600 8 || die "another tool download is still running"

# fetch <url> <sha256> <destination>: a cached file is trusted only by checksum.
fetch() {
  local url=$1 sum=$2 dest=$3 tmp
  if [[ -f $dest ]] && sha256sum -c --status <<<"$sum  $dest"; then return 0; fi
  tmp=$(mktemp "$dest.XXXXXX")
  curl -fsSL --proto '=https' --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 300 -o "$tmp" "$url" ||
    { rm -f "$tmp"; die "download failed: $url"; }
  sha256sum -c --status <<<"$sum  $tmp" || { rm -f "$tmp"; die "checksum mismatch: $url"; }
  mv -f "$tmp" "$dest"
  log "fetched ${url##*/}"
}

# Extract one binary, then replace the installed copy atomically.
install_bin() {
  local archive=$1 member=$2 name=$3 tmp
  tmp=$(mktemp "$KYRN_BIN/.$name.XXXXXX")
  if [[ $member == - ]]; then cat "$archive" > "$tmp"; else tar -xzOf "$archive" "$member" > "$tmp"; fi
  chmod 755 "$tmp"
  mv -f "$tmp" "$KYRN_BIN/$name"
}

tool() {
  local name=$1 version=$2 url=$3 sum=$4 member=$5 archive
  archive=$KYRN_CACHE/downloads/$name-$version
  fetch "$url" "$sum" "$archive"
  install_bin "$archive" "$member" "$name"
}

crane_tool() {
  tool crane "$CRANE_VERSION" "https://github.com/google/go-containerregistry/releases/download/$CRANE_VERSION/go-containerregistry_Linux_x86_64.tar.gz" "$CRANE_SHA256" crane
}
if [[ ${1:-} == --supply || ${1:-} == --publish ]]; then
  crane_tool & p1=$!
  tool cosign "$COSIGN_VERSION" "https://github.com/sigstore/cosign/releases/download/$COSIGN_VERSION/cosign-linux-amd64" "$COSIGN_SHA256" - & p2=$!
  pids=("$p1" "$p2")
  if [[ $1 == --supply ]]; then
    tool trivy "$TRIVY_VERSION" "https://github.com/aquasecurity/trivy/releases/download/$TRIVY_VERSION/trivy_${TRIVY_VERSION#v}_Linux-64bit.tar.gz" "$TRIVY_SHA256" trivy & pids+=($!)
    tool actionlint "$ACTIONLINT_VERSION" "https://github.com/rhysd/actionlint/releases/download/$ACTIONLINT_VERSION/actionlint_${ACTIONLINT_VERSION#v}_linux_amd64.tar.gz" "$ACTIONLINT_SHA256" actionlint & pids+=($!)
  fi
  wait_all "${pids[@]}" || die "tool acquisition failed"
  exit 0
fi

tool kind "$KIND_VERSION" "https://github.com/kubernetes-sigs/kind/releases/download/$KIND_VERSION/kind-linux-amd64" "$KIND_SHA256" - & p1=$!
tool kubectl "$KUBECTL_VERSION" "https://dl.k8s.io/release/$KUBECTL_VERSION/bin/linux/amd64/kubectl" "$KUBECTL_SHA256" - & p2=$!
tool helm "$HELM_VERSION" "https://get.helm.sh/helm-$HELM_VERSION-linux-amd64.tar.gz" "$HELM_SHA256" linux-amd64/helm & p3=$!
crane_tool & p4=$!
fetch "$CALICO_MANIFEST_URL" "$CALICO_MANIFEST_SHA256" "$KYRN_CACHE/manifests/calico-$CALICO_VERSION.yaml" & p5=$!
fetch "$METRICS_SERVER_MANIFEST_URL" "$METRICS_SERVER_MANIFEST_SHA256" "$KYRN_CACHE/manifests/metrics-server-$METRICS_SERVER_VERSION.yaml" & p6=$!
wait_all $p1 $p2 $p3 $p4 $p5 $p6 || die "tool acquisition failed"

fetch "https://github.com/bitnami-labs/sealed-secrets/releases/download/helm-v$SEALED_SECRETS_CHART_VERSION/sealed-secrets-$SEALED_SECRETS_CHART_VERSION.tgz" \
  "$SEALED_SECRETS_CHART_SHA256" "$KYRN_CACHE/manifests/sealed-secrets-$SEALED_SECRETS_VERSION.tgz" & p1=$!
tool kubeseal "$SEALED_SECRETS_VERSION" "https://github.com/bitnami-labs/sealed-secrets/releases/download/$SEALED_SECRETS_VERSION/kubeseal-${SEALED_SECRETS_VERSION#v}-linux-amd64.tar.gz" "$KUBESEAL_SHA256" kubeseal & p2=$!
wait_all $p1 $p2 || die "tool acquisition failed"

# fetch_chart <reference by manifest digest> <archive>: the pinned manifest is kept
# beside the archive and names its checksum, so both can be verified without network.
fetch_chart() {
  local ref=$1 dest=$2 pin=${1#*@sha256:} manifest=$2.manifest sum tmp
  if ! { [[ -f $manifest ]] && sha256sum -c --status <<<"$pin  $manifest"; }; then
    tmp=$(mktemp "$manifest.XXXXXX")
    timeout 60 "$KYRN_BIN/crane" manifest "$ref" > "$tmp" || { rm -f "$tmp"; die "download failed: $ref"; }
    sha256sum -c --status <<<"$pin  $tmp" || { rm -f "$tmp"; die "checksum mismatch: $ref"; }
    mv -f "$tmp" "$manifest"
  fi
  sum=$(jq -er '[.layers[]|select(.mediaType=="application/vnd.cncf.helm.chart.content.v1.tar+gzip").digest]|if length==1 then .[0]|ltrimstr("sha256:") else error("not a chart") end' "$manifest")
  if [[ -f $dest ]] && sha256sum -c --status <<<"$sum  $dest"; then return 0; fi
  tmp=$(mktemp "$dest.XXXXXX")
  timeout 120 "$KYRN_BIN/crane" blob "${ref%@*}@sha256:$sum" > "$tmp" || { rm -f "$tmp"; die "download failed: $ref"; }
  sha256sum -c --status <<<"$sum  $tmp" || { rm -f "$tmp"; die "checksum mismatch: $ref"; }
  mv -f "$tmp" "$dest"
  log "fetched ${dest##*/}"
}
fetch_chart "$CHART_GATEWAY" "$KYRN_CACHE/manifests/gateway-helm-$ENVOY_GATEWAY_VERSION.tgz" & p1=$!
fetch_chart "$CHART_GATEWAY_CRDS" "$KYRN_CACHE/manifests/gateway-crds-helm-$ENVOY_GATEWAY_VERSION.tgz" & p2=$!
fetch_chart "$CHART_ARGOCD" "$KYRN_CACHE/manifests/argo-cd-$ARGOCD_VERSION.tgz" & p3=$!
fetch_chart "$CHART_KYVERNO" "$KYRN_CACHE/manifests/kyverno-$KYVERNO_VERSION.tgz" & p4=$!
wait_all $p1 $p2 $p3 $p4 || die "chart acquisition failed"

if [[ ${1:-} == --dev ]]; then
  tool kubeconform "$KUBECONFORM_VERSION" "https://github.com/yannh/kubeconform/releases/download/$KUBECONFORM_VERSION/kubeconform-linux-amd64.tar.gz" "$KUBECONFORM_SHA256" kubeconform & p1=$!
  tool shellcheck "$SHELLCHECK_VERSION" "https://github.com/koalaman/shellcheck/releases/download/$SHELLCHECK_VERSION/shellcheck-$SHELLCHECK_VERSION.linux.x86_64.tar.gz" "$SHELLCHECK_SHA256" "shellcheck-$SHELLCHECK_VERSION/shellcheck" & p2=$!
  tool kyverno "$KYVERNO_VERSION" "https://github.com/kyverno/kyverno/releases/download/$KYVERNO_VERSION/kyverno-cli_${KYVERNO_VERSION}_linux_x86_64.tar.gz" "$KYVERNO_CLI_SHA256" kyverno & p3=$!
  wait_all $p1 $p2 $p3 || die "developer tool acquisition failed"
fi
