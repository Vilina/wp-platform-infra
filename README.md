# WordPress Platform Infrastructure (Repository 1)

Foundational infrastructure shared by the WordPress application: networking, DNS certificates, and encryption keys. It changes rarely. The application layer (ALB, EC2 Auto Scaling, RDS, EFS) lives in the application repository and reads this repo's exports from SSM Parameter Store.

Each environment (`dev`, `prod`) is a separate deployment of the same code with its own variables and its own state.

## What it creates (per environment)

| Area | Resources | Names (dev example) |
| --- | --- | --- |
| VPC | VPC with an isolated CIDR range | `dev-wp-vpc` |
| Subnets | Public and private subnet in each AZ | `dev-wp-public-eu-central-1a`, `dev-wp-private-eu-central-1a` |
| Gateways | Internet Gateway; NAT Gateway(s) with Elastic IPs | `dev-wp-igw`, `dev-wp-nat-eu-central-1a` |
| Routing | Public route table (to IGW); one private route table per AZ (to NAT) | `dev-wp-public-rt`, `dev-wp-private-rt-eu-central-1a` |
| DNS / TLS | ACM certificate for the environment's domain, validated in the shared hosted zone | `dev-wp-cert` |
| KMS | Customer managed keys for RDS, EFS, Secrets Manager and EBS, with rotation | `alias/dev-wp-rds`, `alias/dev-wp-efs`, `alias/dev-wp-secrets`, `alias/dev-wp-ebs` |
| Exports | SSM parameters under `/platform/<env>/...` | `/platform/dev/vpc/id` |

Every resource also carries `Environment`, `Project`, `ManagedBy` and `Repository` tags through the provider's `default_tags`.

### Environment differences

| Setting | dev | prod |
| --- | --- | --- |
| VPC CIDR | `10.10.0.0/16` | `10.20.0.0/16` |
| Subnet size | `/24` | `/20` |
| Public subnets | `10.10.0.0/24`, `10.10.1.0/24` | `10.20.0.0/20`, `10.20.16.0/20` |
| Private subnets | `10.10.128.0/24`, `10.10.129.0/24` | `10.20.128.0/20`, `10.20.144.0/20` |
| NAT Gateways | 1 (shared) | 1 per AZ |
| KMS deletion window | 7 days | 30 days |

Public subnets use the lower half of the VPC range and private subnets the upper half, so either tier can grow without renumbering the other. The VPCs are not peered, so there is no route between dev and prod.

## Project structure

```text
wp-platform-infra/
├── bootstrap/              # one-time: GitHub OIDC roles + S3 state bucket (see bootstrap/README.md)
├── config/
│   ├── dev.backend         # S3 backend settings for dev  (key platform/dev/terraform.tfstate)
│   ├── dev.tfvars          # dev variables
│   ├── prod.backend        # S3 backend settings for prod (key platform/prod/terraform.tfstate)
│   └── prod.tfvars         # prod variables
├── .github/workflows/      # CI: plan/apply and destroy
├── terraform.tf            # Terraform version, AWS provider, default tags, empty S3 backend
├── variables.tf            # Input variables
├── locals.tf               # Naming prefix, AZ list, subnet CIDR calculation, account lookups
├── network.tf              # VPC, subnets, IGW, NAT, route tables
├── dns.tf                  # Hosted zone lookup, ACM certificate + DNS validation
├── kms.tf                  # KMS keys, key policies, aliases
├── ssm.tf                  # SSM Parameter Store exports
└── outputs.tf              # Terraform outputs
```

## Route 53 hosted zone

The hosted zone already exists and is **shared** by dev and prod. It's looked up with a `data "aws_route53_zone"` source, never created, imported or destroyed. If both environment states imported it, each would own the zone, and destroying dev would try to delete it.

Each environment only adds its own records to the zone:

- this repo: ACM DNS validation records for the environment's `domain_name`
- application repo: the ALB alias record (`dev.<zone>` / `<zone>`), using the zone ID from `/platform/<env>/dns/zone-id`

Set `hosted_zone_name` and `domain_name` in `config/<env>.tfvars`.

## KMS key policies

All four keys share one policy shape:

1. **Account administration:** the account root principal has `kms:*`, so access is managed through IAM policies (standard AWS default).
2. **Service-only use:** principals in this account may encrypt, decrypt and create grants only when the request comes through the key's own service (`kms:ViaService` = `rds.<region>.amazonaws.com`, `elasticfilesystem...`, `secretsmanager...` or `ec2...` for EBS). The RDS key can't be used directly or by EFS, for example.

