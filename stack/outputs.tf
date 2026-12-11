output "spa_url" {
  value = module.spa.url
}

# CNAME records to add at your DNS provider, pointing each domain at the
# distribution.
output "spa_dns_records" {
  value = [
    for d in var.spa_domain_names :
    { name = d, type = "CNAME", value = module.spa.domain_name }
  ]
}

output "bff_url" {
  value       = var.bff_domain_name == null ? "http://${module.bff.alb_dns_name}" : "https://${var.bff_domain_name}"
  description = "The API URL the SPA calls."
}

# CNAME record to add at your DNS provider for the BFF's custom domain.
output "bff_dns_record" {
  value = var.bff_domain_name == null ? null : {
    name = var.bff_domain_name, type = "CNAME", value = module.bff.alb_dns_name
  }
}

output "service_urls" {
  value = { for k, s in module.service : k => "http://${s.alb_dns_name}" }
}

output "service_db_endpoints" {
  value = { for k, s in module.service : k => s.db_endpoint }
}

# Each database on its own local port, from 5432 up in service-name order.
output "bastion_tunnel_commands" {
  value = length(module.bastion) == 0 ? null : {
    for i, k in sort(keys(module.service)) :
    k => "ssh -N -L ${5432 + i}:${module.service[k].db_endpoint} ec2-user@${module.bastion[0].public_ip}"
  }
  description = "Forwards a local port to each database; then psql -h localhost -p <port>."
}

# Values for the SPA repo's GitHub environment.
output "spa_github" {
  value = {
    AWS_ROLE_ARN               = module.spa_deploy_role.arn
    AWS_REGION                 = var.region
    S3_BUCKET_NAME             = module.spa.bucket_name
    CLOUDFRONT_DISTRIBUTION_ID = module.spa.distribution_id
  }
}

# Values for the BFF repo's GitHub environment.
output "bff_github" {
  value = {
    AWS_ROLE_ARN        = module.bff_deploy_role.arn
    AWS_REGION          = var.region
    ECR_REPOSITORY      = module.bff.ecr_repository_name
    ECS_CLUSTER         = module.ecs_cluster.name
    ECS_SERVICE         = module.bff.service_name
    ECS_TASK_DEFINITION = module.bff.task_definition_family
    ECS_CONTAINER_NAME  = module.bff.container_name
    IMAGE_TAG_PARAMETER = module.bff.image_tag_parameter_name
  }
}

# Values for each microservice repo's GitHub environment, keyed by service.
output "services_github" {
  value = {
    for k, s in module.service : k => {
      AWS_ROLE_ARN        = module.service_deploy_role[k].arn
      AWS_REGION          = var.region
      ECR_REPOSITORY      = s.ecr_repository_name
      ECS_CLUSTER         = module.ecs_cluster.name
      ECS_SERVICE         = s.service_name
      ECS_TASK_DEFINITION = s.task_definition_family
      ECS_CONTAINER_NAME  = s.container_name
      ECS_SUBNETS         = join(",", module.network.public_subnet_ids)
      ECS_SECURITY_GROUPS = s.service_security_group_id
      IMAGE_TAG_PARAMETER = s.image_tag_parameter_name
    }
  }
}
