# cks-images

CloudStack Kubernetes Service (CKS) binaries ISOs and node templates, built in GitHub Actions from pinned,
public upstream sources and published as GitHub Releases of this repository.

## What it builds

| Workflow | Output | How |
|---|---|---|
| [Build binaries ISO](.github/workflows/build-iso.yml) | `setup-v<k8s>-calico-x86_64.iso`: the binaries ISO CKS registers with `addKubernetesSupportedVersion` (kubeadm, kubelet, kubectl, CNI plugins, crictl, the control-plane and add-on images, Calico, dashboard, CloudStack CCM, cluster autoscaler) | CloudStack's `scripts/util/create-kubernetes-binaries-iso.sh`, fetched by commit SHA ([`scripts/build-iso.sh`](scripts/build-iso.sh)) |
| [Build node template](.github/workflows/build-template.yml) | `cks-node-ubuntu-2404-kube-v<k8s>.qcow2`: a KVM template for CKS nodes, with kubeadm/kubelet/kubectl, the kubelet unit, CNI plugins, crictl, containerd 2.x, runc, the kubeadm images pre-pulled and the QEMU guest agent; cloud-init datasources ConfigDrive, then CloudStack | [kubernetes-sigs/image-builder](https://github.com/kubernetes-sigs/image-builder) QEMU target, `provider=cloudstack` ([`scripts/build-template.sh`](scripts/build-template.sh)) |

A CKS version that supports node templates (CloudStack with apache/cloudstack#14779) checks the node for the
Kubernetes binaries and skips the install from the ISO when the template already has them; the ISO is still
registered for the version and still supplies the add-on manifests and images.

The images carry only public upstream content. No site configuration (CA certificates, registry mirrors,
credentials) is baked in: CKS applies that at deploy time.

## Pins

All defaults live in [`scripts/defaults.env`](scripts/defaults.env); each can be overridden by a workflow input
or, locally, by an environment variable.

| What | Default |
|---|---|
| Kubernetes | dispatch input, default `1.34.7` |
| ISO builder | `create-kubernetes-binaries-iso.sh` at commit `5a496698e9c20fd5d277d70c5cd8db2850a06912` (apache/cloudstack#14649) |
| CNI plugins / crictl | 1.9.1 / `<kubernetes minor>.0` |
| Calico / dashboard | v3.30.7 / v2.7.0 |
| CloudStack CCM / autoscaler | v1.3.0 / newest release for the Kubernetes minor |
| CloudStack CCM manifest | `deployment.yaml` at the CCM release tag (override below) |
| image-builder | v0.1.55, commit `7ffb9b7f1f26cd66891874463cc9411e3633325f`, target `qemu-ubuntu-2404-cloudimg` |
| containerd / runc | 2.3.7 (LTS) / 1.5.3 |
| Node kernel | `linux-virtual-hwe-24.04`, must boot the 7.0 series; every other kernel removed ([`ansible/roles/`](ansible/roles)); `none` keeps the cloud image's GA kernel |
| cloud-init datasources | `ConfigDrive,CloudStack`, in that order, so nodes come up on networks whose DHCP, DNS and user data come from a config drive as well as on ones served by the virtual router (image-builder's `provider=cloudstack` sets `CloudStack` only); the build fails unless ds-identify and cloud-init both read exactly this list ([`ansible/roles/`](ansible/roles)) |
| Extra packages | `qemu-guest-agent` (the CloudStack KVM agent waits for it on every CKS node start) |
| `actions/checkout` | by commit SHA (v5.0.1) |

## How to dispatch

From the Actions tab: pick a workflow, **Run workflow**, set the Kubernetes version (and any overrides).
From the command line:

```bash
gh workflow run build-iso.yml      -R bhouse-nexthop/cks-images -f kubernetes_version=1.34.7
gh workflow run build-template.yml -R bhouse-nexthop/cks-images -f kubernetes_version=1.34.7
```

The optional `request_id` input only goes into the run name (`Build binaries ISO <version> <request_id>`), so a
script that dispatches several runs at once can tell which run is its own.

### CCM manifest override

The builder takes the CloudStack CCM manifest (`deployment.yaml`) from the release tag of
`apache/cloudstack-kubernetes-provider` given by `ccm_version`. To ship a manifest change before the provider
releases it, set `ccm_manifest_url` (environment `CCM_MANIFEST_URL`) to the file at a fixed commit or to a
release asset, together with its `ccm_manifest_sha256` (required):

```bash
gh workflow run build-iso.yml -R bhouse-nexthop/cks-images -f kubernetes_version=1.34.7 \
  -f ccm_manifest_url=https://raw.githubusercontent.com/<owner>/cloudstack-kubernetes-provider/<40-hex commit>/deployment.yaml \
  -f ccm_manifest_sha256=<sha256 of that file>
```

* The URL must be `https://raw.githubusercontent.com/<owner>/<repo>/<40-hex commit>/...` or a GitHub release asset
  (`https://github.com/<owner>/<repo>/releases/download/...`); a branch or tag name is refused. Because a branch
  can be named like a commit and a release asset can be replaced, the sha256 is what pins the file: the build
  stops when it does not match, so it cannot change under the same inputs.
* The file is downloaded once, its sha256 checked, and the pinned builder is edited to copy it in
  place of its own download (the build stops if the builder's lines are not found exactly once). The builder
  still sets the container image to `apache/cloudstack-kubernetes-provider:<ccm_version>`, so the manifest must
  run with that image.
* The ISO's manifest records the override (`CCM_MANIFEST_OVERRIDE_URL`, `CCM_MANIFEST_OVERRIDE_SHA256`, also in
  the release notes), and the ISO's own `versions.txt` has it as `CCM_MANIFEST_URL`.

Left empty, the build is unchanged.

The ISO build takes about 3 minutes; the template build about 20 minutes on a hosted runner with KVM (it falls
back to much slower TCG emulation, with a warning, when `/dev/kvm` is missing). Set `publish` to false for a
build without a release.

## Where outputs go

Each run with `publish` set creates a prerelease on this repository, tagged
`cks-iso-v<k8s>-<run id>-<attempt>` or `cks-template-v<k8s>-<run id>-<attempt>`, with three assets:

* the image (`.iso` or `.qcow2`, the qcow2 compressed),
* `<image>.sha256`: its sha256,
* `<image>.manifest.txt`: what is in it. ISO: the builder URL, the builder's `versions.txt` and a sha256 and size
  for every file in the ISO. Template: the image-builder commit and target, the base cloud image and its
  sha256, the packer variables and `qemu-img info`.

Release assets are public URLs that need no token and do not expire, so CloudStack can register them directly
(or from a local mirror). GitHub limits a release asset to 2 GiB: an image at or over 2000 MiB is uploaded as
`<image>.part00`, `.part01`, ... (the release notes say so); join them with `cat <image>.part* > <image>` and
check with `sha256sum -c <image>.sha256`. The ISOs (about 1 GB) and the compressed templates (about 1.7 GB)
fit in one asset today.

```bash
gh release download <tag> -R bhouse-nexthop/cks-images -D out && (cd out && sha256sum -c ./*.sha256)
```

## Local builds

The scripts run the same outside Actions, e.g. in an `ubuntu:24.04` container:

```bash
./scripts/build-iso.sh out 1.34.7        # needs sudo ctr (running containerd), genisoimage, xorriso, curl, git
ACCELERATOR=kvm ./scripts/build-template.sh out 1.34.7   # needs qemu, make, jq, python3-venv, ...; see the header
```

## Licence

Apache License 2.0, the same as Apache CloudStack. See [LICENSE](LICENSE).