Automatic yearly key rotation is enabled.

## Exports for other repositories

Identifiers are published both as Terraform outputs and as SSM parameters:

| SSM parameter | Type | Value |
| --- | --- | --- |
| `/platform/<env>/vpc/id` | String | VPC ID |
| `/platform/<env>/vpc/cidr` | String | VPC CIDR |
| `/platform/<env>/subnets/public/ids` | StringList | Public subnet IDs |
| `/platform/<env>/subnets/private/ids` | StringList | Private subnet IDs |
| `/platform/<env>/dns/zone-id` | String | Hosted zone ID |
| `/platform/<env>/dns/zone-name` | String | Hosted zone name |
| `/platform/<env>/dns/domain-name` | String | Environment domain |
| `/platform/<env>/acm/certificate-arn` | String | Validated certificate ARN |
| `/platform/<env>/kms/rds/arn` | String | RDS key ARN |
| `/platform/<env>/kms/efs/arn` | String | EFS key ARN |
| `/platform/<env>/kms/secrets/arn` | String | Secrets Manager key ARN |
| `/platform/<env>/kms/ebs/arn` | String | EBS key ARN (EC2 instance disks) |

Reading them in the application repo:

```hcl
data "aws_ssm_parameter" "private_subnet_ids" {
  name = "/platform/${var.environment}/subnets/private/ids"
}

locals {
  private_subnet_ids = split(",", data.aws_ssm_parameter.private_subnet_ids.value)
}
```

## Remote state

State lives in the bucket created by [`bootstrap/`](bootstrap/README.md). Both environments share the bucket and use separate keys:

| Environment | Backend file | State key |
| --- | --- | --- |
| dev | `config/dev.backend` | `platform/dev/terraform.tfstate` |
| prod | `config/prod.backend` | `platform/prod/terraform.tfstate` |

Locking uses an S3 lock file (`use_lockfile = true`, Terraform 1.10+), so no DynamoDB table is needed. The GitHub Actions roles from bootstrap can only reach their own environment's `platform/<env>/` folder.

## Configuration

Everything environment-specific is set in files, not in the code. Change the file, then plan and apply.

