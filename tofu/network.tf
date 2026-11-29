# The network exists to make one claim true: nodes running cardholder data
# workloads are not reachable from the internet, and reach out only through a
# controlled path. PCI DSS requirement 1 is about exactly that boundary.

resource "aws_vpc" "this" {
  cidr_block = var.vpc_cidr

  # Both required by EKS. Without DNS hostnames the private endpoint below
  # cannot be resolved from inside the VPC, and the cluster comes up
  # unreachable in a way that is tedious to diagnose.
  enable_dns_support   = true
  enable_dns_hostnames = true

  tags = { Name = var.cluster_name }
}

# Nodes live here. No route to the internet gateway, so nothing in these
# subnets is addressable from outside the VPC no matter how a security group
# is later misconfigured. That is a routing property rather than a filtering
# one, which makes it considerably harder to undo by accident.
resource "aws_subnet" "private" {
  count = length(var.availability_zones)

  vpc_id            = aws_vpc.this.id
  availability_zone = var.availability_zones[count.index]
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, count.index)

  tags = {
    Name = "${var.cluster_name}-private-${var.availability_zones[count.index]}"
    # EKS reads this tag to decide where to place internal load balancers.
    "kubernetes.io/role/internal-elb" = "1"
  }
}

# Only the NAT gateway and any internet-facing load balancer belong here. No
# node ever gets an address in these.
resource "aws_subnet" "public" {
  count = length(var.availability_zones)

  vpc_id            = aws_vpc.this.id
  availability_zone = var.availability_zones[count.index]
  cidr_block        = cidrsubnet(var.vpc_cidr, 8, count.index + 100)

  tags = {
    Name                     = "${var.cluster_name}-public-${var.availability_zones[count.index]}"
    "kubernetes.io/role/elb" = "1"
  }
}

resource "aws_internet_gateway" "this" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = var.cluster_name }
}

# One NAT gateway, not one per zone.
#
# This is a deliberate and arguable tradeoff. One gateway is a single point of
# failure for outbound traffic and sends cross-zone traffic through a single
# zone, so losing that zone costs every node its egress. One per zone removes
# both problems and roughly triples the cost, which is dominated by hourly
# charges rather than data transfer.
#
# One is right for a platform this size. The thing that would change the
# answer is not tenant count, it is whether outbound availability is on the
# critical path for serving traffic: image pulls and telemetry tolerate a
# short outage, a synchronous call to an external payment processor does not.
#
# Switching is not a count bump. A route table can hold one default route, so
# a NAT per zone also needs a private route table per zone and associations
# pointing at the right one. Three resources change, not one.
resource "aws_eip" "nat" {
  domain = "vpc"
  tags   = { Name = "${var.cluster_name}-nat" }
}

resource "aws_nat_gateway" "this" {
  allocation_id = aws_eip.nat.id
  subnet_id     = aws_subnet.public[0].id
  tags          = { Name = var.cluster_name }

  depends_on = [aws_internet_gateway.this]
}

resource "aws_route_table" "public" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = "${var.cluster_name}-public" }
}

resource "aws_route" "public_internet" {
  route_table_id         = aws_route_table.public.id
  destination_cidr_block = "0.0.0.0/0"
  gateway_id             = aws_internet_gateway.this.id
}

resource "aws_route_table_association" "public" {
  count = length(var.availability_zones)

  subnet_id      = aws_subnet.public[count.index].id
  route_table_id = aws_route_table.public.id
}

# Outbound only, via NAT. There is no route from the internet back in, which
# is what keeps the node subnets unreachable.
resource "aws_route_table" "private" {
  vpc_id = aws_vpc.this.id
  tags   = { Name = "${var.cluster_name}-private" }
}

resource "aws_route" "private_nat" {
  route_table_id         = aws_route_table.private.id
  destination_cidr_block = "0.0.0.0/0"
  nat_gateway_id         = aws_nat_gateway.this.id
}

resource "aws_route_table_association" "private" {
  count = length(var.availability_zones)

  subnet_id      = aws_subnet.private[count.index].id
  route_table_id = aws_route_table.private.id
}
