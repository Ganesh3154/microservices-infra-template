variable "project" {
  type        = string
  description = "Short lowercase project name, the prefix of every resource name (<project>-<env>-<component>)."

  validation {
    condition     = can(regex("^[a-z][a-z0-9-]{1,20}$", var.project))
    error_message = "Lowercase letters, digits and hyphens, starting with a letter, at most 21 characters."
  }
}

variable "environment" {
  type = string

  validation {
    condition     = contains(["development", "production"], var.environment)
    error_message = "Must match a GitHub environment: development or production."
  }
}

variable "region" {
  type = string
}

variable "vpc_cidr" {
  type    = string
  default = "10.0.0.0/16"
}

# GitHub repos the deploy roles trust. Set in envs/<env>.local.tfvars.

variable "github_owner" {
  type = object({
    name = string
    id   = number
  })
  description = "GitHub user or organization that owns the app repos."
}

variable "spa_repository" {
  type        = object({ name = string, id = number })
  description = "SPA repo."
}

variable "bff_repository" {
  type        = object({ name = string, id = number })
  description = "BFF repo."
}

variable "service_repositories" {
  type        = map(object({ name = string, id = number }))
  description = "One repo per entry in var.services, under the same key."

  validation {
    condition     = alltrue([for k in keys(var.services) : contains(keys(var.service_repositories), k)])
    error_message = "Every entry in services needs a repo here under the same key."
  }
}

# SPA

variable "spa_bucket_name" {
  type        = string
  description = "Globally unique S3 bucket name for the SPA build."
}

variable "spa_domain_names" {
  type        = list(string)
  default     = []
  description = "Custom domains for the SPA, e.g. [\"app.example.com\"]. The first is the canonical URL and the BFF's CORS origin."
}

variable "spa_certificate_domain" {
  type        = string
  default     = null
  description = "Primary domain of the issued us-east-1 ACM certificate for the SPA, e.g. \"*.example.com\". Defaults to the first of spa_domain_names."
}

variable "spa_proxy_api" {
  type        = bool
  default     = false
  description = "Proxy spa_api_path_pattern through CloudFront to the BFF, so the SPA and API share one HTTPS origin."
}

variable "spa_api_path_pattern" {
  type        = string
  default     = "/api/*"
  description = "Path forwarded to the BFF when spa_proxy_api is on, e.g. \"/graphql\"."
}

# BFF

variable "bff_cpu" {
  type    = number
  default = 256
}

variable "bff_memory" {
  type    = number
  default = 512
}

variable "bff_desired_count" {
  type    = number
  default = 0
}

variable "bff_container_port" {
  type    = number
  default = 3000
}

variable "bff_health_check_path" {
  type    = string
  default = "/health"
}

variable "bff_domain_name" {
  type        = string
  default     = null
  description = "Custom domain for the BFF, e.g. \"api.example.com\". Needs an issued ACM certificate for it in var.region; the ALB then serves HTTPS and redirects HTTP."
}

variable "bff_environment" {
  type        = map(string)
  default     = {}
  description = "Extra or overriding container env vars. Secrets go in bff_secret_names, not here."
}

variable "bff_secret_names" {
  type        = list(string)
  default     = []
  description = "Env vars read from SSM SecureString parameters under /<project>-<env>-bff/, e.g. [\"CORE_SERVICE_API_KEY\"]."
}

# Microservices

variable "services" {
  type = map(object({
    cpu                    = optional(number, 512)
    memory                 = optional(number, 1024)
    desired_count          = optional(number, 0)
    container_port         = optional(number, 3000)
    health_check_path      = optional(string, "/health")
    environment            = optional(map(string), {})
    secret_names           = optional(list(string), [])
    db_instance_class      = optional(string, "db.t4g.micro")
    db_multi_az            = optional(bool, false)
    db_deletion_protection = optional(bool, true)
  }))
  description = "Microservices behind the BFF, keyed by a short name such as core or orders. Each gets its own ECS service, load balancer, PostgreSQL database and deploy role. Add one by copying an entry."

  validation {
    condition     = length(var.services) > 0 && alltrue([for k in keys(var.services) : can(regex("^[a-z][a-z0-9]{1,15}$", k))])
    error_message = "At least one service; names are lowercase letters and digits, starting with a letter, 2-16 characters (they become database names)."
  }
}

# Bastion

variable "bastion_allowed_cidrs" {
  type        = list(string)
  default     = []
  description = "CIDRs allowed to SSH into the bastion, e.g. [\"203.0.113.7/32\"]. Empty means no bastion."
}

variable "bastion_instance_type" {
  type        = string
  default     = "t3.nano"
  description = "Any type works; the AMI follows its architecture. Try another if EC2 reports InsufficientInstanceCapacity."
}

variable "bastion_subnet_index" {
  type        = number
  default     = 0
  description = "Which public subnet (and so which AZ) the bastion runs in; change it if an AZ is out of capacity."
}

variable "bastion_public_key" {
  type        = string
  default     = null
  description = "SSH public key for the bastion (contents of an .pub file)."
}
