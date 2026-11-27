# Multi-tenant Kubernetes platform

A multi-tenant Kubernetes platform for independent application teams, built to
run in a PCI DSS regulated environment. The platform runs locally on
[kind](https://kind.sigs.k8s.io/), with OpenTofu describing the equivalent
production cluster on AWS.

See [docs/assignment.md](docs/assignment.md) for the original brief.

## Prerequisites

Docker must be running, and your user must be in the `docker` group. Everything
else is a CLI tool.

| Tool | Purpose | Verified against |
| --- | --- | --- |
| [Docker](https://docs.docker.com/engine/install/) | Container runtime backing the kind cluster | 29.8.1 |
| [kubectl](https://kubernetes.io/docs/tasks/tools/) | Cluster CLI | 1.37.2 |
| [kind](https://kind.sigs.k8s.io/docs/user/quick-start/#installation) | Local Kubernetes cluster | 0.33.0 |
| [Helm](https://helm.sh/docs/intro/install/) | Installs platform components and the tenant chart | 4.3.0 |
| [Cilium CLI](https://docs.cilium.io/en/stable/gettingstarted/k8s-install-default/) | Installs and verifies the CNI | 0.19.6 |
| [Argo CD CLI](https://argo-cd.readthedocs.io/en/stable/cli_installation/) | GitOps CLI used during onboarding | 3.6.2 |
| [OpenTofu](https://opentofu.org/docs/intro/install/) | Production infrastructure as code | 1.13.9 |
| [Kustomize](https://kubectl.docs.kubernetes.io/installation/kustomize/) | Manifest overlays | 5.8.3 |
| [yq](https://github.com/mikefarah/yq#install) | Reads tenant definitions in scripts | 4.54.1 |
| [krew](https://krew.sigs.k8s.io/docs/user-guide/setup/install/) | Installs the `oidc-login` kubectl plugin | 0.5.0 |

### Arch Linux

Every tool is in the official repositories:

```bash
sudo pacman -S --needed kubectl helm kind opentofu kustomize go-yq argocd cilium-cli krew
```

Note that Arch names the Cilium binary `cilium-cli`, while upstream
documentation calls it `cilium`.

### Other platforms

Follow the upstream links in the table above. The platform does not depend on
any Arch-specific behaviour.

### kubectl OIDC plugin

Tenants authenticate to the cluster through an OIDC provider rather than a
static kubeconfig, which requires the
[`oidc-login`](https://github.com/int128/kubelogin) kubectl plugin. Install it
with krew:

```bash
kubectl krew install oidc-login
```

krew installs plugins under its own root rather than anywhere already on your
`PATH`, so add this to your shell profile. Without it the plugin is installed
but `kubectl oidc-login` resolves to nothing:

```bash
export PATH="${KREW_ROOT:-$HOME/.krew}/bin:$PATH"
```

Verify the plugin is visible before going further:

```bash
kubectl oidc-login --version
```

## Setup

Not yet written.

## Teardown

Not yet written.

## Onboarding a tenant

Not yet written.

## Offboarding a tenant

Not yet written.

## Design

Not yet written.
