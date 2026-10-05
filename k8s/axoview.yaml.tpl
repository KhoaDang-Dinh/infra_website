apiVersion: v1
kind: Namespace
metadata:
  name: axoview
  labels:
    pod-security.kubernetes.io/enforce: restricted
    pod-security.kubernetes.io/audit: restricted
    pod-security.kubernetes.io/warn: restricted
---
apiVersion: v1
kind: ServiceAccount
metadata:
  name: axoview-api
  namespace: axoview
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: axoview-api
  namespace: axoview
  labels:
    app.kubernetes.io/name: axoview
    app.kubernetes.io/component: api
spec:
  replicas: __MIN_REPLICAS__
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxUnavailable: 0
      maxSurge: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: axoview
      app.kubernetes.io/component: api
  template:
    metadata:
      labels:
        app.kubernetes.io/name: axoview
        app.kubernetes.io/component: api
    spec:
      serviceAccountName: axoview-api
      terminationGracePeriodSeconds: 30
      containers:
        - name: api
          image: __IMAGE_URI__
          imagePullPolicy: IfNotPresent
          ports:
            - name: http
              containerPort: 3001
          env:
            - name: NODE_ENV
              value: production
            - name: BACKEND_PORT
              value: "3001"
            - name: ENABLE_SERVER_STORAGE
              value: "false"
            - name: AUTH_MODE
              value: none
            - name: PUBLIC_BASE_URL
              value: "__PUBLIC_BASE_URL__"
            - name: AXOVIEW_DATA_BUCKET
              value: "__DATA_BUCKET__"
            - name: AXOVIEW_DYNAMODB_TABLE
              value: "__DYNAMODB_TABLE__"
            - name: AXOVIEW_COGNITO_USER_POOL_ID
              value: "__COGNITO_USER_POOL_ID__"
            - name: AXOVIEW_COGNITO_CLIENT_ID
              value: "__COGNITO_CLIENT_ID__"
            - name: AXOVIEW_COGNITO_ISSUER
              value: "__COGNITO_ISSUER__"
            - name: TMPDIR
              value: /tmp
          readinessProbe:
            httpGet:
              path: /healthz
              port: http
            initialDelaySeconds: 5
            periodSeconds: 10
            timeoutSeconds: 3
            failureThreshold: 3
          livenessProbe:
            httpGet:
              path: /healthz
              port: http
            initialDelaySeconds: 15
            periodSeconds: 20
            timeoutSeconds: 3
            failureThreshold: 3
          resources:
            requests:
              cpu: 100m
              memory: 128Mi
            limits:
              cpu: 500m
              memory: 512Mi
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            runAsNonRoot: true
            capabilities:
              drop: ["ALL"]
          volumeMounts:
            - name: tmp
              mountPath: /tmp
            - name: data
              mountPath: /data/diagrams
      securityContext:
        seccompProfile:
          type: RuntimeDefault
      volumes:
        - name: tmp
          emptyDir: {}
        - name: data
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata:
  name: axoview-api
  namespace: axoview
spec:
  type: NodePort
  externalTrafficPolicy: Cluster
  selector:
    app.kubernetes.io/name: axoview
    app.kubernetes.io/component: api
  ports:
    - name: http
      port: 80
      targetPort: http
      nodePort: 30080
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: axoview-api
  namespace: axoview
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: axoview-api
  minReplicas: __MIN_REPLICAS__
  maxReplicas: __MAX_REPLICAS__
  behavior:
    scaleDown:
      stabilizationWindowSeconds: 300
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: 60
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: axoview-api
  namespace: axoview
spec:
  minAvailable: 1
  selector:
    matchLabels:
      app.kubernetes.io/name: axoview
      app.kubernetes.io/component: api
