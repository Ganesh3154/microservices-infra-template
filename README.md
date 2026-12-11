# microservices-infra-template

Terraform template for AWS infrastructure behind a single-page app, a backend-for-frontend (BFF) and any number of microservices.

```
Browser ──► CloudFront ──► S3 (SPA build)
   │
   └──────► BFF  (ALB ► ECS Fargate)
              │
              ├──► core    (ALB ► ECS Fargate ► RDS PostgreSQL)
              ├──► orders  (ALB ► ECS Fargate ► RDS PostgreSQL)
              └──► ...     one per entry in `services`
```

| Component | Resources |
|---|---|
| SPA | Private S3 bucket, CloudFront with origin access control, client-side routing fallback to `index.html`, optional custom domain |
| BFF | ECR, Fargate service on the shared cluster, Application Load Balancer (optional HTTPS on a custom domain), CloudWatch logs, SSM secrets |
| Microservices | Per service: ECR, Fargate service, Application Load Balancer, its own RDS PostgreSQL 18 database in private subnets, CloudWatch logs, SSM secrets |
| Network | VPC with public subnets (tasks, load balancers) and private subnets (databases) in two AZs; no NAT |
| CI access | One GitHub OIDC deploy role per app repo and environment |
| Bastion | Optional SSH host for reaching the private databases |

## Layout

```
bootstrap/                      Account-level, applied once: state bucket, GitHub OIDC provider
modules/
  network/                      VPC and subnets
  ecs-cluster/                  One ECS cluster per environment, shared by its services
  spa/                          S3 + CloudFront
  bff/                          ECR, ECS Fargate service, ALB, IAM, logs, secrets
  service/                      One microservice: ECR, ECS Fargate service, ALB, RDS, IAM, logs, secrets
  github-deploy-role/           OIDC role for one repo + GitHub environment
  bastion/                      SSH bastion for database access
stack/                          Composes the modules for one environment
  envs/<env>.tfvars             Shared per-environment values (committed)
  envs/<env>.local.tfvars       Account and personal values (git-ignored; see local.tfvars.example)
  envs/<env>.s3.tfbackend       Per-environment state location
```

`development` and `production` match the GitHub environments the app repos' CI pipelines deploy to. Every resource is named `<project>-<env>-<component>`, e.g. `myapp-development-core-alb`.

## Starting a new project

1. Create a repo from this template.
2. In `stack/envs/development.tfvars` and `production.tfvars`, set `project`, `region`, `spa_bucket_name` and the `services` you need.
3. Set the state bucket's region in `stack/envs/*.s3.tfbackend`.
4. For each environment, copy `stack/envs/local.tfvars.example` to `stack/envs/<env>.local.tfvars` and fill in the GitHub owner and repos. The IDs come from:
   ```sh
   gh api users/<owner> --jq .id
   gh api repos/<owner>/<repo> --jq .id
   ```
   The deploy roles trust GitHub's immutable subject (`owner@id/repo@id`), so a renamed or re-created repo or account cannot take over a role.

## First-time setup

The state bucket's name is kept out of the code: export it once and pass it at `init`.

```sh
export TF_STATE_BUCKET=<state-bucket-name>
export AWS_REGION=<region>

# 1. Account-level resources. The bucket does not exist yet, so the first apply
#    uses local state: comment out the backend block in bootstrap/main.tf, then
cd bootstrap
terraform init
terraform apply -var state_bucket_name=$TF_STATE_BUCKET -var region=$AWS_REGION -var project=<project>
#    restore the backend block and move the state into the new bucket
terraform init -migrate-state -backend-config="bucket=$TF_STATE_BUCKET" -backend-config="region=$AWS_REGION"

# 2. An environment
cd ../stack
terraform init -backend-config=envs/development.s3.tfbackend -backend-config="bucket=$TF_STATE_BUCKET"
terraform apply -var-file=envs/development.tfvars -var-file=envs/development.local.tfvars
```

Switch environments with `terraform init -reconfigure -backend-config=envs/<env>.s3.tfbackend -backend-config="bucket=$TF_STATE_BUCKET"`.

After the first apply:

1. Set real values for any secrets listed in `bff_secret_names` or a service's `secret_names`. Terraform only creates placeholders and never overwrites them:
   ```sh
   aws ssm put-parameter --overwrite --type SecureString \
     --name /<project>-<env>-bff/<SECRET_NAME> --value '<value>'
   ```
2. Copy the outputs into each repo's GitHub environment: `terraform output spa_github`, `bff_github`, and `services_github` (one entry per service).
3. Push each repo's deploy branch, services first and the BFF last. Until its first image is pushed, a service has nothing to run.

## Adding a microservice

Each microservice is one entry in `services`. To add one, copy the `core` entry under a new key:

```hcl
services = {
  core = {
    db_deletion_protection = false
  }

  orders = {
    cpu    = 256
    memory = 512
  }
}
```

Then add its repo under the same key in each `<env>.local.tfvars`:

