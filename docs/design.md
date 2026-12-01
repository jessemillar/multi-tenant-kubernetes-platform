# Design

Decisions, the alternatives rejected, and where this design stops holding.

Implementation detail lives beside the code it describes. `tofu/README.md`
covers the production cluster resource by resource. The sharper local details
are commented where they bite: `platform/kind/cluster.yaml` for the issuer,
`platform/cilium/values.yaml` for the CNI.

## Scope

A multi-tenant Kubernetes platform hosting independent application teams,
some handling cardholder data. It runs locally on kind. OpenTofu describes
the equivalent production cluster on EKS.

"PCI compliant at the platform layer" is a boundary worth stating. The
platform provides controls tenants inherit: identity, isolation,
segmentation, audit. It does not make a tenant's application compliant. A
team logging a PAN to stdout is non-compliant on a perfectly compliant
platform. What the platform owes them is that the failure is theirs alone
and cannot spread.

## Where the truth lives

| File | Answers |
| --- | --- |
| `platform/keycloak/realm-platform.json` | Who exists, and which groups they are in |
| `tenants/<name>.yaml` | Which tenants exist: quota, CDE status, network |
| `platform/rbac/tenant-clusterrole.yaml` | What any tenant group may do in its namespace |

Someone joining a team is an identity change, not a cluster change. Group
membership is managed by whoever runs the identity provider, with no cluster
access at all, which is what PCI DSS requirement 7 expects of access
administration.

The join between the three is a string: the realm defines group
`tenant-compycore`, and the chart derives the subject `oidc:tenant-compycore`
from `name: compycore`. `make onboard` refuses if no realm user belongs to
that group, because otherwise onboarding produces a healthy namespace nobody
can reach and raises no error at all.

## Who is trusted with what

Stated plainly, because the rest of the document assumes it.

Tenant files are written and approved by the platform team, not by the teams
being onboarded. This is internal multi-tenancy: application teams at one
company, not customers self-serving. So the reviewer of a tenant file is a
platform engineer, and several values in that file are trusted as written.
`cde` is a self-declaration no cluster can validate, since whether a workload
touches cardholder data is a data-flow question answered by people. The quota
is trusted to be sized sensibly, and nothing in the chart enforces a ceiling.

What is deliberately *not* trusted to review, and why those two are different:
the chart hardcodes the ClusterRoles a tenant file may bind and the identity
provider group prefix, rather than exposing them as values. The distinction is
recoverability. An oversized quota is visible within minutes as other tenants'
pods go Pending, and is fixed by editing a file. A tenant file binding
`cluster-admin` defeats the authorization model silently, RBAC's own
escalation prevention cannot catch it because the applying identity already
holds more, and nothing afterwards looks wrong. Guard what is silent and
unrecoverable, accept review for what is loud and reversible.

That makes review a load-bearing control, so it needs to be enforced rather
than assumed. `.github/CODEOWNERS` requires a platform-team approver on
`tenants/`, `charts/` and `platform/`, and the other half is a branch
protection rule forbidding direct pushes to the tracked branch. Argo CD
applies whatever is on that branch, so the merge is the last point a human
sees the change, and PCI DSS 6.5.1 wants that point to be a control rather
than a convention. Both are off in this repository, for demo reasons recorded
in the CODEOWNERS file itself.

## Tenancy

**Namespace per tenant, with cardholder-data tenants pinned to dedicated,
tainted nodes.**

At 3 tenants growing to 15, namespaces are the right granularity: scoped
RBAC, quotas, and policy attachment points for almost no operational cost.

Node pinning is what makes it defensible for PCI. Namespaces are not a hard
boundary. The kubelet and container runtime run as root on the node, outside
any container, and can read every pod's filesystem and mounted secrets. An
auditor can therefore argue every workload sharing a node with cardholder
data sits inside the CDE, dragging the whole platform into quarterly scanning
and annual penetration testing. Pinning keeps that scope to a known, small
set of machines. It is a cost argument as much as a security one.

