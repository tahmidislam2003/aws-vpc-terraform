# AWS VPC with Terraform

Three-tier VPC, modeled on production patterns, deployed via Terraform to AWS. Public, private, and data subnets across two availability zones, with least-privilege chained security groups, NACLs, NAT gateway, and VPC flow logs to S3.

29 resources deployed. All destroyed after screenshots were taken.

---

## Architecture

```mermaid
graph TD
    Internet -->|HTTPS 443| IGW[Internet Gateway]

    subgraph VPC["VPC — 10.0.0.0/16 · Flow Logs → S3"]
        subgraph Public["Public Tier"]
            PubSub1[10.0.1.0/24<br/>us-east-1a]
            PubSub2[10.0.2.0/24<br/>us-east-1b]
            NAT[NAT Gateway]
            ALB_SG[ALB Security Group<br/>inbound: 443 from 0.0.0.0/0]
        end

        subgraph Private["Private Tier"]
            PrivSub1[10.0.10.0/24<br/>us-east-1a]
            PrivSub2[10.0.20.0/24<br/>us-east-1b]
            App_SG[App Security Group<br/>inbound: 8080 from ALB SG only]
        end

        subgraph Data["Data Tier — no internet route"]
            DataSub1[10.0.100.0/24<br/>us-east-1a]
            DataSub2[10.0.200.0/24<br/>us-east-1b]
            DB_SG[DB Security Group<br/>inbound: 5432 from App SG only]
        end
    end

    IGW --> PubSub1
    IGW --> PubSub2
    PubSub1 --> NAT
    ALB_SG -->|port 8080| App_SG
    App_SG -->|port 5432| DB_SG
    NAT -.->|outbound| PrivSub1
    NAT -.->|outbound| PrivSub2
```

---

## Overview

I built a three-tier VPC that mirrors how production AWS environments are typically structured for a web application: a public tier for load balancers, a private tier for application servers, and a data tier for databases. Each tier has its own subnets, route tables, and security boundaries.

The focus was on getting the security controls right: chained security groups that don't use hardcoded CIDRs, NACLs as a stateless second layer, and flow logs capturing all traffic to S3 for forensics.

---

## AWS account

| Detail | Value |
|---|---|
| Account | WorkloadAccount (943193395057) |
| Region | us-east-1 |
| Deployed via | `terraform.deployer` IAM user (AdministratorAccess) |
| CLI profile | `workload` |
| Resources deployed | 29 |

---

## Terraform files

```
terraform/
├── main.tf            # Provider config (workload account, us-east-1)
├── variables.tf       # VPC CIDR, subnet CIDRs, AZs, project name
├── vpc.tf             # VPC resource with DNS support enabled
├── subnets.tf         # 6 subnets (2 public, 2 private, 2 data)
├── routing.tf         # Route tables and associations
├── nat.tf             # Internet gateway, EIP, NAT gateway
├── security_groups.tf # ALB, App, and DB security groups
├── nacls.tf           # NACLs for the public, private, and data tiers
├── flow_logs.tf       # VPC flow log → S3 bucket
└── outputs.tf         # VPC ID, subnet IDs, NAT gateway ID, flow log bucket
```

---

## Network design

### Subnets

| Subnet | CIDR | AZ | Route |
|---|---|---|---|
| Public 1 | 10.0.1.0/24 | us-east-1a | IGW |
| Public 2 | 10.0.2.0/24 | us-east-1b | IGW |
| Private 1 | 10.0.10.0/24 | us-east-1a | NAT Gateway |
| Private 2 | 10.0.20.0/24 | us-east-1b | NAT Gateway |
| Data 1 | 10.0.100.0/24 | us-east-1a | None |
| Data 2 | 10.0.200.0/24 | us-east-1b | None |

### Route tables

Three route tables, one per tier:
- Public: `0.0.0.0/0 → Internet Gateway`
- Private: `0.0.0.0/0 → NAT Gateway` (outbound only, no inbound from internet)
- Data: no default route (fully isolated from internet, inbound and outbound)

---

## Security groups

