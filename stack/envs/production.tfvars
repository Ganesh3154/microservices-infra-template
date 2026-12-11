# Shared, non-secret values for the production environment. Replace the
# example values. Personal and account values go in the untracked
# production.local.tfvars (see local.tfvars.example).

project           = "myapp"
environment       = "production"
region            = "us-east-1"
spa_bucket_name   = "myapp-production-spa" # globally unique
bff_desired_count = 2

# spa_domain_names = ["app.example.com"]
# bff_domain_name  = "api.example.com"

services = {
  core = {
    desired_count = 2
    db_multi_az   = true
  }
}
