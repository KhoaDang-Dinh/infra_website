locals {
  artifact_bucket_name = "${var.project_name}-artifacts-${data.aws_caller_identity.current.account_id}-${var.aws_region}"
  state_bucket_name    = "${var.project_name}-terraform-state-${data.aws_caller_identity.current.account_id}-${var.aws_region}"
  ecr_repository_name  = "${var.project_name}-backend"
  ecr_frontend_name    = "${var.project_name}-frontend"

  github_oidc_provider_arn = var.github_oidc_provider_arn != null ? var.github_oidc_provider_arn : aws_iam_openid_connect_provider.github[0].arn

  # GitHub issues the OIDC sub claim either as repo:owner/name:<context> or,
  # with immutable IDs, as repo:owner@<owner id>/name@<repo id>:<context>.
  # Trust both forms so the roles keep working whichever one GitHub sends.
  infra_subject_prefixes = distinct([
    "repo:${var.github_repository}",
    "repo:${split("/", var.github_repository)[0]}@${var.github_owner_id}/${split("/", var.github_repository)[1]}@${var.github_repository_id}",
  ])
  app_subject_prefixes = distinct([
    "repo:${var.github_application_repository}",
    "repo:${split("/", var.github_application_repository)[0]}@${var.github_owner_id}/${split("/", var.github_application_repository)[1]}@${var.github_application_repository_id}",
  ])

  # "bucket/prefix" of the operator config bucket, or null when unset.
  config_s3_path          = var.config_s3_uri == null ? null : trimsuffix(trimprefix(var.config_s3_uri, "s3://"), "/")
  config_bucket           = local.config_s3_path == null ? null : split("/", local.config_s3_path)[0]
  deployment_environments = toset(["dev", "prod"])

  bootstrap_parameters = {
    aws_region               = var.aws_region
    terraform_state_bucket   = aws_s3_bucket.terraform_state.bucket
    artifact_bucket          = aws_s3_bucket.artifacts.bucket
    ecr_repository           = aws_ecr_repository.backend.name
    ecr_frontend_repository  = aws_ecr_repository.frontend.name
    ecr_deploy_repository    = aws_ecr_repository.deploy.name
    image_publisher_role_arn = aws_iam_role.artifact_publisher.arn
    terraform_dev_role_arn   = aws_iam_role.terraform_dev.arn
    terraform_prod_role_arn  = aws_iam_role.terraform_prod.arn
    deployer_dev_role_arn    = aws_iam_role.deployer_dev.arn
    deployer_prod_role_arn   = aws_iam_role.deployer_prod.arn
  }
}

resource "aws_s3_bucket" "artifacts" {
  bucket = local.artifact_bucket_name
}

resource "aws_s3_bucket_public_access_block" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "artifacts" {
  bucket = aws_s3_bucket.artifacts.id

  rule {
    id     = "abort-incomplete-multipart-uploads"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
  }

  depends_on = [aws_s3_bucket_versioning.artifacts]
}

resource "aws_s3_bucket" "terraform_state" {
  bucket = local.state_bucket_name
}

