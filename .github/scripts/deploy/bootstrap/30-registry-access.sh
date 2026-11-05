# shellcheck shell=bash
# A stage of .github/scripts/deploy/argocd-bootstrap.sh, which sources it with its
# inputs, helpers and `set -euo pipefail`; not runnable on its own.

# --- 3. Registry access: ECR token minted in the cluster ------------------------
# Repository Secret for the bundle. Created once with an empty password; the
# CronJob below fills it. Re-runs leave the current token alone.
if ! kubectl -n "$ARGOCD_NS" get secret "$REPO_SECRET" >/dev/null 2>&1; then
  kubectl -n "$ARGOCD_NS" create secret generic "$REPO_SECRET" \
    --from-literal=type=oci --from-literal=url="$BUNDLE_URL" \
    --from-literal=username=AWS --from-literal=password= \
    --dry-run=client -o yaml \
    | kubectl label --local -f - argocd.argoproj.io/secret-type=repository -o yaml \
    | kubectl apply -f - >/dev/null
else
  kubectl -n "$ARGOCD_NS" patch secret "$REPO_SECRET" --type merge \
    -p "{\"stringData\":{\"type\":\"oci\",\"url\":\"$BUNDLE_URL\",\"username\":\"AWS\"}}" >/dev/null
fi

kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: argocd-ecr-token
  namespace: $ARGOCD_NS
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: argocd-ecr-token
  namespace: $ARGOCD_NS
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    resourceNames: ["$REPO_SECRET"]
    verbs: ["get", "patch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: argocd-ecr-token
  namespace: $ARGOCD_NS
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: argocd-ecr-token
subjects:
  - kind: ServiceAccount
    name: argocd-ecr-token
    namespace: $ARGOCD_NS
---
# ECR tokens last 12 hours; refreshed every 6. The aws-cli container mints the
# token (Pod Identity, read-only on $ECR_DEPLOY_REPOSITORY) and writes a patch;
# the curl container applies it with the service account's narrow RBAC.
apiVersion: batch/v1
kind: CronJob
metadata:
  name: argocd-ecr-token
  namespace: $ARGOCD_NS
spec:
  schedule: "17 */6 * * *"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 1
  failedJobsHistoryLimit: 2
  jobTemplate:
    spec:
      backoffLimit: 2
      activeDeadlineSeconds: 300
      template:
        spec:
          serviceAccountName: argocd-ecr-token
          restartPolicy: Never
          securityContext:
            runAsNonRoot: true
            runAsUser: 1000
            runAsGroup: 1000
            seccompProfile:
              type: RuntimeDefault
          initContainers:
            - name: mint
              image: $AWS_CLI_IMAGE
              command: ["/bin/bash", "-ec"]
              args:
                - |
                  token="\$(aws ecr get-login-password --region $AWS_REGION)"
                  printf '{"stringData":{"password":"%s"}}' "\$token" > /work/patch.json
              env:
                - name: HOME
                  value: /tmp
              volumeMounts:
                - { name: work, mountPath: /work }
                - { name: tmp, mountPath: /tmp }
              resources:
                requests: { cpu: 20m, memory: 64Mi }
                limits: { memory: 256Mi }
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities: { drop: ["ALL"] }
          containers:
            - name: store
              image: $CURL_IMAGE
              command: ["/bin/sh", "-ec"]
              args:
                - |
                  sa=/var/run/secrets/kubernetes.io/serviceaccount
                  curl --fail --silent --show-error --cacert "\$sa/ca.crt" \\
                    -H "Authorization: Bearer \$(cat "\$sa/token")" \\
                    -H "Content-Type: application/merge-patch+json" \\
                    -X PATCH --data @/work/patch.json \\
                    "https://kubernetes.default.svc/api/v1/namespaces/$ARGOCD_NS/secrets/$REPO_SECRET" >/dev/null
                  echo "ECR token for Argo CD refreshed."
              volumeMounts:
                - { name: work, mountPath: /work, readOnly: true }
              resources:
                requests: { cpu: 10m, memory: 16Mi }
                limits: { memory: 64Mi }
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities: { drop: ["ALL"] }
          volumes:
            - { name: work, emptyDir: { medium: Memory } }
            - { name: tmp, emptyDir: {} }
EOF

# Fill the token now rather than waiting for the schedule.
job="argocd-ecr-token-$(date +%s)"
kubectl -n "$ARGOCD_NS" create job "$job" --from=cronjob/argocd-ecr-token >/dev/null
if ! kubectl -n "$ARGOCD_NS" wait --for=condition=complete "job/$job" --timeout=180s >/dev/null; then
  echo "::error::Could not mint the ECR token for Argo CD (job $job)."
  kubectl -n "$ARGOCD_NS" logs "job/$job" --all-containers --tail=30 || true
  echo "::error::Check the Pod Identity association argocd/argocd-ecr-token (role axoview-${ENV_NAME}-argocd-ecr in modules/gitops/gitops.tf)."
  exit 1
fi
kubectl -n "$ARGOCD_NS" delete job "$job" --wait=false >/dev/null
echo "Argo CD can pull $BUNDLE_URL (token refreshed every 6 hours)."
