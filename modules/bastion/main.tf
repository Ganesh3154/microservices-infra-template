# SSH bastion for administering private databases. Port 22 is open only to
# allowed_cidrs; each database in db_security_group_ids accepts it on 5432.
# Tunnel through it:
#
#   ssh -i ~/.ssh/id_ed25519 -N -L 5432:<db-endpoint>:5432 ec2-user@<public_ip>
#
# The key pair is imported from a public key, so no private key is in state.

variable "name" {
  type = string
}

variable "vpc_id" {
  type = string
}

variable "subnet_id" {
  type        = string
  description = "A public subnet."
}

variable "allowed_cidrs" {
  type        = list(string)
  description = "CIDRs allowed to SSH in, e.g. [\"203.0.113.7/32\"]."

  validation {
    condition     = length(var.allowed_cidrs) > 0 && !contains(var.allowed_cidrs, "0.0.0.0/0")
    error_message = "List at least one CIDR, and not 0.0.0.0/0."
  }
}

variable "public_key" {
  type        = string
  description = "SSH public key (contents of an .pub file)."
}

variable "db_security_group_ids" {
  type        = map(string)
  description = "Database security groups to reach on 5432, keyed by a stable name."
}

variable "instance_type" {
  type    = string
  default = "t3.nano"
}

# Amazon Linux 2023 built for the instance type's architecture (arm64 for
# Graviton types such as t4g, x86_64 otherwise).
data "aws_ec2_instance_type" "this" {
  instance_type = var.instance_type
}

locals {
  architecture = contains(data.aws_ec2_instance_type.this.supported_architectures, "arm64") ? "arm64" : "x86_64"
}

data "aws_ssm_parameter" "ami" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-${local.architecture}"
}

resource "aws_key_pair" "this" {
  key_name   = "${var.name}-key"
  public_key = var.public_key
}

resource "aws_security_group" "this" {
  name        = "${var.name}-sg"
  description = "SSH bastion for database administration"
  vpc_id      = var.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "ssh" {
  for_each = toset(var.allowed_cidrs)

  security_group_id = aws_security_group.this.id
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 22
  to_port           = 22
}

resource "aws_vpc_security_group_egress_rule" "db" {
  for_each = var.db_security_group_ids

  security_group_id            = aws_security_group.this.id
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

# Package updates.
resource "aws_vpc_security_group_egress_rule" "https" {
  security_group_id = aws_security_group.this.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_ingress_rule" "db_from_bastion" {
  for_each = var.db_security_group_ids

  security_group_id            = each.value
  referenced_security_group_id = aws_security_group.this.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

resource "aws_instance" "this" {
  ami                         = data.aws_ssm_parameter.ami.value
  instance_type               = var.instance_type
  subnet_id                   = var.subnet_id
  vpc_security_group_ids      = [aws_security_group.this.id]
  key_name                    = aws_key_pair.this.key_name
  associate_public_ip_address = true

  metadata_options {
    http_tokens = "required"
  }

  root_block_device {
    encrypted = true
  }

  tags = {
    Name = var.name
  }

  # A new AMI release should not replace the bastion; replace it deliberately.
  lifecycle {
    ignore_changes = [ami]
  }
}

# Keeps the address stable across stop/start, so SSH configs keep working.
resource "aws_eip" "this" {
  instance = aws_instance.this.id
  domain   = "vpc"

  tags = {
    Name = var.name
  }
}

output "public_ip" {
  value = aws_eip.this.public_ip
}

output "security_group_id" {
  value = aws_security_group.this.id
}