resource "aws_s3_bucket_public_access_block" "terraform_state" {
  bucket = aws_s3_bucket.terraform_state.id

  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_versioning" "terraform_state" {
  bucket = aws_s3_bucket.terraform_state.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "terraform_state" {
  bucket = aws_s3_bucket.terraform_state.id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_ecr_repository" "backend" {
  name                 = local.ecr_repository_name
  image_tag_mutability = "IMMUTABLE"
  force_delete         = false

  encryption_configuration {
    encryption_type = "AES256"
  }

  image_scanning_configuration {
    scan_on_push = true
  }
}

# Static frontend build, shipped as an image (files under /site). The
# frontend publish Job in each cluster copies it to that environment's bucket.
resource "aws_ecr_repository" "frontend" {
  name                 = local.ecr_frontend_name
  image_tag_mutability = "IMMUTABLE"
  force_delete         = false

  encryption_configuration {
    encryption_type = "AES256"
  }

  image_scanning_configuration {
    scan_on_push = true
  }
}

# What each cluster's Argo CD deploys: deploy/k8s (base + one overlay) as an
# OCI artifact, published by infra CI. Tags `dev` and `prod` move to the latest
# published bundle (Argo CD follows them, like a branch); `<env>-<git sha>` tags
# record every publish. Argo CD reads it with a 12-hour ECR token that an
# in-cluster CronJob mints through Pod Identity, so no Git or registry key is
# stored anywhere.
resource "aws_ecr_repository" "deploy" {
  name                 = "${var.project_name}-deploy"
  image_tag_mutability = "MUTABLE"
  force_delete         = false

  encryption_configuration {
    encryption_type = "AES256"
  }
}

resource "aws_ssm_parameter" "bootstrap" {
  for_each = local.bootstrap_parameters

  name  = "/${var.project_name}/bootstrap/${each.key}"
  type  = "String"
  value = each.value

  tags = {
    Project  = var.project_name
    Contract = "bootstrap"
  }
}

resource "aws_ssm_parameter" "artifact_bucket" {
  for_each = local.deployment_environments
  name     = "/${var.project_name}/${each.key}/deployment/artifact_bucket"
  type     = "String"
  value    = aws_s3_bucket.artifacts.bucket
}

resource "aws_ssm_parameter" "ecr_repository" {
  for_each = local.deployment_environments
  name     = "/${var.project_name}/${each.key}/deployment/ecr_repository"
  type     = "String"
  value    = aws_ecr_repository.backend.name
}

resource "aws_ssm_parameter" "ecr_deploy_repository" {
  for_each = local.deployment_environments
  name     = "/${var.project_name}/${each.key}/deployment/ecr_deploy_repository"
  type     = "String"
  value    = aws_ecr_repository.deploy.name
}

resource "aws_ssm_parameter" "ecr_frontend_repository" {
  for_each = local.deployment_environments
  name     = "/${var.project_name}/${each.key}/deployment/ecr_frontend_repository"
  type     = "String"
  value    = aws_ecr_repository.frontend.name
}

resource "aws_iam_openid_connect_provider" "github" {
  count = var.github_oidc_provider_arn == null ? 1 : 0

  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

# Who may push release images: principals of this account, i.e. the axoview
# repository's self-hosted runner (PowerUserAccess), which assumes this role
# for each push. Trusting the account grants nothing new: a PowerUser
# principal could push to ECR directly. The role keeps pushes narrow (two
# repositories, nothing else) and visible as their own sessions in CloudTrail.
# To pin it to one runner, add a condition on aws:PrincipalArn.
data "aws_iam_policy_document" "image_publisher_trust" {
  statement {
    sid     = "SameAccountRunner"
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "AWS"
      identifiers = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:root"]
    }
  }
}

resource "aws_iam_role" "artifact_publisher" {
  name               = "${var.project_name}-image-publisher"
  assume_role_policy = data.aws_iam_policy_document.image_publisher_trust.json
}

# Axoview pushes its release images here and nothing else: the registry is
# the only contract between the application and this repository. Argo CD
# Image Updater picks new images up from ECR.
data "aws_iam_policy_document" "artifact_publisher" {
  statement {
    sid       = "EcrLogin"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid    = "PushReleaseImages"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = [aws_ecr_repository.backend.arn, aws_ecr_repository.frontend.arn]
  }
}

resource "aws_iam_role_policy" "artifact_publisher" {
  name   = "${var.project_name}-artifact-publisher"
  role   = aws_iam_role.artifact_publisher.id
  policy = data.aws_iam_policy_document.artifact_publisher.json
}

data "aws_iam_policy_document" "github_dev_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = [for p in local.infra_subject_prefixes : "${p}:ref:refs/heads/dev"]
    }
  }
}

data "aws_iam_policy_document" "github_prod_trust" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = [for p in local.infra_subject_prefixes : "${p}:ref:refs/heads/main"]
    }
  }
}

resource "aws_iam_role" "terraform_dev" {
  name               = "${var.project_name}-github-terraform-dev"
  assume_role_policy = data.aws_iam_policy_document.github_dev_trust.json
}

resource "aws_iam_role" "terraform_prod" {
  name               = "${var.project_name}-github-terraform-prod"
  assume_role_policy = data.aws_iam_policy_document.github_prod_trust.json
}

data "aws_iam_policy_document" "github_deploy_trust" {
  for_each = toset(["dev", "prod"])

  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values = each.key == "dev" ? concat(
        [for p in local.infra_subject_prefixes : "${p}:environment:dev"],
        [for p in local.app_subject_prefixes : "${p}:environment:dev"],
      ) : [for p in local.infra_subject_prefixes : "${p}:environment:prod"]
    }
  }
}

