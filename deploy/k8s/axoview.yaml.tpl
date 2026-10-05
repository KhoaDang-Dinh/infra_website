apiVersion: v1
kind: Namespace
metadata:
  name: axoview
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
spec:
  replicas: 2
  strategy:
    type: RollingUpdate
    rollingUpdate:
      maxUnavailable: 0
      maxSurge: 1
  selector:
    matchLabels:
      app: axoview-api
  template:
    metadata:
      labels:
        app: axoview-api
    spec:
      serviceAccountName: axoview-api
      containers:
        - name: api
          image: __BACKEND_IMAGE__
          imagePullPolicy: IfNotPresent
          ports:
            - name: http
              containerPort: 3001
          env:
            - name: NODE_ENV
              value: production
            - name: BACKEND_PORT
              value: "3001"
            - name: PUBLIC_BASE_URL
              value: __PUBLIC_BASE_URL__
            - name: ENABLE_SERVER_STORAGE
              value: "false"
            - name: AXOVIEW_DATA_BUCKET
              value: __DATA_BUCKET__
            - name: AXOVIEW_DYNAMODB_TABLE
              value: __DYNAMODB_TABLE__
            - name: COGNITO_USER_POOL_ID
              value: __COGNITO_USER_POOL_ID__
            - name: COGNITO_CLIENT_ID
              value: __COGNITO_CLIENT_ID__
            - name: COGNITO_ISSUER
              value: __COGNITO_ISSUER__
          readinessProbe:
            httpGet:
              path: /healthz
              port: http
            initialDelaySeconds: 5
            periodSeconds: 10
            timeoutSeconds: 3
          livenessProbe:
            httpGet:
              path: /healthz
              port: http
            initialDelaySeconds: 15
            periodSeconds: 20
            timeoutSeconds: 3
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
            capabilities:
              drop: ["ALL"]
      securityContext:
        seccompProfile:
          type: RuntimeDefault
---
apiVersion: v1
kind: Service
metadata:
  name: axoview-api
  namespace: axoview
spec:
  selector:
    app: axoview-api
  ports:
    - name: http
      port: 80
      targetPort: http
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
  minReplicas: 2
  maxReplicas: 6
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
