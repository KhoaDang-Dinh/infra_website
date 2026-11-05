#!/usr/bin/env bash
# Run `terraform plan` or `terraform apply` with the given arguments. On
# failure, publish Terraform's own error text as a GitHub error annotation
# (plus a hint for known causes), so the reason shows on the run page and not
# only in the log.
#
#   terraform-run.sh plan -out=tfplan
#   terraform-run.sh plan -destroy -out=destroy.tfplan
#   terraform-run.sh apply -auto-approve tfplan
set -uo pipefail

CMD="${1:?usage: terraform-run.sh plan|apply [args...]}"; shift
case "$CMD" in plan|apply) ;; *) echo "terraform-run.sh: unsupported command $CMD" >&2; exit 2 ;; esac

ERR_FILE="$(mktemp)"
terraform "$CMD" -input=false -no-color "$@" 2>"$ERR_FILE"
rc=$?
cat "$ERR_FILE" >&2
[ "$rc" -eq 0 ] && exit 0

# Terraform draws error blocks with box characters; keep only their text.
# Alternation, not a bracket expression: these are multibyte characters.
TEXT="$(sed -E 's/^(│|╷|╵) ?//' "$ERR_FILE" | grep -v '^[[:space:]]*$' | head -c 3000 || true)"
[ -n "$TEXT" ] || TEXT="terraform $CMD exited with $rc and printed no error text; see the step log."

HINT=""
if grep -qiE 'UnsupportedAvailabilityZone|availability zone.*(not supported|does not support)|local zone|-[a-z]{3}-[0-9][a-z]' <<<"$TEXT" && grep -qi 'eks\|subnet\|zone' <<<"$TEXT"; then
  HINT="A subnet or node group landed in a zone EKS does not support (a Local Zone or an excluded AZ). modules/network now selects Availability Zones that need no opt-in, so Local Zones are skipped; run Destroy dev infrastructure, then Apply again so the subnets are recreated in supported zones."
elif grep -qi 'BucketNotEmpty' <<<"$TEXT"; then
  HINT="A bucket still has objects or versions. The destroy workflows empty the frontend bucket, and the data bucket only with allow_data_destroy=true."
elif grep -q 'multiple Route ?53 Hosted Zones matched\|multiple Route 53 Hosted Zones matched' <<<"$TEXT"; then
  HINT="Several hosted zones share the domain name. The foundation step of Apply infrastructure (global DNS) adopts the zone the domain is delegated to, removes an empty duplicate Terraform created, and publishes the zone ID the environments use; set ROUTE53_ZONE_ID if public DNS cannot tell them apart."
elif grep -q 'ResourceInUse' <<<"$TEXT" && grep -qi 'target group' <<<"$TEXT"; then
  HINT="Terraform tried to delete a target group the ALB listener still uses. Re-run Apply infrastructure: its 'Pre-apply migrations' step moves the listener to the pod target group first, then this plan deletes the old group."
elif grep -q 'DuplicateProviderException' <<<"$TEXT"; then
  HINT="The user pool already has this identity provider, but this state does not. The step 'Adopt existing resources into state' imports a Google provider automatically when the axoview/google-oauth secret exists; re-run Apply infrastructure. For another provider, terraform import it (<pool id>:<provider name>) or delete it in the Cognito console."
elif grep -q 'ParameterAlreadyExists' <<<"$TEXT"; then
  HINT="An SSM parameter this stack manages already exists in AWS but not in its Terraform state (state moved or lost, or an earlier run failed after creating it). Global DNS imports /axoview/global/route53_zone_id automatically; for any other parameter, run terraform import for it, or delete it if nothing else uses it, then re-run."
elif grep -q 'route53_zone_id' <<<"$TEXT" && grep -qi 'ParameterNotFound\|couldn.t find\|not found' <<<"$TEXT"; then
  HINT="Global DNS has not published /axoview/global/route53_zone_id yet. The foundation step of Apply infrastructure builds it; check that step in this run (it needs ROOT_DOMAIN and the bootstrap policy on the EC2 role)."
elif grep -q 'no matching Route ?53 Hosted Zone\|no matching Route 53 Hosted Zone' <<<"$TEXT"; then
  HINT="The Route 53 hosted zone for root_domain does not exist yet. The foundation step of Apply infrastructure creates or adopts it; check that ROOT_DOMAIN is spelled exactly like the zone."
elif grep -q 'dev_allowed_ipv4_cidrs' <<<"$TEXT"; then
  HINT="DEV_ALLOWED_IPV4_CIDRS_JSON must be a JSON list of CIDRs, e.g. [\"203.0.113.10/32\"]."
elif grep -qi 'AccessDenied\|not authorized to perform' <<<"$TEXT"; then
  HINT="The role named above lacks that permission. Terraform role permissions live in envs/bootstrap/artifacts (terraform_iam_management for IAM): add the action there and merge to dev. The next Apply infrastructure run from dev re-applies bootstrap with the EC2 instance profile (it needs the bootstrap policy attached)."
fi

encode() { local s="$1"; s="${s//'%'/'%25'}"; s="${s//$'\r'/'%0D'}"; s="${s//$'\n'/'%0A'}"; printf '%s' "$s"; }
echo "::error title=Terraform $CMD failed::$(encode "$TEXT")"
[ -n "$HINT" ] && echo "::error title=Likely cause::$(encode "$HINT")"
exit "$rc"
