# One microservice: ECS Fargate behind its own Application Load Balancer, with
# its own PostgreSQL database on RDS. The stack creates one per entry in
# var.services.
#
# CI owns the running image, as for the BFF: Terraform defines the baseline task
# definition and ignores the service's task definition afterwards.
#
# The database master password is generated and stored in Secrets Manager by
# RDS (it never enters Terraform state) and injected into the container as
# DB_PASSWORD.

variable "name" {
  type = string
}

variable "cluster_arn" {
  type        = string
  description = "The environment's shared ECS cluster."
}

variable "vpc_id" {
  type = string
}

variable "subnet_ids" {
  type        = list(string)
  description = "Public subnets for the load balancer and tasks."
}

variable "ecr_repository_name" {
  type = string
}

variable "container_name" {
  type = string
}

variable "container_port" {
  type    = number
  default = 3000
}

variable "health_check_path" {
  type    = string
  default = "/health"
}

variable "image_tag" {
  type        = string
  default     = "latest"
  description = "Initial value of the IMAGE_TAG parameter, used only until CI's first deploy records a commit SHA."
}

variable "cpu" {
  type        = number
  default     = 512
  description = "CPU units: 1024 = 1 vCPU."
}

variable "memory" {
  type        = number
  default     = 1024
  description = "MiB."
}

variable "desired_count" {
  type    = number
  default = 0
}

variable "environment" {
  type        = map(string)
  default     = {}
  description = "Plain environment variables for the container. Overrides the DB_* defaults."
}

variable "secret_names" {
  type        = list(string)
  default     = []
  description = "Env vars read from SSM SecureString parameters under /<name>/. Terraform creates them with a placeholder; set real values outside Terraform."
}

variable "certificate_arn" {
  type        = string
  default     = null
  description = "ACM certificate for an HTTPS listener. Without it the ALB serves HTTP only."
}

variable "log_retention_days" {
  type    = number
  default = 30
}

# Database

variable "db_subnet_ids" {
  type        = list(string)
  description = "Private subnets in at least two AZs for the database."
}

variable "db_engine_version" {
  type        = string
  default     = "18"
  description = "Major version; RDS applies minor upgrades in the maintenance window."
}

variable "db_instance_class" {
  type    = string
  default = "db.t4g.micro"
}

variable "db_allocated_storage" {
  type        = number
  default     = 20
  description = "GiB."
}

variable "db_max_allocated_storage" {
  type        = number
  default     = 100
  description = "Storage autoscaling ceiling in GiB."
}

variable "db_name" {
  type = string
}

variable "db_username" {
  type        = string
  description = "Master user; RDS generates and stores its password."
}

variable "db_multi_az" {
  type    = bool
  default = false
}

variable "db_backup_retention_days" {
  type    = number
  default = 7
}

variable "db_deletion_protection" {
  type        = bool
  default     = true
  description = "Blocks deleting the database. Turn off, apply, then destroy."
}

data "aws_region" "current" {}

# ---------------------------------------------------------------------------
# Image registry
# ---------------------------------------------------------------------------

resource "aws_ecr_repository" "this" {
  name                 = var.ecr_repository_name
  image_tag_mutability = "MUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }
}

resource "aws_ecr_lifecycle_policy" "this" {
  repository = aws_ecr_repository.this.name

  policy = jsonencode({
    rules = [{
      rulePriority = 1
      description  = "Keep the last 20 images"
      selection = {
        tagStatus   = "any"
        countType   = "imageCountMoreThan"
        countNumber = 20
      }
      action = { type = "expire" }
    }]
  })
}

# ---------------------------------------------------------------------------
# Secrets and logs
# ---------------------------------------------------------------------------

resource "aws_ssm_parameter" "secret" {
  for_each = toset(var.secret_names)

  name  = "/${var.name}/${each.value}"
  type  = "SecureString"
  value = "change-me"

  lifecycle {
    ignore_changes = [value]
  }
}

# The image CI last deployed: CI writes the commit SHA here after each deploy.
# Terraform reads it back (refresh picks up CI's value; ignore_changes keeps it
# from being reset), so a revision Terraform registers, e.g. after an env var
# change, runs the deployed image rather than a tag that does not exist.
resource "aws_ssm_parameter" "image_tag" {
  name           = "/${var.name}/deploy/IMAGE_TAG"
  type           = "String"
  insecure_value = var.image_tag

  lifecycle {
    ignore_changes = [insecure_value]
  }
}

resource "aws_cloudwatch_log_group" "this" {
  name              = "/ecs/${var.name}"
  retention_in_days = var.log_retention_days
}

