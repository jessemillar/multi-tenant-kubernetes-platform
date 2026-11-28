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
| [OpenTofu](https://opentofu.org/docs/intro/install/) | Production infrastructure as code | 1.13.9 |
| [jq](https://jqlang.github.io/jq/download/) | Reads the Keycloak realm, which is the source of truth for users and groups | 1.8.2 |
| [OpenSSL](https://openssl-library.org/source/) | Generates the local CA and the Keycloak server certificate. Usually already installed | 4.1.0 |
| [krew](https://krew.sigs.k8s.io/docs/user-guide/setup/install/) | Installs the `oidc-login` kubectl plugin | 0.5.0 |

The Kubernetes version does not depend on your `kind` version. The node image
is pinned by digest in `platform/config.env` and passed to
`kind create cluster --image`, so every reviewer gets the same cluster the
platform was built and tested against.

### Arch Linux

Every tool is in the official repositories:

```bash
sudo pacman -S --needed kubectl helm kind opentofu jq cilium-cli krew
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

### Host entry

One line has to be added to your machine's `/etc/hosts`. This is the only step
in the whole setup that needs root:

```bash
echo "127.0.0.1 keycloak.platform.local" | sudo tee -a /etc/hosts
```

**Why this is necessary.** An OIDC token carries the URL of whoever issued it,
and the API server rejects any token whose issuer string does not match its
own configuration byte for byte. So Keycloak must be reachable at one identical
URL from two places that sit in different network namespaces: your browser, on
the host, and the API server, inside the cluster. A single hostname resolved
differently on each side is what makes that possible.

| Resolved from | Points at | How traffic gets there |
| --- | --- | --- |
| Your machine | `127.0.0.1` | kind forwards host port 8443 to the node's NodePort 30443 |
| The cluster node | `10.96.100.100` | directly to Keycloak's Service, whose ClusterIP is pinned to that address |

The node side of this is handled automatically during `make up`. Only the host
side needs you.

Alternatives were considered and rejected. Raw node IPs work but are not stable
across a cluster rebuild, and the API server needs the issuer URL at creation
time, before any node exists. A public wildcard domain such as `localtest.me`
would remove the sudo step but makes a local cluster depend on third-party DNS
resolution. NodePorts are not reachable over `127.0.0.1` from the node itself,
which is hardening from CVE-2020-8558, so the obvious `localhost` approach does
not work either.

`make down` prints a reminder to remove the line. It is not removed for you,
since editing `/etc/hosts` on your behalf is not something a teardown script
should be doing silently.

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
