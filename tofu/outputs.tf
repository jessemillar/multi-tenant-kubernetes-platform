# An output is a value this module publishes for something outside it to
# read: another module, a CI job, or a person running `tofu output`. Every
# one below has a named reader, because an output nothing reads still looks
# like a supported interface and will eventually be treated as one.
#
# This module stops at infrastructure, so the reader is whatever installs the
# bootstrap tier afterwards, the production counterpart of
# `make cilium keycloak rbac`.

output "cluster_name" {
  description = "Cluster name, for `aws eks update-kubeconfig`."
  value       = aws_eks_cluster.this.name
}

output "cluster_endpoint" {
  description = "API server endpoint. Private, so only resolvable from inside the VPC or over the VPN."
  value       = aws_eks_cluster.this.endpoint
}

output "cluster_certificate_authority_data" {
  description = "Base64 CA bundle the kubectl client needs to trust the API server."
  value       = aws_eks_cluster.this.certificate_authority[0].data
}

# The addon layer needs these to place load balancers and to know which
# subnets are private.
output "vpc_id" {
  value       = aws_vpc.this.id
  description = "VPC the cluster runs in."
}

output "private_subnet_ids" {
  value       = aws_subnet.private[*].id
  description = "Subnets holding the nodes. No route to the internet gateway."
}

# Emitted as a pair so whatever schedules cardholder data workloads reads the
# key and value from here rather than restating `platform.local/zone: cde` a
# fourth time. The consumer is platform/admission/cde-node-pinning.yaml, which
# injects this selector into CDE tenants' pods.
output "cde_node_selector" {
  description = "Label identifying nodes reserved for the cardholder data environment."
  value       = { (var.cde_node_label_key) = var.cde_node_label_value }
}

output "secrets_kms_key_arn" {
  description = "Key encrypting Kubernetes Secrets in etcd. Deleting it makes every Secret unreadable."
  value       = aws_kms_key.secrets.arn
}
