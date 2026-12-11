# Shared, non-secret values for the development environment. Replace the
# example values. Personal and account values go in the untracked
# development.local.tfvars (see local.tfvars.example).

project         = "myapp"
environment     = "development"
region          = "us-east-1"
spa_bucket_name = "myapp-development-spa" # globally unique

# Custom domains (optional; see the README):
# spa_domain_names = ["dev.example.com"]
# bff_domain_name  = "api.dev.example.com"

# Microservices. Add one by copying an entry under a new key, then add its repo
# to service_repositories in the local file. Unset fields use the defaults in
# variables.tf.
services = {
  core = {
    environment = { LOG_LEVEL = "debug" }

    # A development database can be torn down freely.
    db_deletion_protection = false
  }

  # orders = {
  #   db_deletion_protection = false
  # }
}

bff_environment = {
  LOG_LEVEL = "debug"
}
