#!/usr/bin/env bash
# Make an environment's cluster deploy itself. Runs as the last job of Apply
# infrastructure (dev or prod), with the deployer role's cluster access, and is
# safe to repeat: each part changes only what differs. No keys are involved.
#
#   1. axoview namespace and two ConfigMaps built from the Terraform SSM outputs
#      the job loaded: axoview-runtime-config (API) and axoview-frontend-config
#      (frontend publish Job). Not in the deploy bundle: Cognito IDs and bucket
#      names change whenever the environment is rebuilt. The API pods restart
#      when their config changes.
#   2. Argo CD (Helm chart pinned below, values in deploy/k8s/argocd/values.yaml).
#   3. Registry access for Argo CD: a CronJob that mints a 12-hour ECR token
#      through EKS Pod Identity (role <project>-<env>-argocd-ecr) every 6 hours
#      and writes it into Argo CD's repository Secret. Nothing long-lived is
#      stored; the token only reads the axoview-deploy repository.
#   4. dev only: Argo CD Image Updater (ECR read through Pod Identity). It
#      watches ECR for new Axoview release images (dev-<sha> / master-<sha>) and
#      sets them on the dev Application itself (write-back method `argocd`), so
#      it needs no Git access. Prod never updates itself.
#   5. Cluster observability (Prometheus, Grafana, Loki and Alloy, installed by
#      Argo CD in both environments; private Grafana, ephemeral demo retention).
#   6. The axoview Application: OCI bundle <registry>/<deploy repo>, tag <env>,
#      path overlays/<env> (published by publish-deploy-bundle.sh). Prod's is
#      created once overlays/prod is pinned, so it never deploys placeholders.
#
# Destroy safety: Argo CD, Image Updater, the CronJob and the Application live
# only inside the cluster and are not in Terraform state. The Application has no
# resources-finalizer, so nothing waits on the Argo CD controller while the
# cluster is deleted, and check-k8s-manifests.sh keeps AWS-creating objects out
# of what it syncs.
#
# Needs kubectl (configured), helm, jq, aws, python3 and these variables:
#   ENV_NAME, AWS_REGION, ECR_REPOSITORY, ECR_FRONTEND_REPOSITORY,
#   ECR_DEPLOY_REPOSITORY, PUBLIC_BASE_URL, DATA_BUCKET, DYNAMODB_TABLE,
#   COGNITO_USER_POOL_ID, COGNITO_CLIENT_ID, COGNITO_ISSUER, FRONTEND_BUCKET,
#   CLOUDFRONT_DISTRIBUTION_ID
set -euo pipefail

ARGOCD_CHART_VERSION="10.10.5"          # Argo CD v3.5.5
IMAGE_UPDATER_CHART_VERSION="1.3.2"     # Argo CD Image Updater v1.3.1
AWS_CLI_IMAGE="public.ecr.aws/aws-cli/aws-cli:2.38.0"
CURL_IMAGE="curlimages/curl:8.23.0"
HELM_REPO=https://argoproj.github.io/argo-helm
ARGOCD_NS=argocd
APP_NS=axoview
REPO_SECRET=axoview-deploy-repo
ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"

required=(ENV_NAME AWS_REGION ECR_REPOSITORY ECR_FRONTEND_REPOSITORY ECR_DEPLOY_REPOSITORY
          PUBLIC_BASE_URL DATA_BUCKET DYNAMODB_TABLE COGNITO_USER_POOL_ID COGNITO_CLIENT_ID
          COGNITO_ISSUER FRONTEND_BUCKET CLOUDFRONT_DISTRIBUTION_ID)
for name in "${required[@]}"; do
  [ -n "${!name:-}" ] || { echo "::error::argocd-bootstrap.sh: $name is not set."; exit 1; }
