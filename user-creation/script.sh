#!/usr/bin/env bash
set -euo pipefail
umask 077

K8S_USER="alice"                 # Lowercase DNS label, max 63 characters
USER_NAMESPACE="$K8S_USER"
ADMIN_CONTEXT="$(kubectl config current-context)"
OUT_DIR="$PWD/${K8S_USER}-credentials"
USER_KUBECONFIG="$OUT_DIR/kubeconfig"
CSR_NAME="${K8S_USER}-client-$(date +%s)"

for tool in kubectl openssl jq base64; do
  command -v "$tool" >/dev/null || { echo "Missing tool: $tool" >&2; exit 1; }
done
if [[ ! "$K8S_USER" =~ ^[a-z]([a-z0-9-]*[a-z0-9])?$ ]] || (( ${#K8S_USER} > 63 )); then
  echo "Choose a lowercase DNS label starting with a letter, max 63 characters." >&2
  exit 1
fi
case "$USER_NAMESPACE" in
  default|kube-system|kube-public|kube-node-lease)
    echo "Choose a dedicated namespace name." >&2; exit 1 ;;
esac

# Pin all administrator operations to the originally selected context.
admin_kubectl() { kubectl --context="$ADMIN_CONTEXT" "$@"; }

# Refuse to overwrite existing credential material.
mkdir -m 700 "$OUT_DIR"

# Create a new dedicated namespace; fail if it already exists.
admin_kubectl create namespace "$USER_NAMESPACE"

# Generate a private key and CSR. CN is the Kubernetes username.
# No organization (O) is included, so no extra group is granted.
openssl genrsa -out "$OUT_DIR/client.key" 3072
openssl req -new -key "$OUT_DIR/client.key" \
  -out "$OUT_DIR/client.csr" -subj "/CN=${K8S_USER}"
CSR_BASE64="$(base64 < "$OUT_DIR/client.csr" | tr -d '\r\n')"

# Request a client certificate valid for up to 30 days.
# The signer may issue a shorter lifetime.
admin_kubectl create -f - <<EOF
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata:
  name: ${CSR_NAME}
spec:
  request: ${CSR_BASE64}
  signerName: kubernetes.io/kube-apiserver-client
  expirationSeconds: 2592000
  usages:
    - client auth
EOF

admin_kubectl certificate approve "$CSR_NAME"
# Approval and certificate issuance are separate; wait for the signer.
admin_kubectl wait --for=jsonpath='{.status.certificate}' \
  "csr/$CSR_NAME" --timeout=120s
admin_kubectl get csr "$CSR_NAME" -o jsonpath='{.status.certificate}' \
  | openssl base64 -d -A > "$OUT_DIR/client.crt"
openssl x509 -in "$OUT_DIR/client.crt" -noout -subject -dates

# Bind the existing admin ClusterRole separately inside each namespace.
# RoleBindings keep these grants namespace-scoped.
for ns in "$USER_NAMESPACE" default; do
  admin_kubectl create rolebinding "${K8S_USER}-namespace-admin" \
    --namespace="$ns" --clusterrole=admin --user="$K8S_USER"
done

# Copy only cluster connection settings, with embedded CA data.
# Administrator users and contexts are excluded from the output.
admin_kubectl config view --minify --flatten --raw -o json \
  | jq '{apiVersion: "v1", kind: "Config", clusters: .clusters, users: [], contexts: []}' \
  > "$USER_KUBECONFIG"
CLUSTER_NAME="$(jq -r '.clusters[0].name' "$USER_KUBECONFIG")"

kubectl --kubeconfig="$USER_KUBECONFIG" config set-credentials "$K8S_USER" \
  --client-key="$OUT_DIR/client.key" \
  --client-certificate="$OUT_DIR/client.crt" --embed-certs=true

kubectl --kubeconfig="$USER_KUBECONFIG" config set-context "${K8S_USER}-own" \
  --cluster="$CLUSTER_NAME" --user="$K8S_USER" --namespace="$USER_NAMESPACE"
kubectl --kubeconfig="$USER_KUBECONFIG" config set-context "${K8S_USER}-default" \
  --cluster="$CLUSTER_NAME" --user="$K8S_USER" --namespace=default
kubectl --kubeconfig="$USER_KUBECONFIG" config use-context "${K8S_USER}-own"
chmod 600 "$USER_KUBECONFIG"

# Test using the actual new credentials, not admin impersonation.
for ns in "$USER_NAMESPACE" default; do
  kubectl --kubeconfig="$USER_KUBECONFIG" auth can-i create deployments -n "$ns"
  kubectl --kubeconfig="$USER_KUBECONFIG" auth can-i create rolebindings -n "$ns"
done
# Expect "no" unless another existing grant gives this identity more access.
# The || true permits the expected nonzero exit status for denied access.
kubectl --kubeconfig="$USER_KUBECONFIG" auth can-i get secrets -n kube-system || true
kubectl --kubeconfig="$USER_KUBECONFIG" auth can-i create namespaces || true

printf '\nUser kubeconfig: %s\n' "$USER_KUBECONFIG"
printf 'Admin context retained: %s\n' "$ADMIN_CONTEXT"