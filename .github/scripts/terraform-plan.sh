#!/usr/bin/env bash
# Run `terraform plan` with the given arguments. On failure, publish
# Terraform's own error text as a GitHub error annotation (plus a hint for
# known causes), so the reason shows on the run page and not only in the log.
#
#   terraform-plan.sh -out=tfplan
#   terraform-plan.sh -destroy -out=destroy.tfplan
set -uo pipefail

ERR_FILE="$(mktemp)"
terraform plan -input=false -no-color "$@" 2>"$ERR_FILE"
rc=$?
cat "$ERR_FILE" >&2
[ "$rc" -eq 0 ] && exit 0

# Terraform draws error blocks with box characters; keep only their text.
# Alternation, not a bracket expression: these are multibyte characters.
TEXT="$(sed -E 's/^(│|╷|╵) ?//' "$ERR_FILE" | grep -v '^[[:space:]]*$' | head -c 3000 || true)"
[ -n "$TEXT" ] || TEXT="terraform plan exited with $rc and printed no error text; see the step log."

HINT=""
if grep -q 'multiple Route ?53 Hosted Zones matched\|multiple Route 53 Hosted Zones matched' <<<"$TEXT"; then
  HINT="Several hosted zones share the domain name. Run Apply infrastructure target=global from main: it adopts the zone the domain is delegated to, removes an empty duplicate Terraform created, and publishes the zone ID that the environments use."
elif grep -q 'route53_zone_id' <<<"$TEXT" && grep -qi 'ParameterNotFound\|couldn.t find\|not found' <<<"$TEXT"; then
  HINT="global/dns has not published /axoview/global/route53_zone_id yet. Run Apply infrastructure target=global from main first."
elif grep -q 'no matching Route ?53 Hosted Zone\|no matching Route 53 Hosted Zone' <<<"$TEXT"; then
  HINT="The Route 53 hosted zone for root_domain does not exist yet. Run Apply infrastructure target=global from main first, and check that ROOT_DOMAIN is spelled exactly like the zone."
elif grep -q 'dev_allowed_ipv4_cidrs' <<<"$TEXT"; then
  HINT="DEV_ALLOWED_IPV4_CIDRS_JSON must be a JSON list of CIDRs, e.g. [\"203.0.113.10/32\"]."
elif grep -qi 'AccessDenied\|not authorized to perform' <<<"$TEXT"; then
  HINT="The Terraform role lacks a permission named above. Bootstrap code changes are applied from dev; check that the last Apply from dev re-applied bootstrap."
fi

encode() { local s="$1"; s="${s//'%'/'%25'}"; s="${s//$'\r'/'%0D'}"; s="${s//$'\n'/'%0A'}"; printf '%s' "$s"; }
echo "::error title=Terraform plan failed::$(encode "$TEXT")"
[ -n "$HINT" ] && echo "::error title=Likely cause::$(encode "$HINT")"
exit "$rc"