done
case "$ENV_NAME" in dev|prod) ;; *) echo "::error::Unknown environment '$ENV_NAME'."; exit 1 ;; esac

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
REGISTRY="$ACCOUNT_ID.dkr.ecr.$AWS_REGION.amazonaws.com"
BUNDLE_URL="oci://$REGISTRY/$ECR_DEPLOY_REPOSITORY"
OVERLAY="overlays/$ENV_NAME"
python3 -c 'import yaml' 2>/dev/null || python3 -m pip install --quiet --user pyyaml

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# apply_configmap_if_changed <name> <desired-json>: applies a ConfigMap only when
# its data differs. Returns 0 when it changed something.
apply_configmap_if_changed() {
  local live
  live="$(kubectl -n "$APP_NS" get configmap "$1" -o json 2>/dev/null | jq -S '.data' || echo null)"
  if [ "$(jq -S '.data' <<<"$2")" = "$live" ]; then
    echo "ConfigMap $1 unchanged."
    return 1
  fi
  kubectl apply -f - <<<"$2" >/dev/null
  echo "ConfigMap $1 updated from SSM."
}

# helm_ensure <release> <chart> <version> <values-file>...: install or upgrade
# only when the chart version or the merged values differ from what is deployed.
helm_ensure() {
  local release="$1" chart="$2" version="$3"; shift 3
  local want live_release live_chart live_status live_values args=()
  want="$(python3 - "$@" <<'PY'
import json, sys, yaml
def merge(a, b):
    for k, v in b.items():
        a[k] = merge(a.get(k, {}), v) if isinstance(v, dict) and isinstance(a.get(k), dict) else v
    return a
out = {}
for f in sys.argv[1:]:
    out = merge(out, yaml.safe_load(open(f)) or {})
print(json.dumps(out))
PY
)"
  want="$(jq -S . <<<"$want")"
  live_release="$(helm list -n "$ARGOCD_NS" --filter "^$release\$" -o json 2>/dev/null | jq -c '.[0] // empty' || true)"
  [ -n "$live_release" ] || live_release='{}'
  live_chart="$(jq -r '.chart // empty' <<<"$live_release")"
  live_status="$(jq -r '.status // empty' <<<"$live_release")"
  live_values="$(helm get values "$release" -n "$ARGOCD_NS" -o json 2>/dev/null | jq -S . || echo null)"

  if [ "$live_chart" = "$chart-$version" ] && [ "$live_status" = deployed ] && [ "$live_values" = "$want" ]; then
    echo "$release: $chart $version already installed with the current values."
    return 0
  fi
  case "$live_status" in
    ""|deployed|failed) ;;
    *) echo "::error::Helm release $release is '$live_status' (an earlier install was interrupted). Run 'helm rollback $release -n $ARGOCD_NS' or uninstall it, then re-run."; exit 1 ;;
  esac
  for f in "$@"; do args+=(--values "$f"); done
  echo "$release: installing $chart $version (was: ${live_chart:-not installed}, ${live_status:-n/a})."
  helm upgrade --install "$release" "$chart" --repo "$HELM_REPO" --version "$version" \
    --namespace "$ARGOCD_NS" --create-namespace "${args[@]}" --wait --timeout 10m
}

# --- 1. Namespace and config from SSM ---------------------------------------
kubectl create namespace "$APP_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

RUNTIME_CHANGED=false
if apply_configmap_if_changed axoview-runtime-config "$(kubectl -n "$APP_NS" create configmap axoview-runtime-config \
    --from-literal=PUBLIC_BASE_URL="$PUBLIC_BASE_URL" \
    --from-literal=AXOVIEW_DATA_BUCKET="$DATA_BUCKET" \
    --from-literal=AXOVIEW_DYNAMODB_TABLE="$DYNAMODB_TABLE" \
    --from-literal=COGNITO_USER_POOL_ID="$COGNITO_USER_POOL_ID" \
    --from-literal=COGNITO_CLIENT_ID="$COGNITO_CLIENT_ID" \
    --from-literal=COGNITO_ISSUER="$COGNITO_ISSUER" \
    --dry-run=client -o json)"; then
  RUNTIME_CHANGED=true
