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

# newest_master_tag <repository>: the most recently pushed master-<40 hex> tag,
# or empty (also when ECR cannot be read: callers treat that as "none yet").
newest_master_tag() {
  { aws ecr describe-images --region "$AWS_REGION" --repository-name "$1" \
      --filter tagStatus=TAGGED --output json 2>/dev/null || echo '{}'; } \
    | jq -r '[.imageDetails[]? | select(.imageTags != null)
              | {at: .imagePushedAt, tag: (.imageTags[] | select(test("^master-[0-9a-f]{40}$")))}]
             | sort_by(.at) | last | .tag // empty'
}

# image_tag_exists <repository> <tag>
image_tag_exists() {
  aws ecr describe-images --region "$AWS_REGION" --repository-name "$1" \
    --image-ids imageTag="$2" >/dev/null 2>&1
}

# --- The canary Deployment ---------------------------------------------------
# Needs kubectl (configured) and APP_NS, REGISTRY, ECR_REPOSITORY,
# API_CANARY_TARGET_GROUP_ARN. Every lookup here is safe under
# `set -euo pipefail`: a missing object is an empty answer, never an exit.
CANARY_NAME="${CANARY_NAME:-axoview-api-canary}"

# canary_current_tag: the master-<sha> the canary Deployment runs, or empty.
canary_current_tag() {
  { kubectl -n "$APP_NS" get deployment "$CANARY_NAME" \
      -o jsonpath='{.spec.template.spec.containers[?(@.name=="api")].image}' 2>/dev/null || true; } \
    | sed -n 's/.*:\(master-[0-9a-f]\{40\}\)$/\1/p'
}

stable_api_exists() {
  kubectl -n "$APP_NS" get deployment axoview-api >/dev/null 2>&1
}

# canary_deploy <tag>: create or update the canary from the live stable
# Deployment with only the image changed, behind its own Service and
# TargetGroupBinding, and wait until the ALB sees it healthy. Not in Git and
# without Argo CD's tracking metadata, so Argo CD neither syncs nor prunes it.
# Returns 1 when the pod does not turn healthy in 10 minutes.
canary_deploy() {
  local tag="$1" live_tg
  # Service and binding first: the readiness gate is injected only into pods
  # whose Service a TargetGroupBinding already references.
  kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Service
metadata:
  name: $CANARY_NAME
  namespace: $APP_NS
  labels:
    app: $CANARY_NAME
    axoview.io/track: canary
spec:
  type: ClusterIP
  selector:
    app: $CANARY_NAME
  ports:
    - name: http
      port: 80
      targetPort: http
EOF
  live_tg="$(kubectl -n "$APP_NS" get targetgroupbinding "$CANARY_NAME" -o jsonpath='{.spec.targetGroupARN}' 2>/dev/null || true)"
  if [ -n "$live_tg" ] && [ "$live_tg" != "$API_CANARY_TARGET_GROUP_ARN" ]; then
    kubectl -n "$APP_NS" delete targetgroupbinding "$CANARY_NAME" --wait=true
  fi
  kubectl apply -f - >/dev/null <<EOF
apiVersion: elbv2.k8s.aws/v1beta1
kind: TargetGroupBinding
metadata:
  name: $CANARY_NAME
  namespace: $APP_NS
spec:
  serviceRef:
    name: $CANARY_NAME
    port: 80
  targetGroupARN: $API_CANARY_TARGET_GROUP_ARN
  targetType: ip
EOF

  kubectl -n "$APP_NS" get deployment axoview-api -o json \
    | jq --arg name "$CANARY_NAME" --arg image "$REGISTRY/$ECR_REPOSITORY:$tag" '{
        apiVersion: "apps/v1",
        kind: "Deployment",
        metadata: {
          name: $name,
          namespace: .metadata.namespace,
          labels: {app: $name, "axoview.io/track": "canary"}
        },
        spec: (.spec
          | .replicas = 1
          | .selector = {matchLabels: {app: $name}}
          | .template.metadata.labels = ((.template.metadata.labels // {}) + {app: $name, "axoview.io/track": "canary"})
          | .template.metadata.annotations = ((.template.metadata.annotations // {}) | del(."kubectl.kubernetes.io/restartedAt"))
          | .template.spec.containers |= map(if .name == "api" then .image = $image else . end)
          | del(.template.spec.topologySpreadConstraints))
      }' \
    | kubectl apply -f - >/dev/null
  echo "Canary $CANARY_NAME: $ECR_REPOSITORY:$tag, bound to $(cut -d/ -f2 <<<"$API_CANARY_TARGET_GROUP_ARN"); waiting until it is healthy in the ALB."
  kubectl -n "$APP_NS" rollout status "deployment/$CANARY_NAME" --timeout=10m
}