resource "aws_iam_role" "deployer_dev" {
  name               = "${var.project_name}-github-dev-deployer"
  assume_role_policy = data.aws_iam_policy_document.github_deploy_trust["dev"].json
}

resource "aws_iam_role" "deployer_prod" {
  name               = "${var.project_name}-github-prod-deployer"
  assume_role_policy = data.aws_iam_policy_document.github_deploy_trust["prod"].json
}

data "aws_iam_policy_document" "deployer" {
  for_each = {
    dev  = aws_iam_role.deployer_dev.id
    prod = aws_iam_role.deployer_prod.id
  }

  statement {
    sid    = "ReadArtifactObjects"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:ListBucket",
      "s3:GetBucketLocation",
    ]
    resources = [
      aws_s3_bucket.artifacts.arn,
      "${aws_s3_bucket.artifacts.arn}/releases/*",
      "arn:aws:s3:::${var.project_name}-${each.key}-frontend-*",
      "arn:aws:s3:::${var.project_name}-${each.key}-frontend-*/*",
    ]
  }

  statement {
    sid    = "DeployFrontend"
    effect = "Allow"
    actions = [
      "s3:PutObject",
      "s3:DeleteObject",
    ]
    resources = [
      "arn:aws:s3:::${var.project_name}-${each.key}-frontend-*/*",
    ]
  }

  statement {
    sid    = "ManageCloudFrontDeployment"
    effect = "Allow"
    actions = [
      "cloudfront:CreateInvalidation",
      "cloudfront:GetDistribution",
      "cloudfront:GetInvalidation", # aws cloudfront wait invalidation-completed
    ]
    resources = ["arn:aws:cloudfront::${data.aws_caller_identity.current.account_id}:distribution/*"]
  }

  statement {
    sid    = "ReadDeploymentParameters"
    effect = "Allow"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
    ]
    resources = [
      "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter/${var.project_name}/${each.key}/deployment/*",
    ]
  }

  statement {
    sid    = "DescribeEks"
    effect = "Allow"
    actions = [
      "eks:DescribeCluster",
    ]
    resources = ["arn:aws:eks:${var.aws_region}:${data.aws_caller_identity.current.account_id}:cluster/${var.project_name}-${each.key}"]
  }

  statement {
    sid       = "EcrLogin"
    effect    = "Allow"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid    = "PublishArtifactObjects"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
    ]
    resources = ["${aws_s3_bucket.artifacts.arn}/releases/*"]
  }

  # Prod canary workflow (.github/workflows/prod-canary.yml) and the promote
  # workflow's explicit-release path: canary state in SSM, canary alarms and
  # traffic, both release images, and the alerts topic.
  statement {
    sid    = "CanaryState"
    effect = "Allow"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:PutParameter",
    ]
    resources = [
      "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter/${var.project_name}/${each.key}/canary/*",
    ]
  }

  statement {
    sid    = "ReadCanaryHealth"
    effect = "Allow"
    actions = [
      "cloudwatch:DescribeAlarms",
      "cloudwatch:DescribeAlarmHistory",
      "cloudwatch:GetMetricStatistics",
    ]
    resources = ["*"]
  }

  statement {
    sid       = "ReadReleaseImages"
    effect    = "Allow"
    actions   = ["ecr:DescribeImages"]
    resources = [aws_ecr_repository.backend.arn, aws_ecr_repository.frontend.arn]
  }

  statement {
    sid       = "NotifyCanaryResult"
    effect    = "Allow"
    actions   = ["sns:Publish"]
    resources = ["arn:aws:sns:${var.aws_region}:${data.aws_caller_identity.current.account_id}:${var.project_name}-${each.key}-alerts"]
  }

  statement {
    sid    = "PublishBackendImage"
    effect = "Allow"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:CompleteLayerUpload",
      "ecr:DescribeImages",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:PutImage",
      "ecr:UploadLayerPart",
    ]
    resources = [aws_ecr_repository.backend.arn]
  }
}

