variable "region" {
  description = "AWS region. Nothing here is region-specific beyond the availability zones below."
  type        = string
  default     = "us-east-1"
}

# Hardcoded rather than read from an aws_availability_zones data source,
# which would need credentials at plan time. Two is the minimum EKS accepts
# for the control plane, and the minimum that survives losing a zone.
variable "availability_zones" {
  description = "Availability zones for the subnets. Must be at least two and must exist in var.region."
  type        = list(string)
  default     = ["us-east-1a", "us-east-1b"]

  validation {
    condition     = length(var.availability_zones) >= 2
    error_message = "EKS requires subnets in at least two availability zones."
  }
}

variable "cluster_name" {
  description = "Name of the EKS cluster."
  type        = string
  default     = "platform"
}

# Matches the kind cluster, which also runs 1.37.
#
# Parity is load-bearing rather than cosmetic.
# platform/admission/cde-node-pinning.yaml is written against
# admissionregistration.k8s.io/v1, and MutatingAdmissionPolicy only reached
# v1 in Kubernetes 1.36. Pinned below that the API does not exist, so the CDE
# pinning these node groups are built around would not apply at all, and the
# taint would reserve the pool while shutting the intended workloads out of
# it.
#
# The real divergence from the local cluster is elsewhere: a managed control
# plane accepts no API server flags.
variable "kubernetes_version" {
  description = "EKS control plane version."
  type        = string
  default     = "1.37"
}

variable "vpc_cidr" {
  description = "CIDR for the VPC. Must not overlap anything the corporate network already routes."
  type        = string
  default     = "10.0.0.0/16"
}

# The OIDC issuer the API server trusts.
#
# Locally this is https://keycloak.platform.local:8443/realms/platform, set by
# --oidc-issuer-url in platform/kind/cluster.yaml and pinned in
# platform/config.env. It cannot be the value here: EKS requires an issuer
# reachable over public HTTPS with a certificate from a trusted CA, and there
# is no equivalent of --oidc-ca-file to teach a managed control plane about a
# private CA. Running Keycloak behind a real hostname and a real certificate
# is therefore a production requirement, not a nicety.
variable "oidc_issuer_url" {
  description = "Issuer URL for the identity provider. Must be publicly resolvable HTTPS with a publicly trusted certificate."
  type        = string
  default     = "https://keycloak.example.com/realms/platform"

  validation {
    condition     = startswith(var.oidc_issuer_url, "https://")
    error_message = "EKS rejects an issuer URL that is not HTTPS."
  }
}

# These four must match platform/kind/cluster.yaml exactly, because the RBAC
# in charts/tenant and platform/rbac binds to the prefixed group names. Change
# one end without the other and every tenant silently loses access: the token
# still validates, the groups just no longer match any RoleBinding.
variable "oidc_client_id" {
  description = "OAuth client ID the kubectl plugin authenticates as. Matches --oidc-client-id."
  type        = string
  default     = "kubernetes"
}

variable "oidc_username_claim" {
  description = "Token claim used as the username. Matches --oidc-username-claim."
  type        = string
  default     = "email"
}

# Prefixes keep identity-provider names in their own namespace so a token can
# never claim to be system:masters or impersonate a service account.
variable "oidc_username_prefix" {
  description = "Prefix applied to usernames. Matches --oidc-username-prefix."
  type        = string
  default     = "oidc:"
}

variable "oidc_groups_prefix" {
  description = "Prefix applied to group names. Matches --oidc-groups-prefix."
  type        = string
  default     = "oidc:"
}

# Mirrors `platform.local/zone: cde` on the kind worker in
# platform/kind/cluster.yaml, which carries the matching comment. Neither file
# can read platform/config.env, so this pair is genuinely duplicated and the
# only defence is saying so at both ends.
#
# Split into key and value because they are two things, and because
# aws_eks_node_group takes them as separate arguments on the taint block. The
# key is the dimension and the value is which zone, so a second reserved pool
# later is a new value rather than a new key.
#
# Used as both a label and a taint, on the same key and value, exactly as the
# kind worker is. platform/admission/cde-node-pinning.yaml is what turns the
# pair into placement by injecting a matching nodeSelector and toleration.
variable "cde_node_label_key" {
  description = "Label and taint key marking nodes reserved for the cardholder data environment."
  type        = string
  default     = "platform.local/zone"
}

variable "cde_node_label_value" {
  description = "Label and taint value identifying the cardholder data environment pool."
  type        = string
  default     = "cde"
}

variable "log_retention_days" {
  description = "Retention for control plane audit logs."
  type        = number
  default     = 365

  # PCI DSS 10.5.1: retain audit log history for at least twelve months, with
  # the most recent three months immediately available for analysis.
  validation {
    condition     = var.log_retention_days >= 365
    error_message = "PCI DSS 10.5.1 requires at least twelve months of audit log history."
  }
}
