#!/usr/bin/env bash
# Before destroying an environment, look for AWS resources that something
# inside the EKS cluster created (AWS Load Balancer Controller, in-tree cloud
# provider, EBS CSI driver). Terraform does not know about them, so `terraform
# destroy` would delete the cluster and then fail on the VPC: their ENIs and
# security groups keep the subnets and VPC in use.
#
#   check-cluster-leftovers.sh <cluster-name> <vpc-id>
#
# Blocks on load balancers and controller-made security groups (they break the
# destroy). Only warns on dynamically provisioned EBS volumes: they do not
# block it, but may hold data and keep costing money after the cluster is gone.
#
# Nothing in deploy/k8s creates these (check-k8s-manifests.sh enforces that),
# so this only fires if someone applied such objects by hand.
set -euo pipefail

CLUSTER="${1:-}"
VPC_ID="${2:-}"
if [ -z "$CLUSTER" ] || [ -z "$VPC_ID" ]; then
  echo "No EKS cluster or VPC in the state; nothing to check."
  exit 0
fi

problems=0

# Load balancers (ALB/NLB) in this VPC tagged by the AWS Load Balancer Controller
# or the Kubernetes cloud provider.
mapfile -t LB_ARNS < <(aws elbv2 describe-load-balancers --output json \
  | jq -r --arg v "$VPC_ID" '.LoadBalancers[] | select(.VpcId == $v) | .LoadBalancerArn')
for ((i = 0; i < ${#LB_ARNS[@]}; i += 20)); do
  while read -r arn; do
    [ -n "$arn" ] || continue
    echo "::error::Load balancer created from inside the cluster: $arn"
    problems=$((problems + 1))
  done < <(aws elbv2 describe-tags --resource-arns "${LB_ARNS[@]:i:20}" --output json \
    | jq -r --arg c "kubernetes.io/cluster/$CLUSTER" '
        .TagDescriptions[]
        | select([.Tags[].Key] | any(. == "elbv2.k8s.aws/cluster" or . == $c
                                     or . == "service.k8s.aws/stack" or . == "ingress.k8s.aws/stack"))
        | .ResourceArn')
done

# Classic load balancers from a type: LoadBalancer Service without the controller.
mapfile -t CLB_NAMES < <(aws elb describe-load-balancers --output json \
  | jq -r --arg v "$VPC_ID" '.LoadBalancerDescriptions[] | select(.VPCId == $v) | .LoadBalancerName')
for ((i = 0; i < ${#CLB_NAMES[@]}; i += 20)); do
  while read -r name; do
    [ -n "$name" ] || continue
    echo "::error::Classic load balancer created from inside the cluster: $name"
    problems=$((problems + 1))
  done < <(aws elb describe-tags --load-balancer-names "${CLB_NAMES[@]:i:20}" --output json \
    | jq -r --arg c "kubernetes.io/cluster/$CLUSTER" \
        '.TagDescriptions[] | select([.Tags[].Key] | index($c)) | .LoadBalancerName')
done

# Security groups the AWS Load Balancer Controller made for its load balancers.
# (The EKS cluster security group also carries kubernetes.io/cluster/<name>,
# but EKS deletes it with the cluster, so only the controller tag counts.)
while read -r sg; do
  [ -n "$sg" ] || continue
  echo "::error::Security group created by the AWS Load Balancer Controller: $sg"
  problems=$((problems + 1))
done < <(aws ec2 describe-security-groups --output json \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag-key,Values=elbv2.k8s.aws/cluster" \
  | jq -r '.SecurityGroups[].GroupId')

# Volumes provisioned for PersistentVolumeClaims of this cluster.
while read -r vol; do
  [ -n "$vol" ] || continue
  echo "::warning::EBS volume provisioned from inside the cluster will be left behind: $vol (back it up or delete it after the destroy)."
done < <(aws ec2 describe-volumes --output json \
  --filters "Name=tag-key,Values=kubernetes.io/created-for/pvc/name" \
  | jq -r --arg c "kubernetes.io/cluster/$CLUSTER" --arg n "$CLUSTER" '
      .Volumes[] | select([.Tags[]? | select(.Key == $c or (.Key == "KubernetesCluster" and .Value == $n))] | length > 0)
      | "\(.VolumeId) (\(.State))"')

if [ "$problems" -gt 0 ]; then
  echo "::error::$problems AWS resource(s) above were created by Kubernetes, not Terraform, and would make the VPC deletion fail."
  echo "::error::Delete the Kubernetes objects that own them (kubectl get ingress,svc -A; look for type LoadBalancer), wait until the load balancers are gone, then re-run."
  exit 1
fi
echo "No load balancers or security groups created from inside cluster $CLUSTER in $VPC_ID."
