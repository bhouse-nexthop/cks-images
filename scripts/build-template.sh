#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build a KVM qcow2 CKS node template with kubernetes-sigs/image-builder (QEMU builder, cloud-init datasources
# CLOUD_INIT_DATASOURCES) for one Kubernetes patch release, then write <qcow2>.manifest.txt and <qcow2>.sha256.
# The image has kubeadm/kubelet/kubectl, the kubelet unit, CNI plugins, crictl, containerd 2.x, runc
# and kubeadm's images pre-pulled, which CKS checks before it skips the binaries install from the ISO.
# Usage: build-template.sh <out-dir> <kubernetes-version, e.g. 1.35.11>
# Env: ACCELERATOR=kvm|tcg (default kvm), BUILD_CPUS, BUILD_MEMORY_MB, plus defaults.env.
# Needs: git, make, curl, unzip, openssl, openssh-client, jq, python3 + pip + venv, qemu-system-x86, qemu-utils,
# xorriso (cloud-init seed). WORK_DIR (default a new mktemp dir, not removed) holds several GB.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
. "$here/defaults.env"

die() { echo "ERROR: $*" >&2; exit 1; }
[ $# -eq 2 ] || die "usage: $0 <out-dir> <kubernetes-version>"
k8s=${2#v}
[[ $k8s =~ ^1\.[0-9]+\.[0-9]+$ ]] || die "kubernetes version '$2' is not of the form 1.N.N"
minor=${k8s%.*}
: "${CRICTL_VERSION:=$minor.0}"
for v in CRICTL_VERSION CONTAINERD_VERSION RUNC_VERSION; do
  [[ ${!v#v} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "$v='${!v}' is not a version"
done
[[ ${CONTAINERD_VERSION#v} == 2.* ]] || die "CONTAINERD_VERSION must be 2.x"
[[ $IMAGE_BUILDER_REF =~ ^[0-9a-f]{40}$ ]] || die "IMAGE_BUILDER_REF must be a full commit SHA"
[[ $TEMPLATE_TARGET =~ ^qemu-[a-z0-9-]+$ ]] || die "TEMPLATE_TARGET must be a qemu-* image-builder target"
if [ "$KERNEL_PACKAGE" != none ]; then
  [[ $KERNEL_PACKAGE =~ ^linux-[a-z]+-hwe-[0-9]+\.[0-9]+$ ]] || die "KERNEL_PACKAGE must be none or a linux-<flavour>-hwe-<release> meta package"
  [[ $KERNEL_SERIES =~ ^[0-9]+\.[0-9]+$ ]] || die "KERNEL_SERIES must be <major>.<minor>, e.g. 7.0"
fi
[[ $EXTRA_DEBS =~ ^[a-z0-9.+\ -]*$ ]] || die "EXTRA_DEBS must be space-separated package names"
[[ $CLOUD_INIT_DATASOURCES =~ ^[A-Za-z]+(,[A-Za-z]+)*$ ]] || die "CLOUD_INIT_DATASOURCES must be comma-separated datasource names"
: "${ACCELERATOR:=kvm}"
[[ $ACCELERATOR == kvm || $ACCELERATOR == tcg ]] || die "ACCELERATOR must be kvm or tcg"
: "${BUILD_CPUS:=$(nproc)}"
: "${BUILD_MEMORY_MB:=8192}"

mkdir -p "$1"
out=$(cd "$1" && pwd)
work=${WORK_DIR:-$(mktemp -d)}
mkdir -p "$work"

ib="$work/image-builder"
rm -rf "$ib"
git init -q "$ib"
git -C "$ib" fetch -q --depth 1 "$IMAGE_BUILDER_REPO" "$IMAGE_BUILDER_REF"
git -C "$ib" checkout -q FETCH_HEAD
capi="$ib/images/capi"
[ -f "$capi/packer/qemu/${TEMPLATE_TARGET}.json" ] || die "no image-builder target $TEMPLATE_TARGET at $IMAGE_BUILDER_REF"

# The pinned image-builder pre-pulls the kubeadm images with a kubeadm.k8s.io/v1beta3 config, which kubeadm 1.36
# dropped. Use v1beta4 (kubeadm 1.31 and later), as image-builder main does since db2e0f4101 (2026-08-28, in no
# release yet). The build stops if the file does not have exactly the two expected lines.
kubeadm_cfg="$capi/ansible/roles/kubernetes/templates/etc/kubeadm.yml"
if (( ${minor#1.} >= 31 )); then
  n=$(grep -c '^apiVersion: kubeadm.k8s.io/v1beta3$' "$kubeadm_cfg" || true)
  [ "$n" -eq 2 ] || die "expected 2 kubeadm.k8s.io/v1beta3 lines in $kubeadm_cfg, found $n"
  sed -i 's#^apiVersion: kubeadm.k8s.io/v1beta3$#apiVersion: kubeadm.k8s.io/v1beta4#' "$kubeadm_cfg"
  [ "$(grep -c '^apiVersion: kubeadm.k8s.io/v1beta4$' "$kubeadm_cfg")" -eq 2 ] || die "kubeadm.yml patch to v1beta4 failed"
  echo "image-builder kubeadm.yml: kubeadm.k8s.io/v1beta3 -> v1beta4"
  ib_patch="ansible/roles/kubernetes/templates/etc/kubeadm.yml kubeadm.k8s.io/v1beta3 -> v1beta4"
fi

# Our roles go next to image-builder's, which the playbooks find by name.
[[ $work =~ ^[A-Za-z0-9/._-]+$ ]] || die "work dir path '$work' must not need quoting (ansible extra vars)"
# cloud-init datasources (defaults.env): cks_datasource rewrites the providers role's datasource file,
# cks_datasource_check verifies it after sysprep and writes the report.
ds_report="$work/cks-datasource-report.txt"
rm -f "$ds_report"
cp -r "$here/../ansible/roles/cks_datasource" "$here/../ansible/roles/cks_datasource_check" "$capi/ansible/roles/"
role_vars=" cks_datasource_list=$CLOUD_INIT_DATASOURCES cks_datasource_report=$ds_report"
fb_post="" node_pre="" node_post="cks_datasource" post_sysprep="cks_datasource_check"
# Node kernel (defaults.env).
kernel_report="$work/cks-kernel-report.txt"
rm -f "$kernel_report"
if [ "$KERNEL_PACKAGE" != none ]; then
  cp -r "$here/../ansible/roles/cks_kernel_install" "$here/../ansible/roles/cks_kernel_check" "$capi/ansible/roles/"
  role_vars+=" cks_kernel_package=$KERNEL_PACKAGE cks_kernel_series=$KERNEL_SERIES cks_kernel_report=$kernel_report"
  fb_post=cks_kernel_install node_pre=cks_kernel_check post_sysprep="cks_kernel_check $post_sysprep"
fi

vars="$work/cks-vars.json"
jq -n --arg k "$k8s" --arg minor "$minor" --arg crictl "${CRICTL_VERSION#v}" \
  --arg containerd "${CONTAINERD_VERSION#v}" --arg runc "${RUNC_VERSION#v}" \
  --arg debs "$EXTRA_DEBS" --arg kvars "$role_vars" \
  --arg fb_post "$fb_post" --arg node_pre "$node_pre" --arg node_post "$node_post" --arg post_sysprep "$post_sysprep" \
  --arg accel "$ACCELERATOR" --arg cpus "$BUILD_CPUS" --arg mem "$BUILD_MEMORY_MB" '{
    kubernetes_semver: ("v" + $k), kubernetes_series: ("v" + $minor),
    kubernetes_deb_version: ($k + "-1.1"), kubernetes_rpm_version: $k,
    crictl_version: $crictl, containerd_version: $containerd, runc_version: $runc,
    extra_debs: $debs, ansible_user_vars: ("provider=cloudstack" + $kvars),
    firstboot_custom_roles_post: $fb_post, node_custom_roles_pre: $node_pre, node_custom_roles_post: $node_post,
    node_custom_roles_post_sysprep: $post_sysprep,
    accelerator: $accel, cpus: $cpus, memory: $mem, disk_compression: "true"
  }' > "$vars"
cat "$vars"

# image-builder's deps install ansible with pip --user and packer into images/capi/.local/bin.
export PATH="$HOME/.local/bin:$PATH"
start=$(date +%s)
make -C "$capi" deps-qemu
PACKER_VAR_FILES="$vars" make -C "$capi" "build-${TEMPLATE_TARGET}"
build_s=$(( $(date +%s) - start ))

build_name=$(jq -r .build_name "$capi/packer/qemu/${TEMPLATE_TARGET}.json")
src="$capi/output/${build_name}-kube-v${k8s}/${build_name}-kube-v${k8s}"
[ -s "$src" ] || die "image-builder did not produce $src"
img="$out/cks-node-${build_name}-kube-v${k8s}.qcow2"
mv "$src" "$img"
if [ "$KERNEL_PACKAGE" != none ]; then
  # cks_kernel_check wrote it on the build host after the checks passed; without it the checks did not run.
  [ -s "$kernel_report" ] || die "no kernel report at $kernel_report: the cks_kernel_check role did not run"
  rel=$(sed -n 's/^KERNEL_RELEASE=//p' "$kernel_report")
  [[ $rel == "$KERNEL_SERIES".* ]] || die "kernel $rel is not of series $KERNEL_SERIES: $(cat "$kernel_report")"
  cat "$kernel_report"
fi
# cks_datasource_check wrote it after its checks passed; without it they did not run.
[ -s "$ds_report" ] || die "no datasource report at $ds_report: the cks_datasource_check role did not run"
ds_want=$(jq -cn --arg l "$CLOUD_INIT_DATASOURCES" '$l | split(",")')
ds_got=$(sed -n 's/^CLOUD_INIT_DATASOURCE_LIST=//p' "$ds_report" | jq -c . 2>/dev/null) || ds_got="(not JSON)"
[ "$ds_got" = "$ds_want" ] || die "cloud-init datasource_list $ds_got, expected $ds_want: $(cat "$ds_report")"
cat "$ds_report"
echo "template built in ${build_s}s: $img ($(stat -c %s "$img") bytes)"

base_url=$(jq -r .iso_url "$capi/packer/qemu/${TEMPLATE_TARGET}.json")
base_sums=$(jq -r .iso_checksum "$capi/packer/qemu/${TEMPLATE_TARGET}.json")
base_sha=""
if [[ $base_sums == https://* ]]; then
  base_sha=$(curl -fsSL --retry 3 "$base_sums" | awk -v f="$(basename "$base_url")" '$2 == f || $2 == "*" f {print $1}')
fi
manifest="$img.manifest.txt"
{
  echo "# $(basename "$img")"
  echo "IMAGE_BUILDER=${IMAGE_BUILDER_REPO%.git}/tree/${IMAGE_BUILDER_REF}"
  echo "IMAGE_BUILDER_TARGET=build-${TEMPLATE_TARGET}"
  [ -z "${ib_patch:-}" ] || echo "IMAGE_BUILDER_PATCH=${ib_patch}"
  echo "KERNEL_PACKAGE=${KERNEL_PACKAGE}"
  if [ "$KERNEL_PACKAGE" != none ]; then
    echo "KERNEL_SERIES=${KERNEL_SERIES}"
    cat "$kernel_report"
  fi
  echo "CLOUD_INIT_DATASOURCES=${CLOUD_INIT_DATASOURCES}"
  cat "$ds_report"
  echo "BASE_IMAGE_URL=${base_url}"
  echo "BASE_IMAGE_SHA256=${base_sha:-unknown} (from ${base_sums} after the build)"
  echo "ACCELERATOR=${ACCELERATOR}"
  echo "BUILD_SECONDS=${build_s}"
  [ -z "${GITHUB_RUN_ID:-}" ] || echo "CI_RUN=${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
  [ -z "${GITHUB_SHA:-}" ] || echo "CI_COMMIT=${GITHUB_SHA}"
  echo
  echo "## packer variables"
  jq -r 'to_entries[] | "\(.key)=\(.value)"' "$vars"
  echo
  echo "## qemu-img info"
  qemu-img info "$img"
} > "$manifest"
(cd "$out" && sha256sum "$(basename "$img")" > "$(basename "$img").sha256")
cat "$img.sha256"