fi
apply_configmap_if_changed axoview-frontend-config "$(kubectl -n "$APP_NS" create configmap axoview-frontend-config \
    --from-literal=AWS_REGION="$AWS_REGION" \
    --from-literal=AWS_DEFAULT_REGION="$AWS_REGION" \
    --from-literal=FRONTEND_BUCKET="$FRONTEND_BUCKET" \
    --from-literal=CLOUDFRONT_DISTRIBUTION_ID="$CLOUDFRONT_DISTRIBUTION_ID" \
    --dry-run=client -o json)" || true

# --- 2. Argo CD -----------------------------------------------------------------
helm_ensure argocd argo-cd "$ARGOCD_CHART_VERSION" "$ROOT/deploy/k8s/argocd/values.yaml"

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
  echo "::error::Check the Pod Identity association argocd/argocd-ecr-token (role axoview-${ENV_NAME}-argocd-ecr in modules/environment/gitops.tf)."
  exit 1
fi
kubectl -n "$ARGOCD_NS" delete job "$job" --wait=false >/dev/null
echo "Argo CD can pull $BUNDLE_URL (token refreshed every 6 hours)."

# --- 4. Image Updater (dev only) ----------------------------------------------
if [ "$ENV_NAME" = dev ]; then
  # Registry entry and ECR login script: the CLI in the Image Updater image gets
  # credentials from Pod Identity; ECR tokens last 12h, refreshed every 10h.
  cat > "$tmp/image-updater-ecr.yaml" <<EOF
config:
  registries:
    - name: ECR
      api_url: https://$REGISTRY
      prefix: $REGISTRY
      ping: yes
      insecure: no
      credentials: ext:/scripts/ecr-login.sh
      credsexpire: 10h
authScripts:
  scripts:
    ecr-login.sh: |
      #!/bin/sh
      aws ecr get-authorization-token --region $AWS_REGION --output text \\
        --query 'authorizationData[0].authorizationToken' | base64 -d
      echo
EOF
  helm_ensure argocd-image-updater argocd-image-updater "$IMAGE_UPDATER_CHART_VERSION" \
    "$ROOT/deploy/k8s/argocd/image-updater-values.yaml" "$tmp/image-updater-ecr.yaml"

  kubectl apply -f - <<EOF
apiVersion: argocd-image-updater.argoproj.io/v1alpha1
kind: ImageUpdater
metadata:
  name: axoview
  namespace: $ARGOCD_NS
spec:
  # Pins go on the Application itself (spec.source.kustomize.images), not Git:
  # no Git credentials needed. After a rebuild the Application starts without
  # them and Image Updater re-pins the newest release on its next pass.
  writeBackConfig:
    method: argocd
  applicationRefs:
    - namePattern: axoview
      commonUpdateSettings:
        # Newest release image of either release branch. Tags are immutable in
        # ECR, and master-<sha> images reach dev first, which is what lets the
        # Promote dev to prod workflow copy a release dev has already run.
        updateStrategy: newest-build
        allowTags: "regexp:^(dev|master)-[0-9a-f]{40}$"
        forceUpdate: true
      images:
        - alias: api
          imageName: $REGISTRY/$ECR_REPOSITORY
          manifestTargets:
            kustomize:
              name: axoview-api
        - alias: frontend
          imageName: $REGISTRY/$ECR_FRONTEND_REPOSITORY
          manifestTargets:
            kustomize:
              name: axoview-frontend
EOF
  echo "Image Updater sets new $REGISTRY release images on the dev Application."
fi

# --- 5. Cluster observability (both environments) -------------------------------
# Each cluster gets its own Prometheus and Grafana. Grafana remains ClusterIP-only;
# its admin password is generated once per cluster and stored only in a Kubernetes Secret.
OBS_NS=monitoring
OBS_APP=axoview-observability
OBS_CHART_VERSION="92.10.1" # prometheus-community/kube-prometheus-stack
kubectl create namespace "$OBS_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
if ! kubectl -n "$OBS_NS" get secret "$OBS_APP-grafana" >/dev/null 2>&1; then
  grafana_password="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')"
  kubectl -n "$OBS_NS" create secret generic "$OBS_APP-grafana" \
    --from-literal=admin-user=admin \
    --from-literal=admin-password="$grafana_password" >/dev/null
  unset grafana_password
