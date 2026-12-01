# Design

Decisions, the alternatives rejected, and where this design stops holding.
Fuller reasoning is commented beside the code it describes: `tofu/README.md`
for the production cluster, `platform/kind/cluster.yaml` for the issuer,
`platform/cilium/values.yaml` for the CNI, `platform/admission/` for CDE
pinning.

## Scope

A multi-tenant Kubernetes platform for independent application teams, some
handling cardholder data. It runs locally on kind, and OpenTofu describes the
equivalent production cluster on EKS. "PCI compliant at the platform layer"
is a boundary worth stating: the platform provides controls tenants inherit,
identity, isolation, segmentation and audit, and cannot make a tenant's
application compliant. What it owes them is that a
team logging a PAN to stdout has a failure that is theirs alone and cannot
spread.

## Tenancy

**Namespace per tenant, with cardholder-data tenants pinned to dedicated,
tainted nodes.**

At 3 tenants growing to 15, namespaces give scoped RBAC, quotas and policy
attachment points for almost no operational cost. Pinning is what makes that
defensible for PCI: the kubelet runs as root and can read every pod on its
node, so an auditor can place everything sharing a node with cardholder data
inside the CDE. The reserved nodes carry a label that pins CDE workloads on
and a taint that keeps everything else off, and since neither reaches a
tenant's pod spec, a `MutatingAdmissionPolicy` injects the nodeSelector and
toleration at admission, keyed off the namespace label the chart renders from
the tenant file's `cde` flag. Leaving that to tenants would make a scope
boundary depend on every tenant remembering to opt in. `make verify` proves
both directions.

**Rejected: Kyverno or a mutating webhook.** `MutatingAdmissionPolicy` is GA
and enabled by default, so pinning is a declaration rather than a controller
to run and certificates to rotate.

**Rejected: cluster per tenant.** Correct at thousands. At 15 it multiplies
control planes, upgrades and certificate rotations fifteenfold, for isolation
pinning already provides.

**Rejected: vcluster.** Good control-plane isolation, and it solves
cluster-scoped resources elegantly, but it is more surface to defend to an
auditor and does nothing for the data-plane scope question that drives PCI
cost.

## Authentication

**Self-hosted Keycloak, realm imported from a committed JSON file, kubectl
authenticating through the `oidc-login` plugin.**

No static credential exists anywhere. The kubeconfig holds the cluster
address, two CA certificates and an instruction to log in interactively, so it
can be emailed or committed: no distribution channel, no rotation, no
inventory of who holds which token, no recall when someone leaves (8.2.1).
Sessions idle out at 15 minutes (8.2.8) while tokens live 5 and refresh
silently. Revocation is the subtle part, since the API server verifies tokens
offline. Deleting a RoleBinding is immediate and group removal waits out the
token, but **Argo CD self-heal restores a deleted binding within seconds**,
which makes revocation at the identity layer the clean break-glass path.

**Rejected: Dex with a GitHub connector**, because every reviewer would have
to register their own OAuth application, breaking reproducibility.

**Rejected: client certificates.** Not revocable without rebuilding the
cluster CA, cannot carry group membership without reissuing, and exactly the
static credential the brief forbids.

**Accepted circularity:** the identity provider runs inside the cluster it
secures, so the admin certificate stays as break-glass. Production runs it
outside.

## Authorization

**One `platform:tenant` ClusterRole, bound per namespace by a RoleBinding,
with a group as the subject rather than a user.**

A RoleBinding rather than a ClusterRoleBinding confines the role to one
namespace, and no person is named in cluster state, so the audit trail lives
in the identity provider. RBAC is additive with no deny rule, so the content
is what is absent: **cluster-scoped resources are unreachable by
construction**, since a RoleBinding cannot grant them at all. Withheld inside
the namespace are write on NetworkPolicies, quota, LimitRanges, Roles,
RoleBindings and ServiceAccounts, plus `pods/exec`, `pods/attach` and
`pods/portforward`, because a shell in a running pod bypasses every admission
policy applied at creation and a forwarded database port reaches the same data
by another route. RBAC alone is insufficient, though: it decides whether a
tenant may create a Service, not whether that Service may be a LoadBalancer.
ResourceQuota caps `services.nodeports` and `services.loadbalancers` at zero
and makes resource requests mandatory, with a LimitRange supplying defaults so
a first deployment is not rejected by a rule nobody can see.