Three declarations make it true and they do different jobs. The reserved
nodes carry a label, which pins CDE workloads on. They carry a matching taint,
which keeps everything else off, and that is the half scope actually depends
on, because a neighbour on the node would itself be in the CDE. Neither
reaches a tenant's pod spec, so a `MutatingAdmissionPolicy` attaches the
nodeSelector and toleration at admission time, bound to the namespace label
the tenant chart renders from the tenant file's `cde` flag. One line of YAML
in `tenants/<name>.yaml` is what moves a tenant onto the reserved pool.

Asking tenants to set the nodeSelector themselves was never an option. It
would make a PCI scope boundary depend on every tenant remembering to opt in.

The policy replaces the pod's `nodeSelector` rather than merging into it.
Selector terms are ANDed, so merging would let a tenant add
`kubernetes.io/hostname` and strand its own pod unschedulable. Replacing means
a tenant can neither escape the pinning nor break it. `make verify` asserts
both directions, including a pod that names another node explicitly and lands
on the reserved pool anyway.

**Rejected: Kyverno or a mutating webhook.** `MutatingAdmissionPolicy` is GA
on the pinned Kubernetes version and its admission plugin is enabled by
default, so this is a declaration rather than a deployment. A webhook would
have been a controller to run, certificates to rotate, and a new failure mode
in front of every pod creation in the cluster.

**Rejected: the `PodNodeSelector` admission plugin.** It injects a
nodeSelector from a namespace annotation with no CEL to write, which is
genuinely simpler. Rejected because it only does that half: the toleration
needs `PodTolerationRestriction` as well, so it becomes two API server flags
and two annotations rather than one object. Enabling an API server flag on
kind also means the control lives in kubeadm config, where it cannot be shown
in `kubectl get`, and the annotations both plugins read are still named
`scheduler.alpha.kubernetes.io/...`.

**Rejected: an ApplyConfiguration mutation.** The obvious way to express the
same patch, and wrong here. `spec.tolerations` is an atomic list, so applying
one replaces the whole list, and the `DefaultTolerationSeconds` plugin has
already added the not-ready and unreachable tolerations by the time this runs.
It would have silently deleted the five minute eviction grace from exactly the
workloads least able to afford losing it. A JSONPatch appends instead.

**Rejected: cluster per tenant.** Correct at thousands, and the strongest
isolation available. At 15 it multiplies control planes, upgrades, and
certificate rotations fifteenfold, for isolation that node pinning already
provides at the level PCI asks about.

**Rejected: vcluster.** Good control-plane isolation, and it solves
cluster-scoped resources elegantly. Rejected because it adds an operational
surface that must itself be patched and defended to an auditor, and does
nothing for the data-plane scope question that drives PCI cost.

## Authentication

**Self-hosted Keycloak, realm imported from a committed JSON file, kubectl
authenticating through the `oidc-login` plugin.**

No static credential exists anywhere. The kubeconfig handed to a tenant
contains no secret, only the cluster address, two CA certificates, and an
instruction to log in interactively. It can be emailed, posted in Slack, or
committed. That removes an entire control surface: no confidential
distribution channel, no rotation, no inventory of who holds which token, no
recall when someone leaves. This answers PCI DSS 8.2.1 directly.

Sessions idle out after 15 minutes per PCI DSS 8.2.8. Tokens live 5 minutes
and refresh silently, so it is idleness that forces a new login rather than
elapsed time.

**Revocation** is the subtle part, because the API server verifies tokens
offline and never calls back during a request:

| Action | Takes effect | Why |
| --- | --- | --- |
| Delete the RoleBinding | Immediately | Authorization is evaluated every request |
| Remove from the Keycloak group | Within 5 minutes | The group is baked into the token |
| Disable the user | Within 5 minutes | Existing token valid, refresh refused |

Authentication being cached does not mean authorization is, so removing the
RBAC binding looks like the instant kill switch. **Enabling Argo CD self-heal
took that away.** A NetworkPolicy deleted by hand was restored in five
seconds, and a RoleBinding would be too: git says the tenant exists, so Argo
CD puts it back.

