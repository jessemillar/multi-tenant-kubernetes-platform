resource "aws_iam_role" "node" {
  name = "${var.cluster_name}-node"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Action    = "sts:AssumeRole"
      Principal = { Service = "ec2.amazonaws.com" }
    }]
  })
}

# The three AWS-managed policies a managed node group needs: register with
# the cluster, get pod networking, and pull images. Nothing beyond that, so a
# compromised node has no standing AWS permissions worth having.
resource "aws_iam_role_policy_attachment" "node" {
  for_each = toset([
    "arn:aws:iam::aws:policy/AmazonEKSWorkerNodePolicy",
    "arn:aws:iam::aws:policy/AmazonEKS_CNI_Policy",
    "arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryReadOnly",
  ])

  role       = aws_iam_role.node.name
  policy_arn = each.value
}

# Everything that does not touch cardholder data.
resource "aws_eks_node_group" "general" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "general"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = aws_subnet.private[*].id
  version         = var.kubernetes_version

  scaling_config {
    desired_size = 2
    min_size     = 2
    max_size     = 6
  }

  # One node at a time. A managed node group upgrade drains and replaces
  # nodes, and letting it take several at once can evict more replicas of a
  # tenant's workload than their PodDisruptionBudget allows.
  update_config { max_unavailable = 1 }

  depends_on = [aws_iam_role_policy_attachment.node]
}

# The cardholder data environment.
#
# The same arrangement the kind cluster uses, at a size that survives losing a
# node. platform/kind/cluster.yaml labels and taints one worker with this same
# key and carries the matching comment.
#
# Three pieces, and it is easy to get half right:
#
#   the taint keeps everything else OFF these nodes, because a pod without a
#   matching toleration cannot be scheduled here
#
#   the label lets CDE workloads be pinned ON, via a nodeSelector
#
#   platform/admission/cde-node-pinning.yaml attaches that nodeSelector and
#   toleration to a CDE tenant's pods at admission time, because a tenant's
#   pod spec is not the platform's to write
#
# A taint alone would reserve the nodes and let CDE pods drift elsewhere. A
# label alone reserves nothing. The first two without the third look the most
# correct and are not: nothing adds the nodeSelector, so CDE pods land on the
# general group while the reserved machines idle behind their taint. All
# three fail open and quietly, with the pool still reading as reserved.
#
# The point of all this is scope reduction. The kubelet and container runtime
# run as root outside any container and can read every pod on their node, so
# an assessor can argue that anything sharing a node with cardholder data is
# inside the CDE. Keeping the CDE to a known set of nodes is what keeps
# quarterly scanning and annual penetration testing bounded, which is a
# budget argument as much as a security one.
resource "aws_eks_node_group" "cde" {
  cluster_name    = aws_eks_cluster.this.name
  node_group_name = "cde"
  node_role_arn   = aws_iam_role.node.arn
  subnet_ids      = aws_subnet.private[*].id
  version         = var.kubernetes_version

  scaling_config {
    desired_size = 2
    min_size     = 2
    max_size     = 4
  }

  update_config { max_unavailable = 1 }

  labels = {
    (var.cde_node_label_key) = var.cde_node_label_value
  }

  taint {
    key    = var.cde_node_label_key
    value  = var.cde_node_label_value
    effect = "NO_SCHEDULE"
  }

  # Overrides the provider's connected-to default. These are the only nodes
  # in the module that actually handle cardholder data, and the distinction
  # is what makes the inventory required by PCI DSS 12.5.1 useful rather
  # than uniformly alarming.
  tags = { PCIScope = "cde" }

  depends_on = [aws_iam_role_policy_attachment.node]
}