The three security groups are chained: each one references the previous group as its source rather than using IP CIDRs. This is the correct pattern for multi-tier applications.

```hcl
# ALB SG: accepts HTTPS from internet
ingress {
  from_port   = 443
  to_port     = 443
  protocol    = "tcp"
  cidr_blocks = ["0.0.0.0/0"]
}

# App SG: only accepts traffic from ALB SG
ingress {
  from_port       = 8080
  to_port         = 8080
  protocol        = "tcp"
  security_groups = [aws_security_group.alb.id]
}

# DB SG: only accepts traffic from App SG
ingress {
  from_port       = 5432
  to_port         = 5432
  protocol        = "tcp"
  security_groups = [aws_security_group.app.id]
}
```

The DB SG has no egress rule. Terraform removes AWS's default allow-all egress rule, so the database can't initiate any outbound connection, while replies to the app tier still flow because security groups are stateful. Inbound, it only opens port 5432 to the App SG.

---

## NACLs

NACLs are stateless, which means you have to explicitly allow both inbound and outbound traffic, including return traffic on ephemeral ports.

Public subnet NACL rules:

```hcl
# Inbound: HTTPS from internet
rule 100 - allow TCP 443 from 0.0.0.0/0

# Inbound: ephemeral ports for return traffic
rule 200 - allow TCP 1024-65535 from 0.0.0.0/0

# Outbound: all traffic
rule 100 - allow all to 0.0.0.0/0
```

The ephemeral port range (1024-65535) is required because TCP responses use dynamically assigned ports. Without this rule, the NACL blocks the return packets and connections fail, something that's easy to miss and hard to debug.

### Private and data tier NACLs

The private and data tiers each have their own NACL instead of the VPC's default NACL, which allows all traffic. This gives the data tier a subnet-level layer behind its security group.

Private subnet NACL rules:

```hcl
# Inbound: app traffic from the load balancer
rule 100/101 - allow TCP 8080 from each public subnet

# Inbound: return traffic (internet replies via NAT, database replies)
rule 200 - allow TCP 1024-65535 from 0.0.0.0/0

# Outbound: all traffic (security groups control per-server egress)
rule 100 - allow all to 0.0.0.0/0
```

Data subnet NACL rules:

```hcl
# Inbound: PostgreSQL from the app tier only
rule 100/101 - allow TCP 5432 from each private subnet

# Outbound: replies to the app tier only
rule 100/101 - allow TCP 1024-65535 to each private subnet
```

Everything else hits the implicit deny, so the database tier only accepts PostgreSQL from the app subnets even if its security group were misconfigured. DNS to the VPC resolver is not filtered by NACLs.

---

## VPC flow logs

```hcl
resource "aws_flow_log" "main" {
  vpc_id               = aws_vpc.main.id
  traffic_type         = "ALL"
  log_destination_type = "s3"
  log_destination      = aws_s3_bucket.flow_logs.arn
}
```

Flow logs capture all traffic (ACCEPT and REJECT) for the entire VPC and ship them to an S3 bucket with a random suffix to avoid naming conflicts. This is the first place you look when debugging network connectivity issues or investigating suspicious traffic patterns.

---

## Screenshots

### 1. terraform apply — 29 resources created
![Everything created](screenshots/Everything_created.png)

`terraform apply` output showing all 29 resources created successfully. This includes the VPC, 6 subnets, 3 route tables, 6 route table associations, internet gateway, EIP, NAT gateway, 3 security groups, NACL with 3 rules, flow log, and S3 bucket.

---

### 2. VPC in console
![VPC](screenshots/Security_VPC.png)

The VPC in the AWS console with the correct CIDR (10.0.0.0/16), DNS resolution and DNS hostnames both enabled. DNS resolution lets instances look up names through the VPC's built-in resolver; DNS hostnames gives instances their own DNS names.

---

### 3. All 6 subnets
![Subnets](screenshots/Subnets.png)

All 6 subnets across two AZs. The naming convention (`-public-`, `-private-`, `-data-`) makes the tier visible without opening each subnet. CIDRs are non-overlapping and organized to make future expansion straightforward.