That is worth stating plainly because it is a control traded for a control.
Self-heal is what stops a tenant dismantling their own isolation, and the
price is that it also reverts an operator doing it deliberately. The
break-glass path is therefore one of: suspend that Application's sync policy
and then delete the binding, delete the Application so Argo CD stops managing
it, or revoke at the identity layer, which Argo CD does not manage and so
cannot undo. The last is cleanest and takes effect within the five minute
token lifetime.

Ordinary offboarding is unaffected: delete the tenant file and Argo CD prunes
everything, in about two minutes, or seconds with `make refresh`. A webhook
removes that delay in production.

**Rejected: Dex with a GitHub connector.** Lighter and idiomatic, but every
reviewer would need to register their own OAuth application before logging
in, which breaks reproducibility.

**Rejected: client certificates.** Cannot be revoked without rebuilding the
cluster CA, cannot carry group membership without reissuing, and are exactly
the static credential the brief forbids.

**Accepted circularity:** the identity provider runs inside the cluster it
secures, so while Keycloak is down no tenant can authenticate. The admin
certificate is therefore a break-glass credential kept in a safe rather than
something to eliminate: it is the only way into a cluster whose identity
provider is the broken component. Production runs the IdP outside the
cluster.

## Authorization

**One `platform:tenant` ClusterRole, bound per namespace by a RoleBinding,
with a group as the subject rather than a user.**

A ClusterRole is only a definition. Binding it with a RoleBinding rather than
a ClusterRoleBinding is what confines it to one namespace. No person is named
in cluster state anywhere, so the audit trail for "who could reach this
namespace" lives in the identity provider.

RBAC is purely additive with no deny rule, so the interesting content is what
is absent. **Cluster-scoped resources are unreachable by construction**: a
RoleBinding cannot grant them at all. That is a structural answer rather than
a rule someone must remember to write.

Withheld inside the namespace: write on NetworkPolicies, since a tenant that
can delete its own default-deny can opt out of isolation; write on quota and
LimitRanges; write on Roles, RoleBindings and ServiceAccounts; and
`pods/exec`, `pods/attach` and `pods/portforward`.

Port-forward was granted at first. `exec` was denied because a shell in a
running pod bypasses every admission policy applied at creation and, in a
CDE, is direct access to live data. Forwarding a database port to a laptop
reaches the same data by another route, so the reasoning did not survive
contact with itself and both are now denied. The replacement is a separate
time-bound audited break-glass role, which is a workflow rather than a
manifest and is listed in the gaps.

**RBAC alone is insufficient, and no policy engine was added.** RBAC decides
whether a tenant may create a Service, not whether that Service may be a
LoadBalancer. ResourceQuota closes the gap by capping `services.nodeports`
and `services.loadbalancers` at zero, so the API server refuses them outright
with no admission controller involved. The same quota makes resource requests
mandatory, and the LimitRange supplies defaults so a tenant's first
deployment is not rejected by a rule they cannot see.

**Rejected: Kyverno or an admission policy engine.** Every policy it would
have carried is already enforced. NodePort and LoadBalancer by quota,
NetworkPolicy edits by RBAC omission, resource limits by LimitRange, and
cross-namespace secret references by Kubernetes, which has no field for them.
A second mechanism duplicating the first is not defence in depth, it is
another component to patch and defend to an auditor.

The one thing that genuinely needed admission-time *mutation*, pinning CDE
workloads to their node pool, is handled by `MutatingAdmissionPolicy`, which
the API server already ships and already enables. So the requirement that
would most plausibly have justified a policy engine turned out not to need
one either.

**The tenant file is itself an attack surface.** It is Helm values, so an
unvalidated `clusterRole:` field would let a merged file bind `cluster-admin`
inside its own namespace, and RBAC's escalation prevention would not stop it
because the applying identity already holds more. The permitted ClusterRoles
and the group prefix are therefore hardcoded in the chart templates rather
than exposed as values: an allowlist that is itself a value can be raised by
the file being checked.

## Network isolation

**Default deny, both directions, on every tenant namespace, enforced by
Cilium.**