fi
kubectl apply -f - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: $OBS_APP
  namespace: $ARGOCD_NS
spec:
  project: default
  source:
    repoURL: https://prometheus-community.github.io/helm-charts
    chart: kube-prometheus-stack
    targetRevision: $OBS_CHART_VERSION
    helm:
      releaseName: $OBS_APP
      values: |
        fullnameOverride: $OBS_APP
        grafana:
          enabled: true
          admin:
            existingSecret: $OBS_APP-grafana
          persistence:
            enabled: false
          service:
            type: ClusterIP
          ingress:
            enabled: false
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              cpu: 500m
              memory: 512Mi
          additionalDataSources:
            - name: Loki
              type: loki
              access: proxy
              uid: loki
              url: http://axoview-loki-gateway.monitoring.svc.cluster.local
          dashboards:
            default:
              axoview-cluster:
                json: |
                  {
                    "uid": "axoview-cluster",
                    "title": "Axoview operations",
                    "schemaVersion": 39,
                    "version": 1,
                    "refresh": "30s",
                    "panels": [
                      {
                        "id": 1,
                        "title": "Pods not ready",
                        "type": "stat",
                        "datasource": {
                          "type": "prometheus",
                          "uid": "prometheus"
                        },
                        "gridPos": {
                          "h": 5,
                          "w": 6,
                          "x": 0,
                          "y": 0
                        },
                        "targets": [
                          {
                            "expr": "sum(kube_pod_status_ready{condition=\"false\"})",
                            "instant": true,
                            "refId": "A"
                          }
                        ],
                        "options": {
                          "reduceOptions": {
                            "calcs": [
                              "lastNotNull"
                            ],
                            "fields": "",
                            "values": false
                          },
                          "orientation": "auto",
                          "textMode": "auto",
                          "colorMode": "value"
                        }
                      },
                      {
                        "id": 2,
                        "title": "Container restarts (15m)",
                        "type": "stat",
                        "datasource": {
                          "type": "prometheus",
                          "uid": "prometheus"
                        },
                        "gridPos": {
                          "h": 5,
                          "w": 6,
                          "x": 6,
                          "y": 0
                        },
                        "targets": [
                          {
                            "expr": "sum(increase(kube_pod_container_status_restarts_total[15m]))",
                            "instant": true,
                            "refId": "A"
                          }
                        ],
                        "options": {
                          "reduceOptions": {
                            "calcs": [
                              "lastNotNull"
                            ],
                            "fields": "",
                            "values": false
                          },
                          "orientation": "auto",
                          "textMode": "auto",
                          "colorMode": "value"
                        }
                      },
                      {
                        "id": 3,
                        "title": "Argo CD applications",
                        "type": "table",
                        "datasource": {
                          "type": "prometheus",
                          "uid": "prometheus"
                        },
                        "gridPos": {
                          "h": 9,
                          "w": 12,
                          "x": 12,
                          "y": 0
                        },
                        "targets": [
                          {
                            "expr": "argocd_app_info{namespace=\"argocd\"}",
                            "format": "table",
                            "instant": true,
                            "refId": "A"
                          }
                        ],
                        "options": {
                          "showHeader": true,
                          "cellHeight": "sm",
                          "footer": {
                            "show": false
                          }
                        },
                        "fieldConfig": {
                          "defaults": {},
                          "overrides": [
                            {
                              "matcher": {
                                "id": "byName",
                                "options": "Time"
                              },
                              "properties": [
                                {
                                  "id": "custom.hidden",
                                  "value": true
                                }
                              ]
                            },
                            {
                              "matcher": {
                                "id": "byName",
                                "options": "Value"
                              },
                              "properties": [
                                {
                                  "id": "custom.hidden",
                                  "value": true
                                }
                              ]
                            }
                          ]
                        }
                      },
                      {
                        "id": 4,
                        "title": "Container logs (Axoview + Argo CD)",
                        "type": "logs",
                        "datasource": {
                          "type": "loki",
                          "uid": "loki"
                        },
                        "gridPos": {
                          "h": 12,
                          "w": 24,
                          "x": 0,
                          "y": 9
                        },
                        "targets": [
                          {
                            "expr": "{namespace=~\"axoview|argocd|kube-system\"}",
                            "refId": "A",
                            "maxLines": 1000
                          }
                        ],
                        "options": {
                          "showTime": true,
                          "showLabels": true,
                          "sortOrder": "Descending",
                          "wrapLogMessage": true
                        }
                      },
                      {
                        "id": 5,
                        "title": "Pod container images",
                        "type": "table",
                        "datasource": {
                          "type": "prometheus",
                          "uid": "prometheus"
                        },
                        "gridPos": {
                          "h": 12,
                          "w": 24,
                          "x": 0,
                          "y": 21
                        },
                        "targets": [
                          {
                            "expr": "kube_pod_container_info",
                            "format": "table",
                            "instant": true,
                            "refId": "A"
                          }
                        ],
                        "options": {
                          "showHeader": true,
                          "cellHeight": "sm",
                          "footer": {
                            "show": false
                          }
                        },
                        "fieldConfig": {
                          "defaults": {},
                          "overrides": [
                            {
                              "matcher": {
                                "id": "byName",
                                "options": "Time"
                              },
                              "properties": [
                                {
                                  "id": "custom.hidden",
                                  "value": true
                                }
                              ]
                            },
                            {
                              "matcher": {
                                "id": "byName",
                                "options": "Value"
                              },
                              "properties": [
                                {
                                  "id": "custom.hidden",
                                  "value": true
                                }
                              ]
                            }
                          ]
                        }
                      }
                    ]
                  }
        alertmanager:
          enabled: false
        prometheus:
          prometheusSpec:
            replicas: 1
            additionalScrapeConfigs:
              - job_name: argocd
                scrape_interval: 30s
                metrics_path: /metrics
                static_configs:
                  - targets:
                      - argocd-metrics.argocd.svc.cluster.local:8082
            retention: 24h
            storageSpec: {}
            resources:
              requests:
                cpu: 100m
                memory: 512Mi
              limits:
                cpu: 500m
                memory: 1Gi
        kubeStateMetrics:
          enabled: true
        nodeExporter:
          enabled: true
  destination:
    server: https://kubernetes.default.svc
    namespace: $OBS_NS
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
EOF

