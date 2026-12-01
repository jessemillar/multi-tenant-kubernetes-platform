# Production cluster

What this platform looks like on EKS. The local kind cluster demonstrates the
design. This is how the same design is provisioned for real.

## Running it

```bash
cd tofu
tofu init      # downloads the AWS provider pinned in .terraform.lock.hcl
tofu validate
tofu plan      # 29 to add, 0 to change, 0 to destroy
```

No AWS account and no credentials are needed, and none of this is ever
applied. `plan.txt` is the committed output of the command above.

That is a deliberate property, not a shortcut. By default the AWS provider
calls STS during plan to learn the account ID and probes the EC2 metadata
endpoint for credentials, so three `skip_*` flags in `versions.tf` switch both
off. The same constraint rules out data sources, because a `data` block is
resolved by calling AWS, which is why the availability zones are literals.

It is also why this is hand-written rather than wrapping
`terraform-aws-modules/eks`: that module resolves `aws_caller_identity` and
would fail on a reviewer's laptop.

## Why each resource exists

Every resource traces to a hard EKS requirement, a requirement in the brief,
or a named PCI DSS control. Nothing is here because it is conventional.

| Resource | Why |
| --- | --- |
| `aws_vpc` | A cluster needs a network |
| `aws_subnet.private` ×2 | Nodes live here. No route to the internet gateway, so they are unreachable from outside by routing rather than by filtering, which is harder to undo by accident |
| `aws_subnet.public` ×2 | NAT and any internet-facing load balancer. No node ever gets an address here |
| `aws_internet_gateway` | The public subnets need a way out |
| `aws_eip` + `aws_nat_gateway` | Private nodes pull images outbound without being reachable inbound. One, not one per zone: see the comment on the tradeoff |
| `aws_route_table` ×2, routes, associations | The segmentation itself. PCI DSS 1 |
| `aws_kms_key` + alias | Envelope encryption for Secrets in etcd. Without it a Secret is base64, which is an encoding and not a control. PCI DSS 3 |
| `aws_cloudwatch_log_group` | Created explicitly so retention can be set to 365 days. PCI DSS 10.5.1 wants twelve months. Let EKS create it implicitly and it never expires |
| `aws_iam_role.cluster` + attachment | EKS requires a role to manage network interfaces and load balancers |
| `aws_eks_cluster` | The requirement. Private endpoint, all five log types, KMS encryption, `authentication_mode = API` |
| `aws_eks_identity_provider_config` | The brief's authentication requirement. The managed-control-plane equivalent of the `--oidc-*` flags, since EKS accepts no API server flags |
| `aws_iam_role.node` + 3 attachments | The minimum a managed node group needs: join the cluster, get pod networking, pull images |
| `aws_eks_node_group.general` | Workloads that do not touch cardholder data |
| `aws_eks_node_group.cde` | Cardholder data workloads, tainted and labelled. Scales 2 to 4, where the local cluster has one such worker |

## Where this differs from the local cluster, on purpose

**EKS accepts no API server flags.** This is the significant one. Locally,
authentication is configured with `--oidc-issuer-url` and friends in
`platform/kind/cluster.yaml`. A managed control plane has no such surface, so
the same outcome arrives as an API object. The claims and prefixes must match
on both sides or every tenant's group stops mapping to a RoleBinding, the
token still validates, and access silently disappears.

**There is no `--oidc-ca-file` either.** Locally Keycloak uses a self-signed
certificate and the API server is told to trust it. EKS requires an issuer on
publicly trusted HTTPS, so running Keycloak behind a real hostname and a real
certificate is a production requirement rather than a nicety.

**The Kubernetes versions match, deliberately.** Both run 1.37. Parity is not
cosmetic here: `platform/admission/cde-node-pinning.yaml` is written against
`admissionregistration.k8s.io/v1`, and MutatingAdmissionPolicy only reached
`v1` in Kubernetes 1.36. An EKS cluster pinned below that would reject the
policy outright, leaving the reserved pool tainted against everything and
pinning nothing onto it.

**The CDE node pool works the same way in both, which it did not always.**
Worth stating because it was the largest local-versus-production divergence in
this repo, and it is now only a difference of scale. Both label the reserved
nodes `platform.local/zone: cde` and taint the same key, the taint keeping
everything else off while the label pins CDE workloads on. Both need
`platform/admission/cde-node-pinning.yaml`, which is cluster-scoped and
applies unchanged here, to attach the matching nodeSelector and toleration to
a tenant's pods.

The real difference is the pool size. One worker locally, a managed node group
scaling 2 to 4 here, so production survives losing a CDE node and the local
cluster does not.

## What this module deliberately does not do

**No addons.** No Cilium, no Keycloak, no Argo CD. Installing them needs a
Helm provider authenticated against a cluster that does not exist at plan
time, which would break the clean plan the brief asks for. In production the
addons are a second apply against the created cluster, and that is where the
bootstrap boundary falls: something outside the GitOps tier has to install
Argo CD before Argo CD can manage anything. Locally that something is
`make up`.

**No IRSA.** `aws_iam_openid_connect_provider` is how a pod assumes AWS
permissions via its ServiceAccount instead of static access keys, which is
the cloud expression of this platform's central claim. It is absent because
nothing in this module consumes it, and an OIDC provider with no consumer is
scaffolding. It becomes necessary with the first addon that calls an AWS API:
the EBS CSI driver, cluster-autoscaler, external-dns.

**No state backend or state encryption.** This module is planned and never
applied, so no state file is ever written. OpenTofu rather than Terraform
regardless, because state records every resource attribute in plaintext,
secrets included, and OpenTofu encrypts it client-side. In a PCI environment
that is a finding waiting to happen, and it is the capability that would
matter the moment this module was applied for real.