The CNI choice is not a preference. kind's default, kindnet, does not
implement NetworkPolicy at all. A default-deny policy applied against it is
accepted by the API server, stored, shown by `kubectl get`, and enforces
nothing. Tenant isolation would have been fiction.

That is the general point: NetworkPolicy is an API object, not an
implementation. Enforcement belongs entirely to the CNI, so a platform
claiming isolation has to demonstrate it. `make verify` sends real packets
between two tenants and asserts both that cross-tenant traffic fails and that
same-namespace traffic succeeds. A test proving only that traffic was blocked
would also pass against a CNI dropping everything, which is a broken platform
rather than a secure one.

Tenants can read their policies and cannot write them. An exception is
`allowIngressFromNamespaces` in the tenant file, so it is a reviewed change
rather than a tenant's unilateral decision.

**Opening a path takes two fields in two tenant files, and that was a
correction rather than a plan.** The ingress field shipped alone at first,
which looked complete and moved no traffic. NetworkPolicy is enforced at both
ends, and a sending tenant's egress allows only DNS, its own namespace, and
the internet with RFC 1918 subtracted. Every other tenant sits inside those
private ranges, so the receiver's invitation was inert and the policy listing
it looked exactly like a working exception.

Found by sending packets rather than by reading the chart: blocked with the
ingress grant alone, reachable once an egress policy was added to the sender.
So `allowEgressToNamespaces` now exists as its own field, and the pair is
required.

The accident turned out to be the better design. A path needs both tenants'
files changed, so neither can open one unilaterally, and two reviewers are
involved by construction rather than by policy. `make verify` asserts the
default-deny with real packets; the exception was proven the same way, with a
third tenant as the control to confirm that granting egress to one peer does
not open the rest. Internet
egress is on by default and off for CDE tenants, since unrestricted outbound
is how card data leaves, and the allowance subtracts the RFC 1918 ranges so
"may reach the internet" does not quietly become "may reach every other
tenant".

**Rejected: Calico.** Equally capable here. Cilium was chosen for eBPF
enforcement, identity-based rather than IP-based policy, and a clearer path
to layer 7 policy.

## Onboarding and offboarding

**A tenant is a file: `tenants/<name>.yaml`.** It expands into a namespace,
quota, LimitRange, RBAC bindings, default-deny policies, and Pod Security
Admission labels at `restricted`. A tenant accepting every default is one
line.

**An Argo CD ApplicationSet with a git generator over `tenants/`** turns each
file into an Application, so the commit is what onboards a tenant and
deleting the file is what offboards it. `make onboard` and `make offboard`
write and delete the file and deliberately touch nothing in the cluster.

That matters beyond tidiness. The git history is the change-control record
PCI DSS 6.5.1 expects, naming who requested a tenant, who approved it, and
when, rather than a ticket describing a manual `kubectl` session. One shared
AppProject bounds every tenant Application to `tenant-*` namespaces and to
this repository, so a mistake in the chart cannot become a cluster-wide one.

The honest limit: `make onboard` refuses a tenant whose Keycloak group has no
members, and Argo CD does not. Committing a tenant file directly bypasses
that check, which is exactly what the GitOps flow encourages, and produces a
healthy namespace nobody can log into. The check belongs where the merge
happens rather than in a Makefile target the flow no longer uses.

**Bootstrap versus GitOps.** Cilium, Keycloak, the shared ClusterRoles, and
Argo CD itself are installed imperatively by the Makefile; everything above
them is reconciled. This is not an inconsistency. Argo CD is pods, and pods
need a CNI before they can get an IP, so it can install neither the CNI nor
itself. GitOps has to start somewhere, and the useful question is whether the
boundary is explicit. In production that tier belongs to the cluster
provisioner: the OpenTofu module stops at infrastructure, because a Helm
provider would have to authenticate against a cluster that does not exist at
plan time, and the brief requires a clean plan.

## Scale: 3, 15, 5,000

**To 15, nothing structural changes.** Namespace-per-tenant holds, a tenant
stays one file, and RBAC is already per-namespace. What changes is sizing:
the current quotas are set against one laptop, and fifteen tenants need real
nodes.

