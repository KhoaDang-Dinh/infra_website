#!/usr/bin/env bash
# Shared helpers for the follow-latest API canary (docs/breaking-changes.md),
# sourced by argocd-bootstrap.sh and prod-canary.sh. Needs aws, jq and
# AWS_REGION; canary state lives in SSM under /axoview/<env>/canary/.

# canary_param <env> <name>: the stored value, or "-" when unset or unreadable.
canary_param() {
  aws ssm get-parameter --region "$AWS_REGION" --name "/axoview/$1/canary/$2" \
    --query Parameter.Value --output text 2>/dev/null || echo "-"
}

# canary_param_changed <env> <name>: when the value last changed (epoch seconds), or 0.
canary_param_changed() {
  local raw
  raw="$(aws ssm get-parameter --region "$AWS_REGION" --name "/axoview/$1/canary/$2" \
    --query Parameter.LastModifiedDate --output text 2>/dev/null || true)"
  case "$raw" in
    ''|None) echo 0 ;;
    *[!0-9.]*) date -d "$raw" +%s 2>/dev/null || echo 0 ;;
    *) printf '%.0f\n' "$raw" ;;
  esac
}

# canary_param_set <env> <name> <value>: write only when it differs, so the
# change time (which starts a bake) moves only on a real change.
canary_param_set() {
  [ "$(canary_param "$1" "$2")" = "$3" ] && return 0
  aws ssm put-parameter --region "$AWS_REGION" --name "/axoview/$1/canary/$2" \
    --value "$3" --type String --overwrite >/dev/null
}

# newest_master_tag <repository>: the most recently pushed master-<40 hex> tag, or empty.
newest_master_tag() {
  aws ecr describe-images --region "$AWS_REGION" --repository-name "$1" \
    --filter tagStatus=TAGGED --output json 2>/dev/null \
    | jq -r '[.imageDetails[]? | select(.imageTags != null)
              | {at: .imagePushedAt, tag: (.imageTags[] | select(test("^master-[0-9a-f]{40}$")))}]
             | sort_by(.at) | last | .tag // empty'
}

# image_tag_exists <repository> <tag>
image_tag_exists() {
  aws ecr describe-images --region "$AWS_REGION" --repository-name "$1" \
    --image-ids imageTag="$2" >/dev/null 2>&1
}