resource "aws_iam_role_policy" "deployer" {
  for_each = {
    dev  = aws_iam_role.deployer_dev.id
    prod = aws_iam_role.deployer_prod.id
  }

  name   = "${var.project_name}-${each.key}-deploy"
  role   = each.value
  policy = data.aws_iam_policy_document.deployer[each.key].json
}

resource "aws_iam_role_policy_attachment" "terraform_dev_power_user" {
  role       = aws_iam_role.terraform_dev.name
  policy_arn = "arn:aws:iam::aws:policy/PowerUserAccess"
}

resource "aws_iam_role_policy_attachment" "terraform_prod_power_user" {
  role       = aws_iam_role.terraform_prod.name
  policy_arn = "arn:aws:iam::aws:policy/PowerUserAccess"
}

# PowerUserAccess excludes IAM, so each Terraform role gets the IAM actions its
# environment stack needs for the roles it owns (axoview-<env>-eks-cluster,
# -eks-nodes, -cloudwatch-observability, -app), and nothing else. Scoping to
# axoview-<env>-* rather than axoview-* keeps the dev role away from the prod
# roles and from the axoview-github-* roles that grant these permissions.
data "aws_iam_policy_document" "terraform_iam_management" {
  for_each = toset(["dev", "prod"])

  statement {
    sid    = "ManageEnvironmentRoles"
    effect = "Allow"
    actions = [
      "iam:AttachRolePolicy",
      "iam:CreateRole",
      "iam:DeleteRole",
      "iam:DeleteRolePolicy",
      "iam:DetachRolePolicy",
      "iam:GetRole",
      "iam:GetRolePolicy",
      "iam:ListAttachedRolePolicies",
      # Terraform lists a role's instance profiles before deleting the role,
      # so destroy fails with AccessDenied without it.
      "iam:ListInstanceProfilesForRole",
      "iam:ListRolePolicies",
      "iam:ListRoleTags",
      "iam:PassRole",
      "iam:PutRolePolicy",
      "iam:TagRole",
      "iam:UntagRole",
      "iam:UpdateAssumeRolePolicy",
      "iam:UpdateRole",
      "iam:UpdateRoleDescription",
    ]
    resources = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${var.project_name}-${each.key}-*"]
  }

  # EKS managed node groups put the node role in an instance profile named
  # eks-<uuid>. EKS removes it with the node group; this covers a profile left
  # behind, which Terraform must empty before it can delete the node role.
  statement {
    sid       = "ReleaseNodeRoleFromEksInstanceProfiles"
    effect    = "Allow"
    actions   = ["iam:RemoveRoleFromInstanceProfile"]
    resources = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:instance-profile/eks-*"]
  }

  statement {
    sid       = "CreateRequiredServiceLinkedRoles"
    effect    = "Allow"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["*"]
  }

  # Services check their service-linked role before using it, with the
  # caller's permissions: EKS CreateNodegroup fails with "Failed to validate
  # if SLR: AWSServiceRoleForAmazonEKSNodegroup already exists due to missing
  # permissions for 'iam:GetRole'" without this. Read-only; these roles live
  # under the reserved aws-service-role/ path, which only AWS services use.
  statement {
    sid    = "ReadServiceLinkedRoles"
    effect = "Allow"
    actions = [
      "iam:GetRole",
      "iam:ListAttachedRolePolicies",
      "iam:ListRolePolicies",
    ]
    resources = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/aws-service-role/*"]
  }
}

resource "aws_iam_role_policy" "terraform_dev_iam" {
  name   = "${var.project_name}-terraform-iam"
  role   = aws_iam_role.terraform_dev.id
  policy = data.aws_iam_policy_document.terraform_iam_management["dev"].json
}

resource "aws_iam_role_policy" "terraform_prod_iam" {
  name   = "${var.project_name}-terraform-iam"
  role   = aws_iam_role.terraform_prod.id
  policy = data.aws_iam_policy_document.terraform_iam_management["prod"].json
}

data "aws_iam_policy_document" "terraform_state_dev" {
  statement {
    sid    = "ListStateBucket"
    effect = "Allow"
    actions = [
      "s3:GetBucketLocation",
      "s3:ListBucket",
    ]
    resources = [aws_s3_bucket.terraform_state.arn]
  }

  statement {
    sid    = "ManageDevState"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
    ]
    resources = ["${aws_s3_bucket.terraform_state.arn}/envs/dev/*"]
  }
}

data "aws_iam_policy_document" "terraform_state_prod" {
  statement {
    sid    = "ListStateBucket"
    effect = "Allow"
    actions = [
      "s3:GetBucketLocation",
      "s3:ListBucket",
    ]
    resources = [aws_s3_bucket.terraform_state.arn]
  }

  # global/dns is part of the foundation now: built and destroyed by the EC2
  # runner role, with its state in the config bucket. The prod role only
  # reads its zone-ID contract from SSM.
  statement {
    sid    = "ManageProdState"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
    ]
    resources = ["${aws_s3_bucket.terraform_state.arn}/envs/prod/*"]
  }
}

resource "aws_iam_role_policy" "terraform_dev_state" {
  name   = "${var.project_name}-terraform-state"
  role   = aws_iam_role.terraform_dev.id
  policy = data.aws_iam_policy_document.terraform_state_dev.json
}

resource "aws_iam_role_policy" "terraform_prod_state" {
  name   = "${var.project_name}-terraform-state"
  role   = aws_iam_role.terraform_prod.id
  policy = data.aws_iam_policy_document.terraform_state_prod.json
}


data "aws_iam_policy_document" "runner_discovery" {
  statement {
    sid    = "ReadBootstrapAndDevDeploymentContracts"
    effect = "Allow"
    actions = [
      "ssm:GetParameter",
      "ssm:GetParameters",
      "ssm:GetParametersByPath",
    ]
    resources = [
      "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter/${var.project_name}/bootstrap/*",
      "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter/${var.project_name}/global/*",
      "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter/${var.project_name}/dev/deployment/*",
    ]
  }

  # The Google sign-in client: Apply infrastructure copies the GitHub secrets
  # into it, Destroy shared infrastructure deletes it only when asked
  # (.github/scripts/terraform/foundation.sh). This one secret only.
  statement {
    sid    = "ManageGoogleOAuthSecret"
    effect = "Allow"
    actions = [
      "secretsmanager:CreateSecret",
      "secretsmanager:DeleteSecret",
      "secretsmanager:DescribeSecret",
      "secretsmanager:GetSecretValue",
      "secretsmanager:PutSecretValue",
      "secretsmanager:RestoreSecret",
      "secretsmanager:TagResource",
    ]
    resources = ["arn:aws:secretsmanager:${var.aws_region}:${data.aws_caller_identity.current.account_id}:secret:${var.project_name}/google-oauth-*"]
  }

  # Lets Apply infrastructure confirm the roles named in the contract still
  # exist before skipping bootstrap. Read-only.
  statement {
    sid       = "VerifyGitHubRolesExist"
    effect    = "Allow"
    actions   = ["iam:GetRole"]
    resources = ["arn:aws:iam::${data.aws_caller_identity.current.account_id}:role/${var.project_name}-github-*"]
  }

  # Apply infrastructure skips a foundation layer (bootstrap, global DNS) only
  # when its marker matches; the global DNS fingerprint includes root_domain,
  # which an optional global.tfvars may set.
  dynamic "statement" {
    for_each = local.config_s3_path == null ? [] : [local.config_s3_path]
    content {
      sid     = "ReadFoundationMarkers"
      effect  = "Allow"
      actions = ["s3:GetObject"]
      resources = [
        "arn:aws:s3:::${statement.value}/bootstrap/complete.json",
        "arn:aws:s3:::${statement.value}/bootstrap/global-dns.complete.json",
        "arn:aws:s3:::${statement.value}/global.tfvars",
      ]
    }
  }

  # Without ListBucket, S3 answers a missing marker with 403 instead of 404,
  # and the workflow cannot tell "not bootstrapped" from "no access".
  dynamic "statement" {
    for_each = local.config_bucket == null ? [] : [local.config_bucket]
    content {
      sid       = "ListConfigBucket"
      effect    = "Allow"
      actions   = ["s3:ListBucket"]
      resources = ["arn:aws:s3:::${statement.value}"]
    }
  }
}

resource "aws_iam_policy" "runner_discovery" {
  name        = "${var.project_name}-runner-discovery"
  description = "Read-only SSM discovery policy for the self-hosted GitHub runner after bootstrap."
  policy      = data.aws_iam_policy_document.runner_discovery.json
}