| Where | What it sets |
| --- | --- |
| `config/<env>.tfvars` | Per-environment values (table below) |
| `config/<env>.backend` | State bucket, state key, region and state KMS key (from bootstrap's outputs) |
| `bootstrap/terraform.tfvars` (git-ignored) | Account-level setup: GitHub repositories, CI role permissions, server roles. See [bootstrap configuration](bootstrap/README.md#configuration) |
| GitHub repository and environment variables | Role ARNs, region and Terraform version for the workflows. See [Deployment lifecycle](#deployment-lifecycle), step 2 |

Variables in `config/<env>.tfvars` (defined in `variables.tf`):

| Variable | dev | prod | What it sets |
| --- | --- | --- | --- |
| `environment` | `dev` | `prod` | Prefix of every resource name (`dev-wp-vpc`) and the `Environment` tag |
| `aws_region` | `eu-central-1` | `eu-central-1` | Region of all resources |
| `project_name` | `wp` (default) | `wp` (default) | Second part of resource names |
| `tags` | `{}` (default) | `{}` (default) | Extra tags on every resource |
| `vpc_cidr` | `10.10.0.0/16` | `10.20.0.0/16` | VPC address range; must not overlap between environments |
| `az_count` | `2` | `2` | Number of Availability Zones |
| `subnet_newbits` | `8` (/24 subnets) | `4` (/20 subnets) | Subnet size |
| `single_nat_gateway` | `true` | `false` | One NAT gateway in total, or one per AZ |
| `hosted_zone_name` | `vilina.c-loud.am` | `vilina.c-loud.am` | Existing Route 53 zone to look up |
| `domain_name` | `dev.vilina.c-loud.am` | `vilina.c-loud.am` | Site address: certificate name, exported for wp-app's DNS record |
| `subject_alternative_names` | `[]` (default) | `[]` (default) | Extra names on the certificate |
| `kms_deletion_window_in_days` | `7` | `30` | Waiting days before a deleted KMS key is gone |
| `ssm_parameter_prefix` | `/platform` (default) | `/platform` (default) | Root path of the SSM exports |

## Deployment lifecycle

Four layers, deployed in this order. Each later layer reads what the earlier one created.

| Layer | Where | How it's deployed | How often |
| --- | --- | --- | --- |
| 1. Bootstrap | [`bootstrap/`](bootstrap/README.md) | **From your laptop** with an admin IAM user (`terraform apply`) | Once, then again only when CI or server roles change |
| 2. Platform | this repo | GitHub Actions | Every merge to `main` |
| 3. Golden AMI | `wp-app/packer/` | **From your laptop** with Packer | When the image changes (OS, PHP, WordPress version) |
| 4. Application | [wp-app](https://github.com/Vilina/wp-app) | GitHub Actions | Every merge to `main` |

### First deploy (empty account)

Prerequisite: a Route 53 public hosted zone already exists in the account. Its name is set in `hosted_zone_name` and each environment's site address in `domain_name`, both in wp-platform-infra `config/<env>.tfvars` (currently `vilina.c-loud.am`, with `dev.vilina.c-loud.am` for dev). Terraform only looks the zone up; it never creates or deletes it.

1. **Bootstrap, from the laptop.** It creates the state bucket and its KMS key, the GitHub OIDC provider, the 8 CI roles and the 2 server roles. CI can't create these itself, because the roles are what CI signs in with.
   ```bash
   cd wp-platform-infra/bootstrap && terraform init && terraform apply
   ```
   Its state stays on the laptop (`bootstrap/terraform.tfstate`, git-ignored); keep a copy.
2. **GitHub setup, in both repos** (values from `terraform output` in `bootstrap/`; which repositories may sign in is set in bootstrap's `github_repository` and `additional_repositories`):
   - Environments `dev` and `prod`, each limited to the `main` branch; add yourself as required reviewer on `prod`.
   - Repository variables `AWS_DEV_PLAN_ROLE_ARN`, `AWS_PROD_PLAN_ROLE_ARN`, `AWS_REGION`, `TF_VERSION`.
   - Environment variable `AWS_APPLY_ROLE_ARN` in `dev` and in `prod`.
3. **Platform:** merge to `main` in wp-platform-infra (or run **Terraform Apply**). Dev applies, then prod after your approval. It creates the network, certificate, KMS keys and the SSM exports under `/platform/<env>/`.
4. **Golden AMI, from the laptop**, once the platform exists:
   ```bash
   cd wp-app/packer && packer init . && packer build .
   ```
5. **Application:** merge to `main` in wp-app (or run **Terraform Apply**). Dev applies, then prod after approval. The first server installs WordPress.

### Changing things later

- Infrastructure changes: pull request → **Terraform Verify** (fmt, validate, Trivy, plans) → merge → **Terraform Apply**.
- A change in `bootstrap/` (CI roles, server roles): **apply it from the laptop first**, then merge. The workflows ignore `bootstrap/`.
- New image: build with Packer, then apply wp-app; the Auto Scaling group replaces the servers (instance refresh).

### Destroy and rebuild

- **Destroy:** run **Terraform Destroy** (pick the environment, retype its name) in **wp-app first, then wp-platform-infra**. The platform can't be removed while the application still uses its network and keys.
- Bootstrap and the AMI stay; they cost almost nothing.
- **Rebuild:** run **Terraform Apply** in wp-platform-infra, then in wp-app. No laptop steps needed.
- Deleting bootstrap is the very last step, only when nothing is left: see [`bootstrap/`](bootstrap/README.md).

## Running locally

Requires Terraform 1.10+ and AWS credentials with admin access to the account.

```bash
aws sts get-caller-identity
```

Dev (prod is the same with `prod` in place of `dev`):

```bash
terraform init -reconfigure -backend-config=config/dev.backend
```

```bash
terraform plan -var-file=config/dev.tfvars
```

```bash
terraform apply -var-file=config/dev.tfvars
```

Always run `init -reconfigure` with the matching backend file when switching environments. Planning prod variables against dev state would try to turn dev into prod.

To use a named AWS CLI profile, prefix the commands with `AWS_PROFILE=<profile>`.

## CI/CD

GitHub Actions authenticates to AWS through OIDC using the roles created in [`bootstrap/`](bootstrap/README.md), so no AWS keys are stored in GitHub. See [Deployment lifecycle](#deployment-lifecycle) for the GitHub environments and variables to configure.

## Cost notes

NAT Gateways are billed per hour (about $32/month each) plus data processed. Dev runs one; prod runs one per AZ so an AZ outage doesn't cut outbound internet for the other AZs. Each KMS key costs about $1/month.