**The first thing to give way is the reviewer, not the software.** Onboarding
is mediated by the platform team, and the trust model above leans on a
reviewer who knows what a sensible quota looks like and whether a team really
handles cardholder data. That holds at 15 and becomes the bottleneck somewhere
in the hundreds, at which point onboarding has to become self-service.

Removing the human is what makes the omitted guardrails compulsory. A quota
ceiling enforced by the chart is unnecessary while an expert reads every
file and necessary the moment one does not, and the mechanism already exists
one layer over, in the ClusterRole allowlist. `cde` needs to stop being a
free-text self-declaration and start being an attribute of the team carried
from wherever scope is actually determined. The useful framing is that review
is a control with a scale ceiling, and schema validation is what replaces it.

**Into the hundreds, three more things break, in order.** The API server is
configured with the `--oidc-*` flags, which accept exactly one issuer.
Migrating to `--authentication-config` allows multiple JWT authenticators,
which is what enables a realm per tenant, or a tenant federating its own
corporate identity provider. Before that, a single Keycloak realm holding one
group per tenant becomes an administrative bottleneck. And a single Argo CD
instance reconciling every tenant runs out of room, repo-server first, since
it clones, renders and diffs, and every tenant Application here is
multi-source.

**At 5,000, namespace-per-tenant on one cluster is the wrong shape.** Not
because namespaces run out, but because one API server and one etcd become a
shared failure domain and a noisy-neighbour surface for 5,000 unrelated
teams, and the blast radius of one bad admission webhook is everyone. The
move is a cell architecture: many clusters of a few hundred tenants each,
with placement as a platform concern and the tenant file unchanged. The unit
of onboarding stays a reviewed file, which is why that choice matters more
than it appears at three tenants.

This is also the Argo CD fix rather than a second one, because its controller
shards by cluster: replicas do nothing while there is one cluster to own, and
cells are what make sharding engage. Polling is unaffected either way and
wants webhooks regardless.

PCI pushes the same way independently. At scale the cardholder data
environment becomes its own cluster rather than a node pool, shrinking audit
scope from "a pool inside the shared cluster" to "this cluster", and making
the segmentation argument structural rather than a matter of taints.

## Compliance

A platform cannot implement PCI DSS alone, and claiming otherwise is the
fastest way to lose an assessor's confidence. Every requirement lands in one
of three places: **inherited** from the cloud provider and evidenced by their
Attestation of Compliance, **provided** by the platform and inherited in turn
by every tenant, or **owned by the tenant**, because it concerns what their
application does with a card number.

Three of the twelve requirements are therefore structurally not ours.
Requirement 9, physical access, is inherited. Requirement 12 is
organizational policy. Most of 3 and 4 depend on what an application stores
and transmits. What follows is the middle bucket only.
[`pci-reference.md`](pci-reference.md) maps the full standard and cites its
source.

Implemented at the platform layer:

| Control | Requirement | Where |
| --- | --- | --- |
| No shared or static credentials, unique per-user identity | 8.2.1 | OIDC login; kubeconfig holds no secret |
| 15 minute idle re-authentication | 8.2.8 | Keycloak session settings |
| Access by role, administered in the IdP | 7.2.1 | Group-bound RBAC |
| Password strength, 12 characters, mixed | 8.3.6 | Realm `passwordPolicy` |
| Lockout after 10 attempts, 30 minutes | 8.3.4 | Realm brute force protection |
| Default-deny network segmentation | 1.2.1, 1.3 | Cilium NetworkPolicy, tested |
| No unrestricted egress from the CDE | 1.3.2 | `cde: true` withholds the egress policy |
| Segmentation testing after every change | 11.4.5 | `make verify` sends real packets, every run |
| CDE scope reduction | Scope definition | Reserved node pool, labelled and tainted; nodeSelector and toleration injected by `MutatingAdmissionPolicy`, proven by `make verify` |
| Container hardening | 2.2 | Pod Security Admission `restricted` |
| Secrets encrypted at rest | 3.5.1 | KMS envelope encryption (production) |
| Audit logging, 12 month retention | 10.2, 10.5.1 | EKS control plane logs (production) |
| Change control through reviewed history | 6.5.1 | Tenant files reconciled from git by Argo CD |

