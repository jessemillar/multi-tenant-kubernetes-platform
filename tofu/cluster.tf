# Envelope encryption for Kubernetes Secrets.
#
# Without this, a Secret in etcd is base64, which is an encoding and not a
# control. EKS encrypts the etcd volume at rest by default, but that protects
# against someone walking off with a disk, not against anything with read
# access to the datastore. PCI DSS requirement 3 is about protecting stored
# account data, and a tenant's database credentials sitting in plaintext in
# etcd is the kind of finding that is hard to argue with.
resource "aws_kms_key" "secrets" {
  description         = "${var.cluster_name} Kubernetes secret envelope encryption"
  enable_key_rotation = true

  # PCI DSS 3.6.4 expects cryptographic keys to be changed at the end of
  # their defined cryptoperiod. Annual rotation is AWS's managed answer and
  # is the reason to use KMS rather than hold a key somewhere yourself.
  rotation_period_in_days = 365

  # Long enough that a fat-fingered destroy is recoverable. A deleted KMS key
  # makes every Secret in etcd permanently unreadable, which is a cluster
  # rebuild rather than an outage.
  deletion_window_in_days = 30
}

resource "aws_kms_alias" "secrets" {
  name          = "alias/${var.cluster_name}-secrets"
  target_key_id = aws_kms_key.secrets.key_id
}

# PCI DSS 10.5.1 wants twelve months of audit history. Creating the log group
# explicitly rather than letting EKS create it on demand is the only way to
# set retention: the implicit one defaults to never expire, which sounds safer
# and is actually an unbounded bill plus an unbounded disclosure surface.
resource "aws_cloudwatch_log_group" "cluster" {
  name              = "/aws/eks/${var.cluster_name}/cluster"
  retention_in_days = var.log_retention_days
  kms_key_id        = aws_kms_key.secrets.arn
}

resource "aws_iam_role" "cluster" {
  name = "${var.cluster_name}-cluster"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "eks.amazonaws.com" }
    }]
  })
}

resource "aws_iam_role_policy_attachment" "cluster" {
  role       = aws_iam_role.cluster.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
}

resource "aws_eks_cluster" "this" {
  name     = var.cluster_name
  version  = var.kubernetes_version
  role_arn = aws_iam_role.cluster.arn

  vpc_config {
    subnet_ids = aws_subnet.private[*].id

    # The control plane is reachable from inside the VPC only. Reaching it
    # means being on the corporate network or VPN first, which is the answer
    # to the brief's "internal services" question applied to the API server
    # itself: there is no public endpoint to attack, and no allowlist to
    # maintain and get wrong.
    #
    # The cost is that CI and any operator laptop need network access into
    # the VPC. That is a real operational burden and it is the right trade
    # for a cluster in PCI scope.
    endpoint_private_access = true
    endpoint_public_access  = false
  }

  # Every control plane log type, not a subset.
  #
  # `audit` is the one PCI DSS 10.2 actually requires, since it records who
  # did what to which object. The others are cheap by comparison and are what
  # make an incident reconstructable rather than merely detectable:
  # `authenticator` shows identity resolution, which is where an OIDC
  # misconfiguration surfaces first.
  enabled_cluster_log_types = [
    "api",
    "audit",
    "authenticator",
    "controllerManager",
    "scheduler",
  ]

  encryption_config {
    provider { key_arn = aws_kms_key.secrets.arn }
    resources = ["secrets"]
  }

  access_config {
    # API, not the legacy aws-auth ConfigMap. Access entries are real API
    # objects, so granting cluster access is auditable through CloudTrail
    # instead of being an edit to a ConfigMap in kube-system that nobody
    # reviews.
    #
    # Deliberately not API_AND_CONFIG_MAP: leaving the ConfigMap path active
    # leaves a second, quieter way to grant access.
    authentication_mode = "API"

    # The identity that runs this module does not silently become
    # cluster-admin. Administrative access is granted explicitly, through the
    # same reviewable mechanism as everyone else's.
    bootstrap_cluster_creator_admin_permissions = false
  }

  # Without this the cluster can be created before the log group exists, and
  # EKS then makes its own with no retention, which is the exact thing the
  # explicit group above is for.
  depends_on = [
    aws_iam_role_policy_attachment.cluster,
    aws_cloudwatch_log_group.cluster,
  ]
}

# The managed-control-plane equivalent of the --oidc-* flags in
# platform/kind/cluster.yaml.
#
# This is the single clearest divergence between the local cluster and
# production, and it is structural rather than cosmetic. EKS exposes no API
# server flags at all, so the same outcome arrives as an API object. Note
# also what is missing: there is no equivalent of --oidc-ca-file, which is
# why var.oidc_issuer_url must be publicly trusted HTTPS and why the local
# self-signed certificate has no production counterpart.
#
# The claims and prefixes must match the local config and the group names the
# RBAC in platform/rbac and charts/tenant binds to.
resource "aws_eks_identity_provider_config" "keycloak" {
  cluster_name = aws_eks_cluster.this.name

  oidc {
    identity_provider_config_name = "keycloak"
    issuer_url                    = var.oidc_issuer_url
    client_id                     = var.oidc_client_id
    username_claim                = var.oidc_username_claim
    username_prefix               = var.oidc_username_prefix
    groups_claim                  = "groups"
    groups_prefix                 = var.oidc_groups_prefix
  }
}
