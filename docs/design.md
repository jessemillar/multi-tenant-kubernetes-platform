# Design

Decisions, the alternatives rejected, and where this design stops holding.

> Status: in progress. Authorization, network isolation, onboarding, the scale
> analysis, and the compliance gap write-up are still being written.

## Scope

A multi-tenant Kubernetes platform hosting independent application teams, some
of which handle cardholder data, so the platform must support PCI DSS
compliance at the platform layer. It runs locally on kind. OpenTofu describes
the equivalent production cluster on AWS.

"At the platform layer" is a boundary worth stating plainly. The platform
provides controls that tenant applications inherit: identity, isolation,
segmentation, policy enforcement, audit. It does not make a tenant's
application compliant. A team that logs a PAN to stdout is non-compliant on a
perfectly compliant platform. What the platform owes them is that the
non-compliance is theirs alone and cannot spread.

## Where the truth lives

Three files answer three different questions, and keeping them apart is a
deliberate choice rather than an accident of layout.

| File | Answers |
| --- | --- |
| `platform/keycloak/realm-platform.json` | Who exists, and which groups they are in |
| `tenants/<name>.yaml` | Which tenants exist, and their shape: quota, CDE status, network |
| `platform/rbac/tenant-clusterrole.yaml` | What any tenant group may do inside its namespace |

Someone joining a team is an identity change, not a cluster change. A tenant's
quota changing is a cluster change, not an identity change. The permission
model itself changes rarely and belongs to the platform team. Separating them
means group membership can be managed by whoever runs the identity provider,
with no cluster access at all, which is both an operational win and what PCI
DSS requirement 7 expects of access administration.

The realm JSON is a seed, not a database. Keycloak imports it at startup. In
production the store is PostgreSQL and users arrive by federation from the
corporate identity provider, with this file only bootstrapping the client and
groups. It exists in this form so the platform can be reproduced with no
external accounts.

**The join between the three is a string.** The realm defines a group
`tenant-compycore`. The chart derives the RoleBinding subject
`oidc:tenant-compycore` from `name: compycore` in the tenant file. They match
by convention, and nothing validates that they do. Onboarding a tenant whose
group does not exist in the realm produces a healthy-looking namespace that
nobody can reach, with no error anywhere. That gap is listed in the compliance
write-up.

## Tenancy model

**Decision: one namespace per tenant, with cardholder-data tenants pinned to
dedicated, tainted nodes.**

At 3 tenants growing to 15, namespace-per-tenant is the right granularity.
Namespaces give scoped RBAC, quotas, and policy attachment points for almost no
operational cost.

The PCI dimension is what makes the node pinning necessary rather than
decorative. Namespaces are not a hard security boundary: the kubelet and the
container runtime run as root on the node, outside any container, and can read
every pod's filesystem, mounted secrets, and environment. An auditor can
therefore argue that every workload sharing a node with a cardholder-data
workload sits inside the cardholder data environment. That would drag the
entire platform into scope for quarterly vulnerability scans and annual
penetration testing.

Pinning CDE tenants to their own nodes keeps that scope to a known, small set
of machines. It is a cost argument as much as a security one.

**Rejected: cluster per tenant.** Correct at thousands of tenants and the
strongest isolation available, but at 15 tenants it multiplies control planes,
upgrades, and certificate rotations by fifteen for isolation that node pinning
already provides at the level PCI actually asks about.

**Rejected: vcluster.** Genuinely good isolation of the control plane, and it
solves the cluster-scoped-resources problem elegantly. Rejected because it adds
an operational surface that itself has to be understood, patched, and defended
to an auditor, and it does nothing for the data-plane scope question that
drives PCI cost.

## Local cluster and CNI

**Decision: kind, with the default CNI disabled and Cilium installed in its
place.**

This is not a preference. kind's default CNI, kindnet, does not implement
NetworkPolicy at all. A default-deny policy applied against it is accepted by
the API server, stored in etcd, appears in `kubectl get`, and blocks nothing.
Tenant network isolation would have been fiction.

This is the general point that makes `make verify` necessary: NetworkPolicy is
an API object, not an implementation. The API server only validates and
persists it. Enforcement belongs entirely to the CNI. A platform claiming
isolation has to demonstrate it, not assert it.

**Rejected: Calico.** Equally capable for this use case. Cilium was chosen for
eBPF enforcement, identity-based rather than IP-based policy, and a clearer
path to layer 7 policy later.

**Trade-off accepted: kube-proxy is left in place** rather than using Cilium's
kube-proxy replacement, which would be faster and is the better production
choice. Replacing it changes how NodePort traffic is handled, and the Keycloak
NodePort is on the critical path for authenticating to the cluster at all.
Not a risk worth taking for a local demo.