# Loki: a single ephemeral replica with 24-hour retention for this demo.
LOKI_CHART_VERSION="18.17.1"
ALLOY_CHART_VERSION="1.13.1"
kubectl apply -f - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: axoview-loki
  namespace: $ARGOCD_NS
spec:
  project: default
  source:
    repoURL: https://grafana-community.github.io/helm-charts
    chart: loki
    targetRevision: $LOKI_CHART_VERSION
    helm:
      releaseName: axoview-loki
      values: |
        fullnameOverride: axoview-loki
        deploymentMode: Monolithic
        loki:
          auth_enabled: false
          commonConfig:
            path_prefix: /var/loki
            replication_factor: 1
          schemaConfig:
            configs:
              - from: "2024-04-01"
                store: tsdb
                object_store: filesystem
                schema: v13
                index:
                  prefix: loki_index_
                  period: 24h
          storage:
            type: filesystem
            filesystem:
              directory: /var/loki/chunks
          limits_config:
            retention_period: 24h
            allow_structured_metadata: true
          compactor:
            working_directory: /var/loki/retention
            retention_enabled: true
            delete_request_store: filesystem
        singleBinary:
          enabled: true
          replicas: 1
          persistence:
            enabled: false
          resources:
            requests:
              cpu: 100m
              memory: 256Mi
            limits:
              cpu: 500m
              memory: 512Mi
        gateway:
          enabled: true
          replicas: 1
        lokiCanary:
          enabled: false
        chunksCache:
          enabled: false
        resultsCache:
          enabled: false
        minio:
          enabled: false
        backend:
          replicas: 0
        read:
          replicas: 0
        write:
          replicas: 0
        ingester:
          replicas: 0
        querier:
          replicas: 0
        queryFrontend:
          replicas: 0
        queryScheduler:
          replicas: 0
        distributor:
          replicas: 0
        compactor:
          replicas: 0
        indexGateway:
          replicas: 0
        bloomPlanner:
          replicas: 0
        bloomBuilder:
          replicas: 0
        bloomGateway:
          replicas: 0
  destination:
    server: https://kubernetes.default.svc
    namespace: $OBS_NS
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: axoview-alloy
  namespace: $ARGOCD_NS
