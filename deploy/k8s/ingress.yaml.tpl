apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: axoview-api
  namespace: axoview
  annotations:
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTPS":443}]'
    alb.ingress.kubernetes.io/certificate-arn: __ALB_CERTIFICATE_ARN__
    alb.ingress.kubernetes.io/healthcheck-path: /healthz
    alb.ingress.kubernetes.io/success-codes: "200"
    external-dns.alpha.kubernetes.io/hostname: __API_ORIGIN_DOMAIN__
spec:
  ingressClassName: alb
  rules:
    - host: __API_ORIGIN_DOMAIN__
      http:
        paths:
          - path: /api
            pathType: Prefix
            backend:
              service:
                name: axoview-api
                port:
                  name: http
          - path: /healthz
            pathType: Exact
            backend:
              service:
                name: axoview-api
                port:
                  name: http