## Authentication

**Decision: self-hosted Keycloak, realm imported from a committed JSON file,
kubectl authenticating through the `oidc-login` plugin.**

No static credential exists anywhere in the system. The kubeconfig handed to a
tenant contains no secret, only instructions to obtain a token interactively.
It is safe to commit to a repository. That is a direct answer to PCI DSS
requirement 8.2.1, which prohibits shared and generic accounts.

**Rejected: Dex with a GitHub connector.** Lighter and very idiomatic, but
every reviewer would have to register their own GitHub OAuth application and
edit configuration before they could log in, which undermines the
reproducibility requirement.

**Rejected: client certificates.** They cannot be revoked without rebuilding
the cluster CA, cannot carry group membership without reissuing, and are
precisely the static credential the brief forbids.

### The issuer URL

An OIDC token carries the URL of its issuer, and the API server rejects any
token whose issuer does not match its configuration byte for byte. So Keycloak
must be reachable at one identical URL from two places in different network
namespaces: the user's browser on the host, and the API server on the node.

The solution is a single hostname, `keycloak.platform.local:8443`, resolved
differently on each side. The host resolves it to `127.0.0.1`, where kind
forwards port 8443 to the node's NodePort. The node resolves it to the
Service's pinned ClusterIP. Pinning the ClusterIP rather than letting
Kubernetes allocate one is what allows the node's hosts entry to be written
immediately after cluster creation, before Keycloak exists.

**Rejected: `localhost:8443` on both sides.** The obvious approach, and it does
not work. NodePort services are not reachable over `127.0.0.1` from the node
itself, which is hardening introduced for CVE-2020-8558. Verified empirically
rather than assumed.

**Rejected: the node's own IP address.** Works from both sides on Linux, but
node IPs are not stable across a cluster rebuild, and the API server needs the
issuer URL at creation time, before any node exists.

**Rejected: a public wildcard domain such as `localtest.me`.** Would remove the
one `sudo` step in setup, at the cost of making a local cluster depend on
third-party DNS resolution.

### Deferred: structured authentication configuration

The API server is configured with the `--oidc-*` flags, which have been
deprecated since Kubernetes 1.30 in favour of `--authentication-config` and an
`AuthenticationConfiguration` file. The flags still work in 1.37 and are
simpler, so they were used to get a working login first.

The migration matters for more than tidiness. The flags accept exactly one
issuer. `AuthenticationConfiguration` accepts multiple JWT authenticators,
which is what would allow a realm per tenant, or a tenant federating their own
corporate identity provider. That becomes relevant well before 5,000 tenants.

### The identity provider runs inside the cluster it secures

This is a circular dependency, and it is visible every time the platform
starts. The API server is configured with an issuer URL and tries to fetch
Keycloak's signing keys immediately. Keycloak is a pod, so it needs a CNI,
which needs a cluster, which needs the API server. For the first few minutes
the issuer does not exist and every retry logs a failure.

It is not fatal because the authenticator initializes asynchronously and
retries indefinitely. That is deliberate upstream behaviour: an unreachable
identity provider taking down the control plane would turn a brief IdP outage
into a total outage.

The consequence matters more than the log noise. **While Keycloak is down, no
tenant can authenticate, but certificate holders still can.** That is the
reason the cluster admin certificate is a break-glass credential kept in a
safe rather than something to eliminate: it is the only way into a cluster
whose identity provider is the broken component.

Running the identity provider outside the cluster removes the circularity
entirely, and is what a production deployment should do. Keycloak is
self-hosted here so the platform reproduces on any laptop with no external
accounts, which the brief asks for explicitly. The trade-off is named rather
than hidden.

### Keycloak in development mode

Keycloak runs with `start-dev` against in-memory H2. The realm is re-imported
on every start, which makes the environment reproducible but means anything
created through the admin console is lost on restart. Production would run
`start --optimized` against PostgreSQL with persistent storage.

MFA is not enabled. PCI DSS requires it for all access into the cardholder data
environment, and Keycloak supports it as a realm-level required action. It is
left off because enrolling TOTP in a live demo adds friction without
demonstrating anything architectural. This is listed in the compliance gaps.

### Session lifetimes

PCI DSS 8.2.8 requires re-authentication after 15 minutes of idle, so sessions
idle out at 15 minutes. Tokens live 5 minutes and are refreshed silently in
the background, so an engineer logs in once and keeps working for up to the
8 hour session maximum. It is idleness that forces a new login, not elapsed
time.