**Rejected: Kyverno or an admission policy engine.** Every policy it would
carry is already enforced: NodePort and LoadBalancer by quota, NetworkPolicy
edits by RBAC omission, limits by LimitRange, and cross-namespace secret
references by Kubernetes, which has no field for them. A second mechanism
duplicating the first is another component to patch and defend to an auditor.

## Network isolation

**Default deny, both directions, on every tenant namespace, enforced by
Cilium.**

kindnet, kind's default, does not implement NetworkPolicy at all: the policy
is accepted, stored, and enforces nothing. Enforcement belongs to the CNI, so
`make verify` sends real packets, asserting that cross-tenant traffic fails
and same-namespace traffic succeeds, since a blocked-only test would also pass
against a CNI dropping everything. An exception takes a reviewed change to two
tenant files, ingress on the receiver and egress on the sender, so neither
tenant can open a path alone. CDE tenants get no internet egress, and
elsewhere the allowance subtracts the RFC 1918 ranges.

**Rejected: Calico**, equally capable here. Cilium for eBPF enforcement,
identity-based rather than IP-based policy, and a clearer path to layer 7.

## Onboarding and offboarding

**A tenant is a file: `tenants/<name>.yaml`**, expanding into a namespace,
quota, LimitRange, RBAC bindings, default-deny policies and Pod Security
Admission at `restricted`. A tenant accepting every default is one line. An
Argo CD ApplicationSet with a git generator over `tenants/` turns each file
into an Application, so the commit onboards and deleting the file offboards,
while `make onboard` and `make offboard` touch nothing in the cluster. The git
history is then the change-control record 6.5.1 expects, and one shared
AppProject bounds every tenant Application to `tenant-*` namespaces and to
this repository.

Tenant files are approved by the platform team, so review is a control:
`.github/CODEOWNERS` plus branch protection, because Argo CD applies whatever
is on the tracked branch. Review is trusted only with what fails loudly. An
oversized quota shows up within minutes as pods go Pending, while a file
binding `cluster-admin` fails silently, so the chart hardcodes the bindable
ClusterRoles and the identity provider group prefix rather than exposing them
as values.

The honest limit: `make onboard` refuses a tenant whose Keycloak group is
empty and Argo CD does not, so a file committed directly produces a healthy
namespace nobody can log into. That check belongs where the merge happens.
Separately, Cilium, Keycloak, the shared ClusterRoles and Argo CD itself are
installed by the Makefile rather than reconciled, since Argo CD is pods and
pods need a CNI, so it can install neither the CNI nor itself. In production
that tier belongs to the cluster provisioner.

## Scale: 3, 15, 5,000

**To 15, nothing structural changes.** Namespace-per-tenant holds, a tenant
stays one file, and RBAC is already per-namespace. What changes is sizing,
since the quotas are set against one laptop.

**The first thing to give way is the reviewer, not the software.** Onboarding
leans on an engineer who knows what a sensible quota looks like and whether a
team really handles cardholder data, which becomes the bottleneck somewhere in
the hundreds. Removing the human is what makes the omitted guardrails
compulsory: a quota ceiling enforced by the chart, and `cde` carried as an
attribute of the team rather than self-declared. Review is a control with a
scale ceiling, and schema validation is what replaces it.

**Into the hundreds, three things break.** The `--oidc-*` flags accept exactly
one issuer, so `--authentication-config` and multiple JWT authenticators are
what allow a realm per tenant, or a tenant federating its own corporate
identity provider. Before that, one realm holding a group per tenant becomes
an administrative bottleneck. And one Argo CD runs out of room, repo-server
first, since it clones, renders and diffs every multi-source Application.

