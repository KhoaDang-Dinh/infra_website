#!/usr/bin/env bash
# Adopt AWS resources that already exist but are missing from this stack's
# Terraform state, so the plan updates them instead of failing to create them.
# Run from an environment stack directory (envs/dev, envs/prod) after
# `terraform init` and before `terraform plan`, with the same variables.
#
#   Google identity provider (modules/environment/google_sign_in.tf):
#   a provider named Google added to the user pool outside Terraform (by hand in
#   the Cognito console, or by an apply whose state was lost) makes
#   CreateIdentityProvider fail with "DuplicateProviderException: Google already
#   exists". It is imported when the pool is in state, the provider is not, the
#   provider exists in AWS, and the shared secret axoview/google-oauth exists
#   (so the configuration declares it). The plan then sets it to the managed
#   client, scopes and attribute mapping.
#
# Idempotent: once a resource is in state this does nothing.
set -euo pipefail

: "${AWS_REGION:?AWS_REGION is required}"
POOL_ADDR='module.environment.aws_cognito_user_pool.this'
GOOGLE_ADDR='module.environment.aws_cognito_identity_provider.google[0]'
GOOGLE_SECRET='axoview/google-oauth'

STATE="$(terraform state list 2>/dev/null || true)"
if ! grep -qxF "$POOL_ADDR" <<<"$STATE"; then
  echo "No user pool in state yet (new environment); nothing to adopt."
  exit 0
fi
if grep -qxF "$GOOGLE_ADDR" <<<"$STATE"; then
  echo "Google identity provider is already managed by Terraform."
  exit 0
fi

POOL_ID="$(terraform show -json | jq -r --arg a "$POOL_ADDR" \
  '[.values.root_module.child_modules[]?.resources[]? | select(.address == $a) | .values.id][0] // empty')"
if [ -z "$POOL_ID" ]; then
  echo "::error::Could not read the user pool ID of $POOL_ADDR from the state."
  exit 1
fi

if ! out="$(aws cognito-idp describe-identity-provider --region "$AWS_REGION" \
    --user-pool-id "$POOL_ID" --provider-name Google 2>&1)"; then
  if grep -q ResourceNotFoundException <<<"$out"; then
    echo "User pool $POOL_ID has no Google identity provider; nothing to adopt."
    exit 0
  fi
  echo "::error::Cannot check the Google identity provider of $POOL_ID: $(tr '\n' ' ' <<<"$out")"
  exit 1
fi

if ! aws secretsmanager describe-secret --region "$AWS_REGION" --secret-id "$GOOGLE_SECRET" >/dev/null 2>&1; then
  echo "::warning::User pool $POOL_ID has a Google identity provider created outside Terraform, but the secret $GOOGLE_SECRET does not exist, so Terraform does not manage Google sign-in. Set GOOGLE_OAUTH_CLIENT_ID and GOOGLE_OAUTH_CLIENT_SECRET and apply again to adopt it, or delete the provider in the Cognito console."
  exit 0
fi

echo "Adopting the existing Google identity provider of $POOL_ID into Terraform state."
# TF_CLI_ARGS_plan holds -var-file=<tfvars> when one is configured
# (terraform-config action); import needs the same variables as plan.
# shellcheck disable=SC2086
terraform import -input=false -no-color ${TF_CLI_ARGS_plan:-} "$GOOGLE_ADDR" "$POOL_ID:Google"
echo "::notice title=Adopted Google identity provider::$POOL_ID:Google was created outside Terraform and is now in state; this apply updates it to the managed configuration."
