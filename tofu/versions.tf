terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }
}

# This module is written to `plan` on a machine that has never seen an AWS
# account, because the brief requires a clean plan and explicitly does not
# require an apply.
#
# Two consequences shape everything below.
#
# First, these three skip_* flags. By default the provider calls STS
# GetCallerIdentity during plan to learn the account ID, and probes the EC2
# metadata endpoint for instance credentials. Both need real credentials and
# network access, and both fail on a reviewer's laptop.
#
# Second, and less obvious: no data sources. A `data` block is resolved during
# plan by calling AWS, so a single `aws_availability_zones` or
# `aws_caller_identity` lookup reintroduces the credential requirement that
# the flags just removed. That is why the availability zones and the OIDC
# thumbprint below are literals rather than lookups, and it is the reason this
# module is hand-written instead of wrapping terraform-aws-modules/eks, which
# resolves both of those as data sources.
provider "aws" {
  region = var.region

  access_key = "mock_access_key"
  secret_key = "mock_secret_key"

  skip_credentials_validation = true
  skip_requesting_account_id  = true
  skip_metadata_api_check     = true

  # PCI DSS 12.5.1 requires an inventory of in-scope system components.
  # Deriving that from tags beats maintaining a spreadsheet that drifts away
  # from reality the first time someone provisions something by hand.
  #
  # The default is "connected-to" rather than "cde", because PCI separates
  # the two and flattening them loses the distinction an assessor cares
  # about. Connected-to covers anything that can reach the cardholder data
  # environment or provides security services to it: the control plane
  # authorises every request into the CDE, the identity provider authenticates
  # them, the VPC and its routing *are* the segmentation control, and the log
  # group is the audit trail. All in scope, none of it handling a PAN.
  #
  # The CDE node group overrides this to "cde" in nodes.tf.
  #
  # Worth noticing how little ends up genuinely out of scope. That is not a
  # tagging artefact, it is what a single shared cluster means, and it is the
  # argument for the reserved node pool here and for a separate CDE cluster
  # once the tenant count makes one affordable.
  default_tags {
    tags = {
      Platform  = var.cluster_name
      ManagedBy = "opentofu"
      PCIScope  = "connected-to"
    }
  }
}
