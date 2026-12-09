resource "aws_network_acl" "public" {
    vpc_id = aws_vpc.main.id
    subnet_ids = aws_subnet.public[*].id

    tags = {
    Name = "${var.project_name}-public-nacl"
}
}

resource "aws_network_acl_rule" "public_inbound_https" {
    network_acl_id = aws_network_acl.public.id
    rule_number = 100
    egress = false
    protocol = "tcp"
    rule_action = "allow"
    cidr_block = "0.0.0.0/0"
    from_port = 443
    to_port = 443
}

resource "aws_network_acl_rule" "public_inbound_ephermal" {
    network_acl_id = aws_network_acl.public.id
    rule_number = 200
    egress = false
    protocol = "tcp"
    rule_action = "allow"
    cidr_block = "0.0.0.0/0"
    from_port = 1024
    to_port = 65535
}

resource "aws_network_acl_rule" "public_outbound_all" {
  network_acl_id = aws_network_acl.public.id
  rule_number    = 100
  egress         = true
  protocol       = "-1"
  rule_action    = "allow"
  cidr_block     = "0.0.0.0/0"
  from_port      = 0
  to_port        = 0
}

# -----------------------------------------------------------------------------
# Private tier NACL — app servers
# Added after the original deployment to give every tier its own subnet-level
# layer (defense in depth). Not deployed or tested.
# -----------------------------------------------------------------------------
resource "aws_network_acl" "private" {
  vpc_id     = aws_vpc.main.id
  subnet_ids = aws_subnet.private[*].id

  tags = {
    Name = "${var.project_name}-private-nacl"
  }
}

# Inbound: app traffic (8080) from the load balancer in each public subnet
resource "aws_network_acl_rule" "private_inbound_app" {
  count          = length(var.public_subnet_cidrs)
  network_acl_id = aws_network_acl.private.id
  rule_number    = 100 + count.index
  egress         = false
  protocol       = "tcp"
  rule_action    = "allow"
  cidr_block     = var.public_subnet_cidrs[count.index]
  from_port      = 8080
  to_port        = 8080
}

# Inbound: return traffic on ephemeral ports (replies from the internet via
# the NAT gateway, and replies from the database)
resource "aws_network_acl_rule" "private_inbound_ephemeral" {
  network_acl_id = aws_network_acl.private.id
  rule_number    = 200
  egress         = false
  protocol       = "tcp"
  rule_action    = "allow"
  cidr_block     = "0.0.0.0/0"
  from_port      = 1024
  to_port        = 65535
}

# Outbound: all traffic (updates via the NAT gateway, queries to the database,
# replies to the load balancer). Security groups control egress per server.
resource "aws_network_acl_rule" "private_outbound_all" {
  network_acl_id = aws_network_acl.private.id
  rule_number    = 100
  egress         = true
  protocol       = "-1"
  rule_action    = "allow"
  cidr_block     = "0.0.0.0/0"
  from_port      = 0
  to_port        = 0
}

# -----------------------------------------------------------------------------
# Data tier NACL — databases
# Only PostgreSQL from the private subnets in, and only replies back out.
# Everything else hits the implicit deny. Not deployed or tested.
# -----------------------------------------------------------------------------
resource "aws_network_acl" "data" {
  vpc_id     = aws_vpc.main.id
  subnet_ids = aws_subnet.data[*].id

  tags = {
    Name = "${var.project_name}-data-nacl"
  }
}

# Inbound: PostgreSQL (5432) from each private subnet only
resource "aws_network_acl_rule" "data_inbound_postgres" {
  count          = length(var.private_subnet_cidrs)
  network_acl_id = aws_network_acl.data.id
  rule_number    = 100 + count.index
  egress         = false
  protocol       = "tcp"
  rule_action    = "allow"
  cidr_block     = var.private_subnet_cidrs[count.index]
  from_port      = 5432
  to_port        = 5432
}

# Outbound: replies to the app servers on ephemeral ports only
resource "aws_network_acl_rule" "data_outbound_replies" {
  count          = length(var.private_subnet_cidrs)
  network_acl_id = aws_network_acl.data.id
  rule_number    = 100 + count.index
  egress         = true
  protocol       = "tcp"
  rule_action    = "allow"
  cidr_block     = var.private_subnet_cidrs[count.index]
  from_port      = 1024
  to_port        = 65535
}
