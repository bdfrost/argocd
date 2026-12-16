{{- if .Values.ingress.enabled }}
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: {{ .Values.name }}
  annotations:
    cert-manager.io/cluster-issuer: letsencrypt
    # Login via TinyAuth -> Pocket ID (see charts/tinyauth/README.md).
    nginx.ingress.kubernetes.io/auth-url: http://tinyauth.tinyauth.svc.cluster.local/api/auth/traefik
    nginx.ingress.kubernetes.io/auth-signin: https://tinyauth.frost.haus/login?login_for=app&redirect_uri=$scheme://$best_http_host$escaped_request_uri
spec:
  ingressClassName: nginx
  tls:
    - hosts:
        - {{ .Values.ingress.hostname }}
      secretName: {{ .Values.name }}-cert
  rules:
    - host: {{ .Values.ingress.hostname }}
      http:
        paths:
          - path: /
            pathType: ImplementationSpecific
            backend:
              service:
                name: {{ .Values.name }}
                port:
                  name: http
{{- end }}
