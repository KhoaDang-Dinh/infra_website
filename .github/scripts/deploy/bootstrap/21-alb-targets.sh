# shellcheck shell=bash
# A stage of .github/scripts/deploy/argocd-bootstrap.sh, which sources it with its
# inputs, helpers and `set -euo pipefail`; not runnable on its own.

# --- 2b. ALB targets: AWS Load Balancer Controller + TargetGroupBinding -------
# The ALB (Terraform, modules/edge/edge.tf) sends each request to the API pod with the fewest
# requests in flight; this keeps the pod IPs registered in its target group.
# Only TargetGroupBinding is used: no IngressClass, no Service webhook, no
# backend security group, and IAM allows only (de)registering targets.
cat > "$tmp/lb-controller-cluster.yaml" <<EOF
clusterName: $EKS_CLUSTER_NAME
region: $AWS_REGION
vpcId: $VPC_ID
EOF
HELM_ENSURE_REPO="$EKS_HELM_REPO" HELM_ENSURE_NS=kube-system \
  helm_ensure aws-load-balancer-controller aws-load-balancer-controller "$LB_CONTROLLER_CHART_VERSION" \
  "$ROOT/deploy/k8s/argocd/lb-controller-values.yaml" "$tmp/lb-controller-cluster.yaml"

# Created here, not in Git: the target group ARN changes on every rebuild. The
# ARN of an existing binding cannot change, so a different one is recreated.
LIVE_TG="$(kubectl -n "$APP_NS" get targetgroupbinding axoview-api -o jsonpath='{.spec.targetGroupARN}' 2>/dev/null || true)"
TGB_NEW=false
if [ -z "$LIVE_TG" ]; then
  TGB_NEW=true
elif [ "$LIVE_TG" != "$API_TARGET_GROUP_ARN" ]; then
  kubectl -n "$APP_NS" delete targetgroupbinding axoview-api --wait=true
  TGB_NEW=true
fi
kubectl apply -f - >/dev/null <<EOF
apiVersion: elbv2.k8s.aws/v1beta1
kind: TargetGroupBinding
metadata:
  name: axoview-api
  namespace: $APP_NS
spec:
  serviceRef:
    name: axoview-api
    port: 80
  targetGroupARN: $API_TARGET_GROUP_ARN
  targetType: ip
EOF
echo "TargetGroupBinding axoview-api -> ${API_TARGET_GROUP_ARN##*/} (API pods as ALB targets)."


# alb_target_diagnostics <deployment> <target group ARN>: what blocks the
# Deployment's pods (label app=<deployment>, binding <deployment>) from turning
# healthy in the ALB target group.
alb_target_diagnostics() {
  local app="${1:-axoview-api}" tg="${2:-$API_TARGET_GROUP_ARN}" pods ips
  pods="$(kubectl -n "$APP_NS" get pods -l "app=$app" -o json 2>/dev/null || echo '{"items":[]}')"
  jq -r '.items[] | "\(.metadata.name) ip=\(.status.podIP // "-") node=\(.spec.nodeName // "-") phase=\(.status.phase) gate=\([.spec.readinessGates[]?.conditionType] | join(",") | if . == "" then "none" else . end) \([.status.conditions[]? | "\(.type)=\(.status)\(if .reason then "(\(.reason))" else "" end)"] | join(" ")) \([.status.containerStatuses[]? | .state.waiting.reason // empty] | join(","))"' <<<"$pods" \
    | annotate "Pods of $app"
  kubectl -n "$APP_NS" get events --field-selector type=Warning --sort-by=.lastTimestamp 2>&1 | tail -12 | annotate "Warning events in $APP_NS"
  kubectl -n "$APP_NS" get targetgroupbinding "$app" -o json 2>&1 | jq -c '{status, conditions: .status.conditions}' 2>&1 | annotate "TargetGroupBinding $app"
  aws elbv2 describe-target-health --region "$AWS_REGION" --target-group-arn "$tg" \
    --query 'TargetHealthDescriptions[].[Target.Id, Target.Port, TargetHealth.State, TargetHealth.Reason, TargetHealth.Description]' \
    --output text 2>&1 | annotate "ALB target health (${tg##*/})"
  ips="$(jq -r '[.items[].status.podIP // empty] | join(",")' <<<"$pods")"
  if [ -n "$ips" ]; then
    aws ec2 describe-network-interfaces --region "$AWS_REGION" --filters "Name=addresses.private-ip-address,Values=$ips" \
      --query 'NetworkInterfaces[].[NetworkInterfaceId, join(`,`, Groups[].GroupId)]' --output text 2>&1 \
      | annotate "Security groups on the network interfaces of $app"
  fi
  kubectl -n kube-system logs -l app.kubernetes.io/name=aws-load-balancer-controller --prefix --tail=300 2>&1 \
    | grep -iE 'error|denied|fail|unauthori' | tail -8 | cut -c1-400 | annotate "AWS Load Balancer Controller errors"
  { kubectl get nodes -o wide 2>&1; kubectl describe nodes 2>/dev/null | grep -E '^Name:|^  (cpu|memory|pods) ' ; } | annotate "Nodes"
}

# The binding makes the ALB send traffic only to pods it registers, and an API
# pod is Ready only once healthy there (readiness gate). Pods created before the
# binding have no gate: restart once so every API pod has it. A rerun after a
# failed wait restarts again only when the last restart has finished. Then
# wait: the rollout completes only when the new pods are healthy in the target
# group, so traffic is flowing when this ends.
ALB_ROLLOUT_FAILED=false
if kubectl -n "$APP_NS" get deployment axoview-api >/dev/null 2>&1; then
  GATELESS="$(kubectl -n "$APP_NS" get pods -l app=axoview-api -o json \
    | jq '[.items[] | select(.metadata.deletionTimestamp == null) | select([.spec.readinessGates[]?.conditionType] | index("target-health.elbv2.k8s.aws/axoview-api") | not)] | length')"
  ROLLED_OUT="$(kubectl -n "$APP_NS" get deployment axoview-api -o json \
    | jq -r 'if (.status.observedGeneration == .metadata.generation) and ((.status.updatedReplicas // 0) == (.spec.replicas // 0)) then "yes" else "no" end')"
  if [ "$TGB_NEW" = true ] || { [ "$GATELESS" -gt 0 ] && [ "$ROLLED_OUT" = yes ]; }; then
    echo "Restarting the API so its pods carry the ALB readiness gate ($GATELESS without it)."
    kubectl -n "$APP_NS" rollout restart deployment/axoview-api
  fi
  if ! kubectl -n "$APP_NS" rollout status deployment/axoview-api --timeout=10m; then
    echo "::error::API pods did not become healthy in the ALB target group ${API_TARGET_GROUP_ARN##*/} within 10 minutes. The warnings below say why; the rest of this setup still runs."
    alb_target_diagnostics
    ALB_ROLLOUT_FAILED=true
  fi
fi
