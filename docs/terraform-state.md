# Terraform state

Bootstrap the state bucket once from a trusted administrative session:

```bash
cd envs/bootstrap/state
terraform init
terraform apply
```

Then configure each environment root to use the S3 backend with native S3 state locking.

Example backend configuration:

```hcl
bucket       = "axoview-terraform-state-<account-id>-ap-southeast-1"
key          = "dev/platform/terraform.tfstate"
region       = "ap-southeast-1"
encrypt      = true
use_lockfile = true
```

Use separate keys:

```text
dev/platform/terraform.tfstate
dev/origin/terraform.tfstate
dev/edge/terraform.tfstate

prod/platform/terraform.tfstate
prod/origin/terraform.tfstate
prod/edge/terraform.tfstate

shared/artifacts/terraform.tfstate
```

The state bucket is versioned and private. Do not share state keys between dev and prod.