The token lifetime has to sit comfortably inside the idle timeout. Setting
both to 15 minutes, which was the first attempt, leaves no refresh window: the
token expires at the same instant the session is considered idle, so the
silent refresh fails exactly when it is needed and the user is thrown into a
browser login. Short token, longer session.

Applying a 15 minute idle timeout to every tenant is stricter than the
standard requires, since tenants not handling cardholder data are out of PCI
scope entirely. Differentiating would mean a separate Keycloak client per
scope, which is the same work as supporting multiple authenticators, and is
recorded as a gap rather than pretended away.

### Revocation

The API server verifies tokens offline and never calls back to Keycloak during
a request, so an issued token cannot be cancelled. What that costs depends on
what is being revoked:

| Action | Takes effect | Why |
| --- | --- | --- |
| Delete the RoleBinding | Immediately | Authorization is evaluated on every single request |
| Remove from the Keycloak group | Within 5 minutes | The group is baked into the token until it expires |
| Disable the user in Keycloak | Within 5 minutes | Existing token stays valid, refresh is refused |

The worst case is therefore the token lifetime, five minutes, not the eight
hour session maximum. That maximum governs how long someone can keep
refreshing before being forced through a browser login again. It is not how
long a token stays valid.

The instant kill switch is removing the RBAC binding, because authentication
being cached does not mean authorization is. Every request is authorized
afresh.

## Bootstrap tier versus GitOps tier

> Partly built. Cilium and Keycloak are installed by the Makefile as
> described. Argo CD, and the GitOps tier above it, are not yet in the repo.

Cilium, Keycloak, and Argo CD are installed imperatively by the Makefile.
Everything above them is managed declaratively by Argo CD.

This looks inconsistent for a GitOps platform, and the line is deliberate.
Argo CD is pods. Pods cannot get an IP or reach the API server before a CNI
exists, so Argo CD cannot install the CNI, and it cannot install itself.
GitOps has to start somewhere. The useful question is not whether everything is
in Git but whether the boundary is explicit.

In production that bootstrap tier belongs to the cluster provisioner. The
OpenTofu module here stops at infrastructure: a Helm provider would have to
authenticate against a cluster that does not exist at plan time, and the brief
requires a clean plan. Addons would be a second apply. The Makefile stands in
for both locally.

## Infrastructure as code

**Decision: OpenTofu rather than Terraform.**

The brief accepts either and the HCL is identical. OpenTofu encrypts state
client-side, where Terraform leaves that to the backend and S3 with SSE-KMS
still shows plaintext to anyone holding bucket read. Not exercised here: this
plans and never applies, so no state is written. Licensing is the other half
of the reason.

## Reproducibility

Every component version is pinned in `platform/config.env`, which the
Makefile includes and scripts can source. Pinning a Helm chart version
transitively pins its images, because the charts carry digest-pinned
references, so a reviewer running this next month gets byte-identical
containers rather than whatever a tag points at that day.

Generated material, TLS keys in particular, is written to a gitignored
`.local/` directory and never committed.

## Onboarding and offboarding

> Incomplete. The tenant chart and the ApplicationSet are not built yet.

**Decision: a tenant is a YAML file in `tenants/`.** An Argo CD ApplicationSet
with a git generator expands each file into a namespace, resource quota, limit
range, RBAC bindings, default-deny network policies, Pod Security Admission
labels, and an Argo CD AppProject. Onboarding is a merged pull request.
Offboarding is a deleted file, with Argo CD pruning everything the file
produced.

That makes both operations reviewable, auditable, and revertible by people who
are not cluster administrators, which matters for PCI change control. The
record of who granted a tenant access, when, and who approved it is the git
history rather than a ticket describing a manual `kubectl` session.

### Credential distribution stops being a problem

Each tenant user gets a kubeconfig from `scripts/gen-kubeconfig.sh`. It
contains no credential, only the address of the cluster, two CA public
certificates, and an instruction to run `kubectl oidc-login`.

This is worth stating explicitly because of what it removes. Distributing a
static token is itself a security control: it needs a confidential channel,
rotation, an inventory of who holds which token, and revocation when someone
leaves. None of that applies here. The file can be emailed, posted in Slack,
or committed to the tenant's own repository, because holding it grants nothing
without an interactive login against Keycloak.

Access is granted and removed entirely through Keycloak group membership and
the RBAC bindings generated from the tenant file. The kubeconfig never needs
to be reissued or recalled.

## Still to write

- Authorization: the RBAC model and why admission control is required alongside it
- Network isolation: default-deny and the explicit allow mechanism
- Onboarding and offboarding
- Scale: what changes at 15 tenants and at 5,000
- Compliance: control mapping and the gap write-up
- Optional extras: noisy neighbours and internal-only services
