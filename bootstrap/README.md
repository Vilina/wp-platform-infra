# Bootstrap: CI access and Terraform state bucket

Creates everything the main project needs before its first `terraform init`:

1. The GitHub Actions OIDC provider and IAM roles for the **dev** and **prod** environments
2. The S3 bucket that holds Terraform state, per-environment `tfvars` and other environment config files

Dev and prod share one AWS account, so this runs **once**, with admin credentials, from a laptop.

## GitHub Actions OIDC roles

GitHub Actions gets short-lived AWS credentials through OIDC, so no AWS access keys are stored in GitHub.

| Role | Assumable by (`sub` claim) | AWS permissions | State access |
| --- | --- | --- | --- |
| `wp-platform-github-dev-plan` | pull requests, pushes to `main` | `ReadOnlyAccess` | read `dev/*`, write lock file |
| `wp-platform-github-dev-apply` | jobs with `environment: dev` | `apply_role_policy_arns` | read/write `dev/*` |
| `wp-platform-github-prod-plan` | pull requests, pushes to `main` | `ReadOnlyAccess` | read `prod/*`, write lock file |
| `wp-platform-github-prod-apply` | jobs with `environment: prod` | `apply_role_policy_arns` | read/write `prod/*` |

Repositories listed in `additional_repositories` (the application repo, `app`) get the same four roles, named `wp-platform-github-<key>-<env>-plan|apply`. They trust that repository instead, keep their state under `<state_key_prefix>/<env>/`, and share each environment's permissions with the roles above.

Every role also:

- is denied access to every other state prefix (other environments, other repositories) and to `bootstrap/*`
- is denied changes to the `wp-platform-github-*` roles, the OIDC provider, and the state bucket's settings (policy, versioning, encryption, deleting object versions), so CI can't widen its own access or wipe state history

Apply role permissions are set per environment in `apply_role_policy_arns`. Dev and prod share an account, so an apply role with `AdministratorAccess` can change the other environment's resources; only the state is separated.

Environments listed in `tag_scoped_apply_environments` (dev) get a custom policy instead, paired with `ReadOnlyAccess`:

- allows changes only to resources created with, or carrying, the tag `Environment=<env>` (set by the platform's `default_tags`)
- allows untaggable things by name: KMS aliases `alias/<name_prefix>-*`, SSM parameters under `<ssm_path>/`, Route 53 records matching `dns_names`
- denies anything on resources tagged for another environment, changing or removing the `Environment` tag, and all IAM changes (so the role can't create a more powerful role for itself); `iam:PassRole` is allowed only for the environment's server role, only to EC2

A new taggable resource type needs no policy change. A new untaggable one shows up as `AccessDenied` in the dev apply job and needs a name-based rule in `github-oidc.tf`.

## Server roles

`instance-roles.tf` creates an IAM role and instance profile `<name_prefix>-ec2` for the WordPress servers of each environment in `instance_roles` (e.g. `dev-wp-ec2`). They are here because the dev apply role may not create IAM roles; wp-app attaches the profile by name. The role may read secrets named `<name_prefix>-*`, decrypt them with its environment's KMS keys (only through Secrets Manager), mount and write its environment's EFS (`ClientMount`, `ClientWrite`), and use SSM Session Manager (`AmazonSSMManagedInstanceCore`). Keys and file systems are matched by their `Environment` tag, because they are created after bootstrap.

If the account already has a `token.actions.githubusercontent.com` OIDC provider, set `create_oidc_provider = false`.

## State bucket

- S3 bucket, named `<project_name>-tfstate-<account_id>-<region>` by default
- Versioning (so you can recover any earlier state or tfvars file)
- SSE-S3 (AES256) default encryption
- Public access fully blocked, ACLs disabled (`BucketOwnerEnforced`)
- A bucket policy that denies non-HTTPS access
- A lifecycle rule that deletes old versions after `noncurrent_version_retention_days` (default 90)
- `prevent_destroy`, so `terraform destroy` can't delete the bucket by mistake

No DynamoDB table is needed: the main project locks state with an S3 lock file (`use_lockfile = true`).

## Suggested bucket layout

```text
s3://<bucket>/
├── bootstrap/terraform.tfstate   # optional, see "Migrating bootstrap state"
├── dev/
│   ├── terraform.tfstate
│   └── terraform.tfvars
└── prod/
    ├── terraform.tfstate
    └── terraform.tfvars
```

CI roles are scoped to their environment's prefix, so dev and prod files must live under `dev/` and `prod/`.

## Configuration

Set in `bootstrap/terraform.tfvars` (git-ignored; `terraform.tfvars.example` shows the format). Apply from the laptop after any change.

| Variable | Default | Current value | What it sets |
| --- | --- | --- | --- |
| `aws_region` | `eu-central-1` | `eu-central-1` | Region of the state bucket |
| `project_name` | `wp-platform` | `aca-wp-platform` | Prefix of the bucket name and the CI role names |
| `bucket_name` | `null` | `null` | Explicit bucket name; null means `<project_name>-tfstate-<account_id>-<region>` |
| `noncurrent_version_retention_days` | `90` | `90` | Days old state versions are kept |
| `state_kms_deletion_window_in_days` | `30` | `30` | Waiting days before a deleted state key is gone |
| `tags` | `{}` | `Owner = platform-team` | Extra tags |
| `environments` | `["dev", "prod"]` | same | Environments that get CI roles and a state folder |
| `github_repository` | `Vilina/wp-platform-infra` | same | Repository (`<owner>/<repo>`) whose workflows may use the platform CI roles |
| `github_oidc_subject_prefix` | `null` | `repo:Vilina@6444773/wp-platform-infra@1391292037` | Exact start of GitHub's OIDC `sub` claim; needed for repos with immutable subjects |
| `additional_repositories` | `{}` | `app` = `Vilina/wp-app`, state folder `app` | Other repositories that get their own set of CI roles |
| `github_default_branch` | `main` | `main` | Branch whose pushes may use the plan roles |
| `create_oidc_provider` | `true` | `true` | Create the GitHub OIDC provider (false if the account has one) |
| `apply_role_policy_arns` | dev ReadOnly, prod Admin | same | Managed policies on each apply role |
| `tag_scoped_apply_environments` | `{}` | `dev`: `dev-wp`, `/platform/dev`, `dev.vilina.c-loud.am` | Environments whose apply roles may only touch resources tagged with their name, plus the names AWS can't tag |
| `state_key_prefix` | `platform` | `platform` | Folder of the platform states in the bucket |
| `instance_roles` | `{}` | `dev-wp`, `prod-wp` | Environments that get a server role `<name_prefix>-ec2` |

`tag_scoped_apply_environments.dns_names` must match the platform's `domain_name`, and `instance_roles` must match wp-app's resource prefix (`<environment>-<project_name>`).

## Usage

```bash
cd bootstrap
cp terraform.tfvars.example terraform.tfvars   # optional, defaults work too
terraform init
terraform apply
terraform output
```

Then configure GitHub in both repositories (environments, repository and environment variables) as described in [Deployment lifecycle](../README.md#deployment-lifecycle), step 2.

Workflows must request `id-token: write`. Apply jobs must declare `environment: dev` or `environment: prod`, because the apply roles only trust that `sub` claim.

Apply this folder again from the laptop whenever its roles change; the workflows ignore `bootstrap/`.

## Bootstrap state

The bucket doesn't exist until this runs, so bootstrap state starts out **local** (`bootstrap/terraform.tfstate`, which is git-ignored). Keep it, or move it into the bucket.

### Migrating bootstrap state (optional)

After the first apply, create `bootstrap/backend.tf`:

```hcl
terraform {
  backend "s3" {
    bucket       = "<bucket_name output>"
    key          = "bootstrap/terraform.tfstate"
    region       = "eu-central-1"
    encrypt      = true
    use_lockfile = true
  }
}
```

and run:

```bash
terraform init -migrate-state
```

Then delete the local `terraform.tfstate*` files.

## Deleting the bucket

Remove the `prevent_destroy` block first, then empty every object version and delete the bucket. Do this only after destroying all infrastructure whose state lives in it.