**Gaps, in the order I would close them.**

*MFA is not enabled* (8.4.2). Keycloak supports it as a realm required
action. Left off because enrolling TOTP during a live demo adds friction
without demonstrating anything architectural. This is the largest single gap.

*No log aggregation or alerting* (10.3, 10.4). Control plane audit logs are
enabled in production, but nothing ships, retains, or alerts on them locally,
and an audit log nobody reads meets the letter of the requirement only.

*No image vulnerability scanning* (6.3.2, 11.3.1) and *no runtime threat
detection* (11.5.1). Trivy in CI and Falco in-cluster are the conventional
answers, omitted as a scope decision rather than an oversight.

*Ingress hostnames are not restricted.* Tenants can create Ingress objects,
and nothing stops one claiming a hostname belonging to another. No ingress
controller is installed, so the exposure is latent rather than live, but the
permission is granted and this is the one place the isolation story has a
hole. The answer is an ingress controller that restricts hostnames per
namespace, or Gateway API, where a `Gateway` is owned by the platform and
tenants attach routes to it under rules the platform sets. Capping NodePort
and LoadBalancer at zero closes the other routes out of a namespace; this one
is still open.

*No break-glass role.* Denying exec, attach and port-forward removes the
normal debugging path. The replacement is a time-bound, approved, audited
role, which is a request workflow rather than a manifest.

*The Keycloak admin account is `admin/admin`* (2.2.2, vendor defaults). A
deliberate local-demo choice rather than an oversight: it is not a tenant
credential, is not used by kubectl, and the console is reachable only from
the host. It would be a finding in any real environment.

*ServiceAccount tokens are automounted.* Every tenant pod receives an API
token it does not need. The exposure is small, since the `default`
ServiceAccount has no RoleBinding and the token therefore reaches little
beyond API discovery, but it is unnecessary standing credential in a pod.

Setting it on the namespace's `default` ServiceAccount is awkward rather than
hard: Kubernetes creates that object itself, so a chart declaring it collides
with a resource it does not own. Setting it where it belongs, on the pod
spec, is not the platform's to write.

This was the same gap as CDE node pinning: both need the platform to modify a
tenant's pod at admission time. Pinning closed that half, and the mechanism it
used is general, so what remains here is a second mutation in
`platform/admission/` rather than a question of mechanism. It is listed as a
gap because it has not been written, not because anything blocks it.

*One undifferentiated tenant role.* 7.2.1 expects access needs defined per
role. One role is defensible at 3 tenants and is not at 50. A read-only tier
is the obvious next one, and the chart already accepts a list of tiers.

*Pod Security Admission does not fail closed.* Namespaces carry enforce
labels, so a namespace created without them gets no enforcement, silently. A
cluster-wide `AdmissionConfiguration` default would make labels an explicit
opt-out instead.

*Keycloak runs in development mode* against in-memory H2, so the realm
re-imports on every start. Production runs `start --optimized` against
PostgreSQL.

## Optional extras

**Noisy neighbours.** ResourceQuota and LimitRange bound what a tenant can
consume; they do not guarantee what it receives. A real guarantee needs
Guaranteed QoS, requests equal to limits so the kubelet never throttles or
evicts the workload under pressure, plus a dedicated node pool for the
opted-in tenant, reserved by taint exactly as the CDE pool is. For
latency-sensitive workloads the static CPU manager policy pins cores and
stops a neighbour costing cache locality. The mechanism already exists in
this design; opting in is a second reason to use it.

**Internal-only services.** Never a public ingress. An internal load balancer
in the private subnets, which the OpenTofu module already tags for with
`kubernetes.io/role/internal-elb`, plus split-horizon DNS so the name
resolves only inside the VPC, reached from the corporate network over VPN or
Direct Connect. The EKS control plane is configured exactly this way, with
`endpoint_public_access = false`: there is no public endpoint to attack and
no allowlist to maintain and get wrong.
