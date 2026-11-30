#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build a CKS binaries ISO for one Kubernetes patch release with the pinned builder, then write
# <iso>.manifest.txt (the ISO's versions.txt plus a sha256 for every file in it) and <iso>.sha256.
# Usage: build-iso.sh <out-dir> <kubernetes-version, e.g. 1.35.11>
# Needs: curl, git, sudo ctr (a running containerd), genisoimage (mkisofs), xorriso.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
. "$here/defaults.env"

die() { echo "ERROR: $*" >&2; exit 1; }
[ $# -eq 2 ] || die "usage: $0 <out-dir> <kubernetes-version>"
k8s=${2#v}
[[ $k8s =~ ^1\.[0-9]+\.[0-9]+$ ]] || die "kubernetes version '$2' is not of the form 1.N.N"
minor=${k8s%.*}
: "${CRICTL_VERSION:=$minor.0}"
for v in CNI_VERSION CRICTL_VERSION; do
  [[ ${!v#v} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$v='${!v}' is not a version"
done
[[ $CALICO_VERSION =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "CALICO_VERSION='$CALICO_VERSION' is not vN.N.N"
[[ $DASHBOARD_URL =~ ^https:// ]] || die "DASHBOARD_URL must be https"
[[ $BUILDER_REF =~ ^[0-9a-f]{40}$ ]] || die "BUILDER_REF must be a full commit SHA"
for v in CCM_VERSION AUTOSCALER_VERSION ETCD_VERSION; do
  [ -z "${!v}" ] || [[ ${!v#v} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$v='${!v}' is not a version"
done
if [ -n "$CCM_MANIFEST_URL" ]; then
  # Pinned only: a full commit SHA as a path segment, or a GitHub release asset. No query or fragment.
  [[ $CCM_MANIFEST_URL =~ ^https://[A-Za-z0-9._/-]+$ && $CCM_MANIFEST_URL != *..* ]] ||
    die "CCM_MANIFEST_URL must be a plain https URL"
  [[ $CCM_MANIFEST_URL =~ /[0-9a-f]{40}/ || $CCM_MANIFEST_URL =~ ^https://github\.com/[^/]+/[^/]+/releases/download/ ]] ||
    die "CCM_MANIFEST_URL must name a full commit SHA or a GitHub release asset, not a branch"
  [ -z "$CCM_MANIFEST_SHA256" ] || [[ $CCM_MANIFEST_SHA256 =~ ^[0-9a-f]{64}$ ]] || die "CCM_MANIFEST_SHA256 is not a sha256"
  # A release asset can be replaced under the same URL: only its sha256 pins it.
  [[ $CCM_MANIFEST_URL =~ /[0-9a-f]{40}/ || -n $CCM_MANIFEST_SHA256 ]] ||
    die "CCM_MANIFEST_SHA256 is required for a release asset URL"
elif [ -n "$CCM_MANIFEST_SHA256" ]; then
  die "CCM_MANIFEST_SHA256 is set without CCM_MANIFEST_URL"
fi

mkdir -p "$1"
out=$(cd "$1" && pwd)
work=$(mktemp -d)
trap 'sudo rm -rf "$work"' EXIT

builder_url="https://raw.githubusercontent.com/${BUILDER_REPO}/${BUILDER_REF}/scripts/util/create-kubernetes-binaries-iso.sh"
curl -fsSL --retry 3 "$builder_url" -o "$work/create-kubernetes-binaries-iso.sh"

# CCM manifest override: download it once here, check it, and make the builder copy that file instead of
# downloading deployment.yaml from the release tag. The builder still sets its image to CCM_VERSION's and
# records CCM_MANIFEST_URL in versions.txt. Each edit must match exactly once, or the build stops.
ccm_manifest_sha256=""
if [ -n "$CCM_MANIFEST_URL" ]; then
  curl -fsSL --retry 3 "$CCM_MANIFEST_URL" -o "$work/ccm-manifest.yaml"
  ccm_manifest_sha256=$(sha256sum "$work/ccm-manifest.yaml" | cut -d' ' -f1)
  [ -z "$CCM_MANIFEST_SHA256" ] || [ "$ccm_manifest_sha256" = "$CCM_MANIFEST_SHA256" ] ||
    die "CCM manifest sha256 $ccm_manifest_sha256, expected $CCM_MANIFEST_SHA256"
  echo "CCM manifest override: $CCM_MANIFEST_URL (sha256 $ccm_manifest_sha256)"
  b="$work/create-kubernetes-binaries-iso.sh"
  for pat in '^PROVIDER_URL="https://raw.githubusercontent.com/apache/cloudstack-kubernetes-provider/\$\{CCM_VERSION\}/deployment.yaml"$' \
             '^download "\$\{PROVIDER_URL\}" "\$\{provider_conf_file\}"$'; do
    [ "$(grep -cE "$pat" "$b")" = 1 ] || die "builder at $BUILDER_REF: no single line matching $pat to override"
  done
  sed -i -E \
    -e 's|^PROVIDER_URL="https://raw.githubusercontent.com/apache/cloudstack-kubernetes-provider/\$\{CCM_VERSION\}/deployment.yaml"$|PROVIDER_URL="${CCM_MANIFEST_URL}"|' \
    -e 's|^download "\$\{PROVIDER_URL\}" "\$\{provider_conf_file\}"$|cp "${CCM_MANIFEST_FILE}" "${provider_conf_file}"|' "$b"
  export CCM_MANIFEST_URL CCM_MANIFEST_FILE="$work/ccm-manifest.yaml"
fi

name="setup-v${k8s}-calico"
iso="$out/${name}-x86_64.iso"
rm -f "$iso"
network_url="https://raw.githubusercontent.com/projectcalico/calico/${CALICO_VERSION}/manifests/calico.yaml"

export CCM_VERSION AUTOSCALER_VERSION
start=$(date +%s)
(cd "$work" && bash "$work/create-kubernetes-binaries-iso.sh" "$out" "$k8s" "${CNI_VERSION#v}" "${CRICTL_VERSION#v}" \
  "$network_url" "$DASHBOARD_URL" "$name" amd64 ${ETCD_VERSION:+"${ETCD_VERSION#v}"})
[ -s "$iso" ] || die "builder did not produce $iso"
echo "ISO built in $(( $(date +%s) - start ))s: $iso ($(stat -c %s "$iso") bytes)"

# Manifest: provenance, the builder's own versions.txt, then every file with its size and sha256.
tree="$work/tree"
mkdir -p "$tree"
xorriso -osirrox on -indev "$iso" -extract / "$tree" >/dev/null 2>&1
[ -s "$tree/versions.txt" ] || die "versions.txt missing from the ISO"
manifest="$iso.manifest.txt"
{
  echo "# $(basename "$iso")"
  echo "BUILDER=${builder_url}"
  if [ -n "$CCM_MANIFEST_URL" ]; then
    echo "# The builder's CCM manifest download was replaced by this file (its image is still set to CCM_IMAGE)."
    echo "CCM_MANIFEST_OVERRIDE_URL=${CCM_MANIFEST_URL}"
    echo "CCM_MANIFEST_OVERRIDE_SHA256=${ccm_manifest_sha256}"
  fi
  [ -z "${GITHUB_RUN_ID:-}" ] || echo "CI_RUN=${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
  [ -z "${GITHUB_SHA:-}" ] || echo "CI_COMMIT=${GITHUB_SHA}"
  echo
  echo "## versions.txt (written by the builder)"
  cat "$tree/versions.txt"
  echo
  echo "## files (sha256, bytes, path)"
  (cd "$tree" && find . -type f | sort | while read -r f; do
     printf '%s  %s  %s\n' "$(sha256sum "$f" | cut -d' ' -f1)" "$(stat -c %s "$f")" "${f#./}"
   done)
} > "$manifest"
(cd "$out" && sha256sum "$(basename "$iso")" > "$(basename "$iso").sha256")
echo "images in ISO: $(grep -c '^IMAGE=' "$manifest"); files: $(grep -c '^[0-9a-f]\{64\}  ' "$manifest")"
cat "$iso.sha256"