---

### 4. Route tables — three tiers
![Route tables](screenshots/Route_tables.png)

Three route tables, one per tier. Public routes through the IGW, private routes through the NAT gateway, data has no default route. The absence of a route is the control; you can't add a route to nowhere, you just don't add one.

---

### 5. Security groups
![Security groups](screenshots/Security_group.png)

All three security groups: ALB, App, and DB. Each one named with the project prefix so they're identifiable in the console without cross-referencing IDs.

---

### 6. Security group rules — chained references
![SG rules](screenshots/Security_group_rules.png)

The App SG inbound rules showing the source as the ALB SG ID (not a CIDR). Same pattern on the DB SG pointing to the App SG ID. This is the chaining pattern: if you replace the ALB SG, you update one reference and all downstream rules stay correct.

---

### 7. NAT gateway
![NAT gateway](screenshots/nat_gateway.png)

NAT gateway deployed in the first public subnet with an Elastic IP. Private subnets route outbound traffic through this; they can initiate connections to the internet (software updates, API calls) but cannot receive inbound connections. The data subnets don't route through NAT at all.

---

## Security decisions

**Why chain security groups instead of using CIDRs?**
If you hardcode a CIDR like `10.0.10.0/24` as the source in the DB SG, anything with an IP in that range can reach the database, not just the app servers. Referencing the App SG by ID means only instances actually attached to the App SG can connect, regardless of IP. It also means you don't have to update the rule if you re-subnet.

**Why does the data tier have no internet route at all?**
The database tier should never initiate or receive internet connections. Removing the route entirely is stronger than blocking it with a security group rule. A misconfigured SG can be changed accidentally, but a missing route table entry is harder to overlook. Defense in depth: no route + SG restriction.

**Why NACLs in addition to security groups?**
Security groups are stateful: they track connections and automatically allow return traffic. NACLs are stateless: every packet is evaluated independently. Having both means a misconfigured security group doesn't automatically bypass the network layer. They're independent controls operating at different layers (instance vs. subnet).

**Why log ALL traffic instead of just REJECT?**
ACCEPT logs show what's actually communicating inside the VPC. REJECT logs alone tell you what's being blocked, but you can't reconstruct a full traffic picture. For incident investigation, you need both: what went through and what was stopped.

---

## Skills demonstrated

- VPC architecture (three-tier, multi-AZ)
- Subnet design and CIDR allocation
- Route table configuration (IGW, NAT, no-route isolation)
- Security group chaining (least-privilege, no hardcoded CIDRs)
- Network ACLs (stateless rules, ephemeral port handling)
- NAT gateway for private subnet outbound access
- VPC flow logs to S3
- Terraform IaC (10 files, 29 resources deployed, multi-file organization)
- AWS multi-account deployment with named CLI profiles

---

## Known gaps and what I'd change in production

- **Deployment identity:** replace the `terraform.deployer` IAM user's long-lived access key with role assumption (`assume_role`) or a scoped deployment role run from a CI pipeline.
- **NAT high availability:** one NAT gateway per AZ, with a private route table per AZ, so the app tier keeps outbound access if one AZ fails. This lab used a single NAT gateway to limit cost.
- **Public NACL:** allow inbound traffic from the VPC CIDR so private-tier traffic on ports other than 443 (and UDP) can reach the NAT gateway.
- **Availability zones:** look them up with `data "aws_availability_zones"` instead of hardcoding names, so changing the region can't break the build.
- **Default security group:** manage it in Terraform with no rules, per the CIS AWS Foundations Benchmark.
- **Flow log retention:** send logs to a dedicated log-archive account with retention and deletion protection, so evidence outlives the infrastructure.
- **`count` vs `for_each`:** subnets use `count`, which tracks copies by list position, so removing an earlier CIDR would shift and rebuild later subnets. `for_each` with named keys avoids that.
- **Remote state:** encrypted S3 backend with state locking instead of local state.
- **Validation:** launch test instances in each tier, attempt allowed and blocked connections, and confirm the matching ACCEPT/REJECT records in the flow logs.