```hcl
service_repositories = {
  core   = { name = "core-service", id = 123 }
  orders = { name = "orders-service", id = 456 }
}
```

After `terraform apply`, the new service has its own ECR repo, Fargate service, load balancer, PostgreSQL database and deploy role. Copy its entry from `terraform output services_github` into the new repo's GitHub environment. The BFF gets the service's URL as `ORDERS_SERVICE_URL`, though running BFF tasks only pick it up on their next deploy.

Service names are lowercase letters and digits (`orders`, `billing2`), because they are also the database names. Terraform rejects an entry that has no matching repo.

Each service runs its own load balancer and database, so every service you add costs roughly one ALB plus one RDS instance per environment.

Removing an entry destroys that service, including its database, unless `db_deletion_protection` is on (the default). RDS keeps a final snapshot either way.

### Service settings

Every field is optional; the defaults are in `stack/variables.tf`.

| Field | Default | |
|---|---|---|
| `cpu`, `memory` | `512`, `1024` | Fargate task size (1024 CPU units = 1 vCPU, memory in MiB) |
| `desired_count` | `0` | Running tasks; raise it once CI has pushed an image |
| `container_port` | `3000` | Port the app listens on; also passed as `PORT` |
| `health_check_path` | `/health` | Must return 200 for the ALB and the container health check |
| `environment` | `{}` | Plain env vars |
| `secret_names` | `[]` | Env vars read from SSM SecureString parameters under `/<project>-<env>-<service>/` |
| `db_instance_class` | `db.t4g.micro` | |
| `db_multi_az` | `false` | |
| `db_deletion_protection` | `true` | |

Each service container also receives `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER` and `DB_PASSWORD`. The master password is generated by RDS and stored in Secrets Manager. It never enters Terraform state. Create less-privileged application roles in the database yourself if you need them.

## How deploys and Terraform share ownership

- **BFF and services:** CI builds the image, registers a new task definition revision and updates the service. Terraform defines the baseline revision and ignores the service's `task_definition`, so `apply` never rolls back a deploy. After each deploy, CI writes the commit SHA to the `IMAGE_TAG_PARAMETER`. A revision Terraform registers (e.g. after an env var change) then uses the deployed image, and the next CI deploy picks it up.
- **SPA:** CI syncs the build to `s3://<bucket>/spa/dist` and invalidates CloudFront. Terraform never touches objects in the bucket.

## Custom domain for the SPA

Certificates are requested by hand in ACM, so DNS can live with any provider. CloudFront only accepts certificates from **us-east-1**.

1. Request and validate the certificate in us-east-1 (DNS validation; keep the validation record so ACM can renew).
2. Set `spa_domain_names` in `envs/<env>.tfvars`, then `terraform apply`. Terraform finds the issued certificate by the first domain; set `spa_certificate_domain` when the certificate is named differently (e.g. `*.example.com`). The first domain is also the canonical URL and the BFF's `CORS_ORIGIN`.
3. Add the CNAMEs from `terraform output spa_dns_records` at your DNS provider.

A bare apex domain (`example.com`) needs ALIAS or ANAME support at the DNS provider, or Route 53. Otherwise serve the SPA from a subdomain such as `www` and forward the apex to it.

## HTTPS for the API

CloudFront serves the SPA over HTTPS, so browsers block calls to a plain-HTTP load balancer. Pick one:

- `bff_domain_name`: the BFF gets its own domain, e.g. `api.example.com`. Request an ACM certificate for it in the stack's region (not us-east-1). The ALB then adds an HTTPS listener and redirects HTTP to it. Add the `bff_dns_record` output as a CNAME and point the SPA at `terraform output bff_url`.
- `spa_proxy_api = true`: CloudFront forwards `spa_api_path_pattern` (default `/api/*`; use `/graphql` for a GraphQL BFF) to the BFF. The SPA calls its own origin, with no CORS and no extra certificate.

## Database access

The databases sit in private subnets. To reach them, add your IP and SSH public key to `<env>.local.tfvars`:

```hcl
bastion_allowed_cidrs = ["203.0.113.7/32"]
bastion_public_key    = "ssh-ed25519 AAAA..."
```

After `apply`, `terraform output bastion_tunnel_commands` gives one SSH tunnel per database, each on its own local port from 5432 up. The master user is `<service>_admin`, and its password is in the RDS-managed Secrets Manager secret. Remove the values and apply again to delete the bastion.

## Security notes

- Each microservice's load balancer is internet-facing, like the BFF's, and serves plain HTTP unless given a certificate. Protect service APIs with their own authentication, such as an API key the BFF holds in `bff_secret_names` and the service checks via `secret_names`.
- Tasks run in public subnets with public IPs (no NAT costs). Their security groups accept traffic only from their own load balancer.
- `.gitignore` keeps state, plan files and `*.local.tfvars` out of the repo. Keep secrets out of `envs/<env>.tfvars`: it is committed.