**At 5,000, namespace-per-tenant on one cluster is the wrong shape**, because
one API server and one etcd are a shared failure domain for 5,000 unrelated
teams. The move is a cell architecture: many clusters of a few hundred tenants
each, with placement as a platform concern and the tenant file unchanged. That
is also the Argo CD fix rather than a second one, since its controller shards
by cluster. PCI pushes the same way, because the CDE becomes its own cluster
rather than a node pool.

## Compliance

Every PCI DSS requirement is inherited from the cloud provider and evidenced
by their Attestation of Compliance, provided by the platform and inherited in
turn by every tenant, or owned by the tenant because it concerns what their
application does with a card number. Requirement 9 is physical access, 12 is
organizational policy, and most of 3 and 4 depend on what an application
stores and transmits. What follows is the middle bucket.
[`pci-reference.md`](pci-reference.md) maps the full standard and cites its
source.

| Control | Requirement | Where |
| --- | --- | --- |
| No shared or static credentials, unique per-user identity | 8.2.1 | OIDC login, kubeconfig holds no secret |
| 15 minute idle re-authentication | 8.2.8 | Keycloak session settings |
| Access by role, administered in the IdP | 7.2.1 | Group-bound RBAC |
| Password strength and account lockout | 8.3.4, 8.3.6 | Realm `passwordPolicy` and brute force protection |
| Default-deny network segmentation | 1.2.1, 1.3 | Cilium NetworkPolicy, tested |
| No unrestricted egress from the CDE | 1.3.2 | `cde: true` withholds the egress policy |
| Segmentation testing after every change | 11.4.5 | `make verify` sends real packets, every run |
| CDE scope reduction | Scope definition | Reserved node pool, labelled and tainted, pinning injected at admission |
| Container hardening | 2.2 | Pod Security Admission `restricted` |
| Secrets encrypted at rest | 3.5.1 | KMS envelope encryption (production) |
| Audit logging, 12 month retention | 10.2, 10.5.1 | EKS control plane logs (production) |
| Change control through reviewed history | 6.5.1 | Tenant files reconciled from git by Argo CD |

**Gaps, in the order I would close them.**

- *MFA is not enabled* (8.4.2), a realm required action in Keycloak, left off
  because enrolling TOTP during a live demo shows nothing architectural. The
  largest single gap.
- *No log aggregation or alerting* (10.3, 10.4). Audit logs are enabled in
  production, but nothing ships or alerts on them.
- *No image scanning or runtime threat detection* (6.3.2, 11.3.1, 11.5.1).
  Trivy in CI and Falco in-cluster, omitted as a scope decision.
- *Ingress hostnames are unrestricted.* Nothing stops a tenant claiming
  another's hostname. No ingress controller is installed, so the exposure is
  latent, but this is the one hole in the isolation story. Gateway API, where
  the platform owns the `Gateway`, is the answer.
- *No break-glass role*, the other half of denying exec and port-forward, and
  a request workflow rather than a manifest.
- *The Keycloak admin account is `admin/admin`* (2.2.2), reachable only from
  the host and a finding in any real environment.
- *ServiceAccount tokens are automounted*, closed by the same admission-time
  mutation CDE pinning already uses.
- *One undifferentiated tenant role* (7.2.1), defensible at 3 tenants and not
  at 50. The chart already accepts a list of tiers.
- *Pod Security Admission does not fail closed.* A namespace created without
  the enforce labels gets no enforcement, silently.
- *Keycloak runs in development mode* against in-memory H2. Production runs
  `start --optimized` against PostgreSQL.

## Optional extras

**Noisy neighbours.** ResourceQuota and LimitRange bound what a tenant
consumes, not what it receives. A guarantee needs Guaranteed QoS, requests
equal to limits so the kubelet never throttles or evicts it, plus a dedicated
node pool reserved by taint exactly as the CDE pool is. The mechanism already
exists in this design.

**Internal-only services.** Never a public ingress. An internal load balancer
in the private subnets, which the OpenTofu module already tags for with
`kubernetes.io/role/internal-elb`, plus split-horizon DNS so the name resolves
only inside the VPC, reached over VPN or Direct Connect. The EKS control plane
is already configured this way, with `endpoint_public_access = false`.