spec:
  project: default
  source:
    repoURL: https://grafana.github.io/helm-charts
    chart: alloy
    targetRevision: $ALLOY_CHART_VERSION
    helm:
      releaseName: axoview-alloy
      values: |
        alloy:
          configMap:
            content: |
              discovery.kubernetes "pods" {
                role = "pod"
              }

              discovery.relabel "pod_logs" {
                targets = discovery.kubernetes.pods.targets

                rule {
                  source_labels = ["__meta_kubernetes_namespace"]
                  action = "keep"
                  regex = "axoview|argocd|kube-system"
                }
              }

              loki.source.kubernetes "pods" {
                targets = discovery.relabel.pod_logs.output
                forward_to = [loki.write.local.receiver]
              }

              loki.write "local" {
                endpoint {
                  url = "http://axoview-loki-gateway.monitoring.svc.cluster.local/loki/api/v1/push"
                }
              }
          resources:
            requests:
              cpu: 50m
              memory: 128Mi
            limits:
              cpu: 250m
              memory: 256Mi
        controller:
          type: daemonset
        rbac:
          create: true
  destination:
    server: https://kubernetes.default.svc
    namespace: $OBS_NS
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
EOF

# --- 6. Application -----------------------------------------------------------
if [ "$ENV_NAME" = prod ] && ! "$ROOT/.github/scripts/check-k8s-manifests.sh" --require-master "$ROOT/deploy/k8s/$OVERLAY" >/dev/null 2>&1; then
  echo "::notice::deploy/k8s/$OVERLAY is not pinned to a master release yet; the prod Application is created by the first Apply after a Promote dev to prod PR is merged."
  exit 0
fi

# Never put spec.source.kustomize here: in dev, Image Updater owns it, and this
# apply leaves fields it did not set alone.
kubectl apply -f - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: axoview
  namespace: $ARGOCD_NS
  # Deliberately no resources-finalizer: deleting this Application (or the
  # whole cluster during destroy) never waits on the Argo CD controller.
spec:
  project: default
  source:
    repoURL: $BUNDLE_URL
    targetRevision: $ENV_NAME
    path: $OVERLAY
  destination:
    server: https://kubernetes.default.svc
    namespace: $APP_NS
  # The HPA owns the replica count; without this, self-heal would keep
  # resetting it to the 2 in the manifests.
  ignoreDifferences:
    - group: apps
      kind: Deployment
      name: axoview-api
      jsonPointers:
        - /spec/replicas
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - RespectIgnoreDifferences=true
    retry:
      limit: 3
      backoff:
        duration: 10s
        factor: 2
        maxDuration: 2m
EOF

# New SSM values (e.g. a rebuilt Cognito pool) only reach running pods on restart.
if [ "$RUNTIME_CHANGED" = true ] && kubectl -n "$APP_NS" get deployment axoview-api >/dev/null 2>&1; then
  kubectl -n "$APP_NS" rollout restart deployment/axoview-api
fi
kubectl -n "$ARGOCD_NS" annotate application axoview argocd.argoproj.io/refresh=normal --overwrite >/dev/null
echo "Argo CD Application axoview follows $BUNDLE_URL:$ENV_NAME ($OVERLAY)."
