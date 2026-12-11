locals {
  name = "${var.project}-${var.environment}"

  # OIDC subjects use GitHub's immutable form, owner@id/repo@id.
  github_owner = "${var.github_owner.name}@${var.github_owner.id}"

  # The BFF finds each microservice through <NAME>_SERVICE_URL, e.g.
  # CORE_SERVICE_URL. bff_environment can override any of these.
  bff_environment = merge(
    { CORS_ORIGIN = module.spa.url },
    { for k, s in module.service : "${upper(k)}_SERVICE_URL" => "http://${s.alb_dns_name}" },
    var.bff_environment,
  )
}

data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

module "network" {
  source = "../modules/network"

  name       = local.name
  cidr_block = var.vpc_cidr
}

module "ecs_cluster" {
  source = "../modules/ecs-cluster"

  name = "${local.name}-cluster"
}

# ---------------------------------------------------------------------------
# SPA
# ---------------------------------------------------------------------------

# The certificate is requested by hand in ACM (DNS may live outside AWS); look
# it up by domain so the repo holds no ARN and a reissued certificate is picked
# up.
data "aws_acm_certificate" "spa" {
  count    = length(var.spa_domain_names) > 0 ? 1 : 0
  provider = aws.us_east_1

  domain      = coalesce(var.spa_certificate_domain, var.spa_domain_names[0])
  statuses    = ["ISSUED"]
  most_recent = true
}

module "spa" {
  source = "../modules/spa"

  name              = "${local.name}-spa"
  bucket_name       = var.spa_bucket_name
  api_origin_domain = var.spa_proxy_api ? module.bff.alb_dns_name : null
  api_path_pattern  = var.spa_api_path_pattern
  domain_names      = var.spa_domain_names
  certificate_arn   = one(data.aws_acm_certificate.spa[*].arn)
}

# ---------------------------------------------------------------------------
# BFF
# ---------------------------------------------------------------------------

# Requested by hand like the SPA's, but in var.region: an ALB uses a regional
# certificate.
data "aws_acm_certificate" "bff" {
  count = var.bff_domain_name == null ? 0 : 1

  domain      = var.bff_domain_name
  statuses    = ["ISSUED"]
  most_recent = true
}

module "bff" {
  source = "../modules/bff"

  name                = "${local.name}-bff"
  cluster_arn         = module.ecs_cluster.arn
  vpc_id              = module.network.vpc_id
  subnet_ids          = module.network.public_subnet_ids
  ecr_repository_name = "${local.name}-bff-ecr"
  container_name      = "bff"
  container_port      = var.bff_container_port
  health_check_path   = var.bff_health_check_path
  cpu                 = var.bff_cpu
  memory              = var.bff_memory
  desired_count       = var.bff_desired_count
  certificate_arn     = one(data.aws_acm_certificate.bff[*].arn)
  environment         = local.bff_environment
  secret_names        = var.bff_secret_names
}

# ---------------------------------------------------------------------------
# Microservices: one per entry in var.services
# ---------------------------------------------------------------------------

module "service" {
  source   = "../modules/service"
  for_each = var.services

  name                = "${local.name}-${each.key}"
  cluster_arn         = module.ecs_cluster.arn
  vpc_id              = module.network.vpc_id
  subnet_ids          = module.network.public_subnet_ids
  db_subnet_ids       = module.network.private_subnet_ids
  ecr_repository_name = "${local.name}-${each.key}-ecr"
  container_name      = each.key
  container_port      = each.value.container_port
  health_check_path   = each.value.health_check_path
  cpu                 = each.value.cpu
  memory              = each.value.memory
  desired_count       = each.value.desired_count
  environment         = each.value.environment
  secret_names        = each.value.secret_names

  db_name                = each.key
  db_username            = "${each.key}_admin"
  db_instance_class      = each.value.db_instance_class
  db_multi_az            = each.value.db_multi_az
  db_deletion_protection = each.value.db_deletion_protection
}

# ---------------------------------------------------------------------------
# Bastion: SSH access to the databases, created only when the personal values
# in envs/<env>.local.tfvars are present.
# ---------------------------------------------------------------------------

module "bastion" {
  source = "../modules/bastion"
  count  = length(var.bastion_allowed_cidrs) > 0 && var.bastion_public_key != null ? 1 : 0