# ---------------------------------------------------------------------------
# IAM
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "ecs_tasks_assume" {
  statement {
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "execution" {
  name               = "${var.name}-execution-role"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

# Lets ECS read the SSM parameters and the RDS-managed password when it starts
# a task. The password secret uses the AWS-managed KMS key, so no kms:Decrypt.
data "aws_iam_policy_document" "execution_secrets" {
  statement {
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [aws_db_instance.this.master_user_secret[0].secret_arn]
  }

  dynamic "statement" {
    for_each = length(var.secret_names) > 0 ? [1] : []

    content {
      actions   = ["ssm:GetParameters"]
      resources = [for p in aws_ssm_parameter.secret : p.arn]
    }
  }
}

resource "aws_iam_role_policy" "execution_secrets" {
  name   = "read-secrets"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.execution_secrets.json
}

# The application's own permissions; empty until it calls AWS APIs.
resource "aws_iam_role" "task" {
  name               = "${var.name}-task-role"
  assume_role_policy = data.aws_iam_policy_document.ecs_tasks_assume.json
}

# ---------------------------------------------------------------------------
# Networking
# ---------------------------------------------------------------------------

resource "aws_security_group" "alb" {
  name        = "${var.name}-alb-sg"
  description = "Public HTTP(S) to the load balancer"
  vpc_id      = var.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "alb_http" {
  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 80
  to_port           = 80
}

resource "aws_vpc_security_group_ingress_rule" "alb_https" {
  count = var.certificate_arn == null ? 0 : 1

  security_group_id = aws_security_group.alb.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "tcp"
  from_port         = 443
  to_port           = 443
}

resource "aws_vpc_security_group_egress_rule" "alb_to_service" {
  security_group_id            = aws_security_group.alb.id
  referenced_security_group_id = aws_security_group.service.id
  ip_protocol                  = "tcp"
  from_port                    = var.container_port
  to_port                      = var.container_port
}

resource "aws_security_group" "service" {
  name        = "${var.name}-service-sg"
  description = "Service tasks: traffic from the load balancer only"
  vpc_id      = var.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "service_from_alb" {
  security_group_id            = aws_security_group.service.id
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = var.container_port
  to_port                      = var.container_port
}

# Image pulls, the database, telemetry.
resource "aws_vpc_security_group_egress_rule" "service_all" {
  security_group_id = aws_security_group.service.id
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# The database accepts connections from this service's tasks only. It has no egress
# rules: RDS needs none for normal operation.
resource "aws_security_group" "db" {
  name        = "${var.name}-rds-sg"
  description = "PostgreSQL from the service tasks only"
  vpc_id      = var.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "db_from_service" {
  security_group_id            = aws_security_group.db.id
  referenced_security_group_id = aws_security_group.service.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

# ---------------------------------------------------------------------------
# Database
# ---------------------------------------------------------------------------

resource "aws_db_subnet_group" "this" {
  name       = "${var.name}-rds-subnet-group"
  subnet_ids = var.db_subnet_ids
}

resource "aws_db_instance" "this" {
  identifier     = "${var.name}-rds"
  engine         = "postgres"
  engine_version = var.db_engine_version
  instance_class = var.db_instance_class

  db_name                     = var.db_name
  username                    = var.db_username
  manage_master_user_password = true

  allocated_storage     = var.db_allocated_storage
  max_allocated_storage = var.db_max_allocated_storage
  storage_type          = "gp3"
  storage_encrypted     = true

  db_subnet_group_name   = aws_db_subnet_group.this.name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false
  multi_az               = var.db_multi_az

  backup_retention_period    = var.db_backup_retention_days
  backup_window              = "20:00-21:00"         # UTC
  maintenance_window         = "sun:21:30-sun:22:30" # UTC
  auto_minor_version_upgrade = true
  copy_tags_to_snapshot      = true

  deletion_protection       = var.db_deletion_protection
  skip_final_snapshot       = false
  final_snapshot_identifier = "${var.name}-rds-final"
}

# ---------------------------------------------------------------------------
# Load balancer
# ---------------------------------------------------------------------------

resource "aws_lb" "this" {
  name               = "${var.name}-alb"
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = var.subnet_ids
}

resource "aws_lb_target_group" "this" {
  name                 = "${var.name}-tg"
  vpc_id               = var.vpc_id
  port                 = var.container_port
  protocol             = "HTTP"
  target_type          = "ip"
  deregistration_delay = 30

  health_check {
    path                = var.health_check_path
    matcher             = "200"
    interval            = 15
    healthy_threshold   = 2
    unhealthy_threshold = 3
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = var.certificate_arn == null ? "forward" : "redirect"
    target_group_arn = var.certificate_arn == null ? aws_lb_target_group.this.arn : null

    dynamic "redirect" {
      for_each = var.certificate_arn == null ? [] : [1]

      content {
        port        = "443"
        protocol    = "HTTPS"
        status_code = "HTTP_301"
      }
    }
  }
}

resource "aws_lb_listener" "https" {
  count = var.certificate_arn == null ? 0 : 1

  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = "ELBSecurityPolicy-TLS13-1-2-2021-06"
  certificate_arn   = var.certificate_arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this.arn
  }
}

# ---------------------------------------------------------------------------
# ECS
# ---------------------------------------------------------------------------

locals {
  container_environment = merge(
    {
      DB_HOST = aws_db_instance.this.address
      DB_PORT = tostring(aws_db_instance.this.port)
      DB_NAME = var.db_name
      DB_USER = var.db_username
    },
    var.environment,
    { PORT = tostring(var.container_port) },
  )
}

resource "aws_ecs_task_definition" "this" {
  family                   = "${var.name}-taskdef"
  requires_compatibilities = ["FARGATE"]
  network_mode             = "awsvpc"
  cpu                      = var.cpu
  memory                   = var.memory
  execution_role_arn       = aws_iam_role.execution.arn
  task_role_arn            = aws_iam_role.task.arn

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = "X86_64"
  }

  container_definitions = jsonencode([{
    name      = var.container_name
    image     = "${aws_ecr_repository.this.repository_url}:${aws_ssm_parameter.image_tag.insecure_value}"
    essential = true

    portMappings = [{
      containerPort = var.container_port
      protocol      = "tcp"
    }]

    environment = [
      for k, v in local.container_environment :
      { name = k, value = v }
    ]

    secrets = concat(
      [
        for k in var.secret_names :
        { name = k, valueFrom = aws_ssm_parameter.secret[k].arn }
      ],
      # The "password" key of the RDS-managed secret's JSON.
      [{ name = "DB_PASSWORD", valueFrom = "${aws_db_instance.this.master_user_secret[0].secret_arn}:password::" }],
    )

    healthCheck = {
      command     = ["CMD-SHELL", "wget -qO- http://localhost:${var.container_port}${var.health_check_path} || exit 1"]
      interval    = 30
      timeout     = 5
      retries     = 3
      startPeriod = 30
    }

    logConfiguration = {
      logDriver = "awslogs"
      options = {
        awslogs-group         = aws_cloudwatch_log_group.this.name
        awslogs-region        = data.aws_region.current.region
        awslogs-stream-prefix = "ecs"
      }
    }
  }])
}

resource "aws_ecs_service" "this" {
  name                              = "${var.name}-service"
  cluster                           = var.cluster_arn
  task_definition                   = aws_ecs_task_definition.this.arn
  desired_count                     = var.desired_count
  launch_type                       = "FARGATE"
  health_check_grace_period_seconds = 60

  network_configuration {
    subnets          = var.subnet_ids
    security_groups  = [aws_security_group.service.id]
    assign_public_ip = true
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.this.arn
    container_name   = var.container_name
    container_port   = var.container_port
  }

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  lifecycle {
    ignore_changes = [task_definition]
  }

  depends_on = [aws_lb_listener.http]
}

# ---------------------------------------------------------------------------
# Outputs
# ---------------------------------------------------------------------------

output "ecr_repository_name" {
  value = aws_ecr_repository.this.name
}

output "ecr_repository_arn" {
  value = aws_ecr_repository.this.arn
}

output "service_name" {
  value = aws_ecs_service.this.name
}

output "task_definition_family" {
  value = aws_ecs_task_definition.this.family
}

output "container_name" {
  value = var.container_name
}

output "task_role_arns" {
  value = [aws_iam_role.execution.arn, aws_iam_role.task.arn]
}

output "service_security_group_id" {
  value       = aws_security_group.service.id
  description = "For one-off tasks such as migrations, which need the database."
}

output "db_security_group_id" {
  value       = aws_security_group.db.id
  description = "For admin access paths such as a bastion, which add their own ingress rule."
}

output "alb_dns_name" {
  value = aws_lb.this.dns_name
}

output "db_endpoint" {
  value = aws_db_instance.this.endpoint
}

output "db_master_secret_arn" {
  value = aws_db_instance.this.master_user_secret[0].secret_arn
}

output "image_tag_parameter_name" {
  value       = aws_ssm_parameter.image_tag.name
  description = "CI writes the deployed commit SHA here."
}

output "image_tag_parameter_arn" {
  value = aws_ssm_parameter.image_tag.arn
}
