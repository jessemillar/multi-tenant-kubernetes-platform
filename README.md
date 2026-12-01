# Multi-tenant Kubernetes platform

A multi-tenant Kubernetes platform for independent application teams, built to
run in a PCI DSS regulated environment. The platform runs locally on
[kind](https://kind.sigs.k8s.io/), with OpenTofu describing the equivalent
production cluster on AWS.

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
| [oidc-login](https://github.com/int128/kubelogin) | The kubectl credential plugin that performs the OIDC browser login | 1.36.4 |

The Kubernetes version does not depend on your `kind` version. The node image
is pinned by digest in `platform/config.env` and passed to
`kind create cluster --image`, so every reviewer gets the same cluster the
platform was built and tested against.

### Arch Linux

Every tool but `oidc-login` is in the official repositories. That one comes
from krew, covered below.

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

Install the tools above, then add the host entry. This is required and
`make up` fails partway through without it:

```bash
echo "127.0.0.1 keycloak.platform.local" | sudo tee -a /etc/hosts
```

See [Host entry](#host-entry) for why a single hostname has to resolve two
different ways, and why the alternatives do not work. It is the only step in
the whole setup that needs root.

Then:

```bash
make up
```

About five minutes. In order, it generates a local CA and Keycloak server
certificate, creates the kind cluster, applies the shared ClusterRoles,
applies the admission policy that pins cardholder data workloads to the
reserved nodes, installs Cilium, deploys Keycloak, and installs Argo CD with
the tenant ApplicationSet. The order is not incidental and `make help` lists
every target if you want to run them individually.

To watch it happen, in a second pane:

```bash
make watch
```

Then confirm it came up correctly:

```bash
make status      # 9 assertions about the platform itself
make verify      # 25 assertions that tenant isolation actually holds
```

Both exit non-zero on failure, so they work as gates and not just as
something to read. `make verify` sends real packets between two tenants
rather than asking the API server what it would allow, because a
NetworkPolicy applied to a CNI that ignores NetworkPolicy looks identical to
one being enforced.

### Logging in as a tenant

```bash
make kubeconfig USER_NAME=mike
KUBECONFIG=.local/kubeconfig-mike kubectl get pods
```

A browser opens. The realm ships three users, all with the password
`Tenant-Demo-2026`:

| User | Group | Can reach |
| --- | --- | --- |
| `mike` | `tenant-compycore` | `tenant-compycore` only |
| `bob` | `tenant-globex` | `tenant-globex` only |
| `pat` | `platform-admins` | nothing by default; the group exists to be bound |

The kubeconfig contains no credential. It holds the cluster address, two CA
certificates, and an instruction to log in interactively, so it is safe to
email or commit.

## Teardown

```bash
make down
```

Deletes the cluster and everything in it. The `/etc/hosts` line is left
behind deliberately, since editing it on your behalf is not something a
teardown should do quietly. Remove it by hand when you are finished:

```bash
sudo sed -i '/keycloak.platform.local/d' /etc/hosts
```

Generated material lives in `.local/` and is gitignored. Delete it to start
completely fresh; `make up` regenerates it.

## Onboarding a tenant

A tenant is a file in `tenants/`. Argo CD watches that directory and builds
whatever it finds there, so **the commit is what onboards the tenant**, not
any command run against the cluster.

**1. Give them an identity.** Add a group and at least one member to
`platform/keycloak/realm-platform.json`, then re-import:

```bash
make keycloak
```

This step exists because people are not tenants. A tenant is a namespace; a
person is a group membership. Skipping it produces a perfectly healthy
namespace that nobody can log into, which is why `make onboard` refuses when
the group has no members.

**2. Create the tenant file.**

```bash
make onboard TENANT=acme
```

That writes `tenants/acme.yaml` taking every default. Edit it before
committing if the tenant handles cardholder data (`cde: true`), needs a
different quota, or needs to reach another tenant. `charts/tenant/values.yaml`
documents every field.

**3. Commit and push.**

```bash
git add tenants/acme.yaml && git commit -m "Onboard acme" && git push
```

Argo CD polls, so this takes a couple of minutes. To skip the wait:

```bash
make refresh
```

**4. Confirm.**

```bash
make status
make verify TENANT=acme
```

That creates the namespace, a ResourceQuota, a LimitRange, a RoleBinding
tying the Keycloak group to the tenant role, default-deny NetworkPolicies,
and Pod Security Admission labels at `restricted`.

> **Running this from a clone you cannot push to?** Argo CD reads the
> repository named by `TENANT_REPO_URL` in `platform/config.env`, so
> onboarding your own tenant means pointing it somewhere you control. Fork
> the repository, change that one value, and run `make up`. The two shipped
> tenants work without any of that.

## Offboarding a tenant

```bash
make offboard TENANT=acme
git commit -am "Offboard acme" && git push
make refresh
```

`make offboard` deletes the file and nothing else. Argo CD prunes the
namespace and everything in it when the deletion is pushed, so the commit is
both the action and the record of who removed the tenant and when.

Running `helm uninstall` instead would appear to work and then silently
revert, because Argo CD would recreate what it had been told to maintain.

Two things it deliberately leaves alone:

- **The Keycloak group.** Access ends the moment the RoleBinding is pruned,
  since authorization is evaluated on every request, so the group is left
  inert rather than dangerous. Removing it belongs to whoever runs the
  identity provider, who needs no cluster access at all.
- **The shared `platform:tenant` ClusterRole**, which belongs to the platform
  rather than to any one tenant.

## Design

- [`docs/design.md`](docs/design.md) covers the decisions, the alternatives
  rejected, how the design changes between 3 and 5,000 tenants, and the
  compliance gaps.
- [`tofu/README.md`](tofu/README.md) covers the production cluster, resource
  by resource, and what it deliberately leaves out.
- [`docs/pci-reference.md`](docs/pci-reference.md) maps PCI DSS against this
  platform and says which requirements are not a platform's to answer.