  name                  = "${local.name}-bastion"
  vpc_id                = module.network.vpc_id
  subnet_id             = module.network.public_subnet_ids[var.bastion_subnet_index]
  instance_type         = var.bastion_instance_type
  allowed_cidrs         = var.bastion_allowed_cidrs
  public_key            = var.bastion_public_key
  db_security_group_ids = { for k, s in module.service : k => s.db_security_group_id }
}

# ---------------------------------------------------------------------------
# GitHub Actions deploy roles (each repo's GitHub environment gets the matching
# *_github output)
# ---------------------------------------------------------------------------

data "aws_iam_policy_document" "spa_deploy" {
  statement {
    actions   = ["s3:ListBucket"]
    resources = [module.spa.bucket_arn]
  }

  statement {
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["${module.spa.bucket_arn}/spa/*"]
  }

  statement {
    actions   = ["cloudfront:CreateInvalidation"]
    resources = [module.spa.distribution_arn]
  }
}

module "spa_deploy_role" {
  source = "../modules/github-deploy-role"

  name               = "${local.name}-spa-deploy-role"
  oidc_provider_arn  = data.aws_iam_openid_connect_provider.github.arn
  repository         = "${local.github_owner}/${var.spa_repository.name}@${var.spa_repository.id}"
  github_environment = var.environment
  policy_json        = data.aws_iam_policy_document.spa_deploy.json
}

data "aws_iam_policy_document" "bff_deploy" {
  statement {
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = [module.bff.ecr_repository_arn]
  }

  # Task definition actions do not support resource-level permissions.
  statement {
    actions   = ["ecs:DescribeTaskDefinition", "ecs:RegisterTaskDefinition"]
    resources = ["*"]
  }

  statement {
    actions   = ["ecs:UpdateService", "ecs:DescribeServices"]
    resources = ["arn:aws:ecs:${var.region}:*:service/${module.ecs_cluster.name}/${module.bff.service_name}"]
  }

  statement {
    actions   = ["iam:PassRole"]
    resources = module.bff.task_role_arns

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  # Record the deployed image for Terraform (see the IMAGE_TAG parameter).
  statement {
    actions   = ["ssm:PutParameter"]
    resources = [module.bff.image_tag_parameter_arn]
  }
}

module "bff_deploy_role" {
  source = "../modules/github-deploy-role"

  name               = "${local.name}-bff-deploy-role"
  oidc_provider_arn  = data.aws_iam_openid_connect_provider.github.arn
  repository         = "${local.github_owner}/${var.bff_repository.name}@${var.bff_repository.id}"
  github_environment = var.environment
  policy_json        = data.aws_iam_policy_document.bff_deploy.json
}

data "aws_iam_policy_document" "service_deploy" {
  for_each = module.service

  statement {
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = [each.value.ecr_repository_arn]
  }

  # Task definition actions do not support resource-level permissions.
  statement {
    actions   = ["ecs:DescribeTaskDefinition", "ecs:RegisterTaskDefinition"]
    resources = ["*"]
  }

  statement {
    actions   = ["ecs:UpdateService", "ecs:DescribeServices"]
    resources = ["arn:aws:ecs:${var.region}:*:service/${module.ecs_cluster.name}/${each.value.service_name}"]
  }

  # One-off tasks CI runs before a deploy, such as database migrations.
  statement {
    actions   = ["ecs:RunTask"]
    resources = ["arn:aws:ecs:${var.region}:*:task-definition/${each.value.task_definition_family}:*"]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [module.ecs_cluster.arn]
    }
  }

  statement {
    actions   = ["ecs:DescribeTasks"]
    resources = ["arn:aws:ecs:${var.region}:*:task/${module.ecs_cluster.name}/*"]
  }

  statement {
    actions   = ["iam:PassRole"]
    resources = each.value.task_role_arns

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  # Record the deployed image for Terraform (see the IMAGE_TAG parameter).
  statement {
    actions   = ["ssm:PutParameter"]
    resources = [each.value.image_tag_parameter_arn]
  }
}

module "service_deploy_role" {
  source   = "../modules/github-deploy-role"
  for_each = var.services

  name               = "${local.name}-${each.key}-deploy-role"
  oidc_provider_arn  = data.aws_iam_openid_connect_provider.github.arn
  repository         = "${local.github_owner}/${var.service_repositories[each.key].name}@${var.service_repositories[each.key].id}"
  github_environment = var.environment
  policy_json        = data.aws_iam_policy_document.service_deploy[each.key].json
}
