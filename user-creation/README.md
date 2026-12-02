# Create a Kubernetes user with admin access to two namespaces

This guide uses `alice` as the username and as the name of the user's dedicated namespace. Replace `alice` consistently with the desired name.

The result is:

| Namespace | User's access |
| --- | --- |
| `alice` | Namespace administrator |
| `default` | Namespace administrator |

The guide uses client certificate authentication. Your cluster must support signing and accepting certificates using `kubernetes.io/kube-apiserver-client`. If your managed cluster requires IAM or OIDC login instead, use that provider's identity setup and kubeconfig instructions, then grant the namespace permissions described in step 7 to the provider's exact Kubernetes username.

Kubernetes does not store normal users as `User` objects. For certificate authentication, the certificate's common name (`CN`) identifies the username. RoleBindings grant that identity its permissions.

## 1. Administrator: select the correct cluster

On the cluster administrator's machine, list the available contexts:

```bash
kubectl config get-contexts
```

Select the context that has administrator permissions on the intended cluster. Replace `YOUR-ADMIN-CONTEXT` with its actual name:

```bash
kubectl config use-context YOUR-ADMIN-CONTEXT
```

Confirm the selected cluster:

```bash
kubectl cluster-info
```

Use this administrator context for all steps marked **Administrator**. The account must be able to create namespaces, submit and approve client certificate requests, and grant the built-in `admin` role.

## 2. Administrator: create the user's namespace

Create a dedicated namespace for Alice:

```bash
kubectl create namespace alice
```

The `default` namespace already exists, so you do not need to create it.

## 3. New user: generate a private key and certificate request

On Alice's machine, make a private working directory. These commands require OpenSSL:

```bash
mkdir -m 700 alice-kubernetes
```

Enter the directory:

```bash
cd alice-kubernetes
```

Generate Alice's private key:

```bash
openssl genrsa -out alice.key 3072
```

Restrict access to the key:

```bash
chmod 600 alice.key
```

Create a certificate signing request (CSR). The `CN=alice` value becomes the Kubernetes username:

```bash
openssl req -new -key alice.key -out alice.csr -subj "/CN=alice"
```

Send **only `alice.csr`** to the cluster administrator. Keep `alice.key` on Alice's machine.

## 4. Administrator: submit Alice's certificate request

Save the received `alice.csr` in your working directory. Encode it as one Base64 line:

```bash
openssl base64 -A -in alice.csr
```

Copy the output. Create a file named `alice-csr.yaml` with the following content, replacing `PASTE_BASE64_CSR_HERE` with that complete line:

```yaml
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata:
  name: alice-client
spec:
  request: PASTE_BASE64_CSR_HERE
  signerName: kubernetes.io/kube-apiserver-client
  expirationSeconds: 2592000
  usages:
    - client auth
```

This requests a certificate valid for up to 30 days. The cluster's signer may issue a shorter lifetime.

Submit the request:

```bash
kubectl create -f alice-csr.yaml
```

Use a new CSR object name if `alice-client` already exists; use that new name consistently in the next step.

## 5. Administrator: approve the request and retrieve the certificate

Before approving, check that the CSR belongs to Alice and has the expected subject:

```bash
openssl req -in alice.csr -noout -subject -text
```

The subject should contain `CN = alice` and no unexpected organization (`O`) groups. Confirm that the submitted request matches the CSR you reviewed:

```bash
kubectl get csr alice-client -o yaml
```

Approve it:

```bash
kubectl certificate approve alice-client
```

Wait for the signer to issue the certificate:

```bash
kubectl wait --for=jsonpath='{.status.certificate}' csr/alice-client --timeout=120s
```

Export the signed certificate:

```bash
kubectl get csr alice-client -o jsonpath='{.status.certificate}' | openssl base64 -d -A > alice.crt
```

Check its username and validity dates:

```bash
openssl x509 -in alice.crt -noout -subject -dates
```

If issuance times out, inspect the CSR:

```bash
kubectl describe csr alice-client
```

Approval and signing are separate actions. A request can be approved without receiving a certificate if the cluster has no suitable signer.

## 6. Administrator: provide the cluster connection details

Alice needs the Kubernetes API server address and the public certificate authority (CA) certificate. Display the API server address from your selected administrator context:

```bash
kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}'
```

Export the cluster's public CA certificate:

```bash
kubectl config view --minify --flatten --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | openssl base64 -d -A > cluster-ca.crt
```

If this produces an empty file, obtain the correct CA certificate or trust configuration from your cluster operator. Do not disable TLS verification.

Send Alice:

- `alice.crt`, her signed client certificate.
- `cluster-ca.crt`, the cluster's public CA certificate.
- The API server address, which must be reachable from her machine.

If your cluster requires a separate TLS server name or proxy setting, provide those connection settings too. Do not send your administrator kubeconfig.

## 7. Administrator: grant admin access in both namespaces

Grant Alice the built-in `admin` ClusterRole inside her own namespace:

```bash
kubectl create rolebinding alice-admin --clusterrole=admin --user=alice --namespace=alice
```

Grant the same role inside `default`:

```bash
kubectl create rolebinding alice-admin --clusterrole=admin --user=alice --namespace=default
```

These are two separate **RoleBindings**. Each applies within its own namespace, even though it refers to a ClusterRole.

The built-in `admin` role allows management of most namespace resources, including workloads, Secrets, Roles and RoleBindings. It does not grant cluster-wide administration or write access to the Namespace object, resource quotas, or EndpointSlices. Access to `default` includes existing workloads and Secrets there.

## 8. New user: create a personal kubeconfig

On Alice's machine, place `alice.crt` and `cluster-ca.crt` in the `alice-kubernetes` directory alongside `alice.key`. Run the following commands from that directory.

Create the kubeconfig directory if needed:

```bash
mkdir -p "$HOME/.kube"
```

Use a separate kubeconfig file called `alice.conf`. If that file already exists, choose another filename and use it consistently below.

Create a cluster entry. Replace `https://YOUR-API-SERVER:6443` with the address supplied by the administrator:

```bash
kubectl --kubeconfig="$HOME/.kube/alice.conf" config set-cluster my-cluster --server=https://YOUR-API-SERVER:6443 --certificate-authority=cluster-ca.crt --embed-certs=true
```

Add Alice's certificate credentials:

```bash
kubectl --kubeconfig="$HOME/.kube/alice.conf" config set-credentials alice --client-certificate=alice.crt --client-key=alice.key --embed-certs=true
```

Restrict access to the kubeconfig because it now contains Alice's private key:

```bash
chmod 600 "$HOME/.kube/alice.conf"
```

## 9. New user: create contexts for both namespaces

A context selects a cluster, a user identity, and a default namespace.

Create a context for Alice's dedicated namespace:

```bash
kubectl --kubeconfig="$HOME/.kube/alice.conf" config set-context alice-own --cluster=my-cluster --user=alice --namespace=alice
```

Create another context for `default`:

```bash
kubectl --kubeconfig="$HOME/.kube/alice.conf" config set-context alice-default --cluster=my-cluster --user=alice --namespace=default
```

Tell this terminal session to use Alice's kubeconfig:

```bash
export KUBECONFIG="$HOME/.kube/alice.conf"
```

Select her dedicated namespace as the active context:

```bash
kubectl config use-context alice-own
```

Check the active context and its settings:

```bash
kubectl config current-context
kubectl config view --minify
```

The active context should be `alice-own`, with user `alice` and namespace `alice`.

The `KUBECONFIG` export lasts for this terminal session. In a new terminal, run it again, or pass `--kubeconfig="$HOME/.kube/alice.conf"` explicitly to each command.

## 10. New user: verify access

Check permission to create deployments and RoleBindings in both namespaces:

```bash
kubectl auth can-i create deployments -n alice
kubectl auth can-i create rolebindings -n alice
kubectl auth can-i create deployments -n default
kubectl auth can-i create rolebindings -n default
```

Each command should print `yes`.

Check that these grants did not provide access to another namespace or cluster-wide namespace creation:

```bash
kubectl auth can-i get secrets -n kube-system
kubectl auth can-i create namespaces
```

Both should print `no`, unless Alice already has additional permissions through other bindings. Kubernetes permissions are additive.

List pods in her dedicated namespace:

```bash
kubectl get pods
```

An empty namespace may return `No resources found`; that is expected.

## 11. New user: switch between namespaces

To work in `default`, select its context:

```bash
kubectl config use-context alice-default
kubectl get pods
```

To return to Alice's namespace:

```bash
kubectl config use-context alice-own
kubectl get pods
```

You can also specify a namespace for one command without changing the active context:

```bash
kubectl get pods -n default
```

Changing a context changes command defaults; the RoleBindings determine access.

## 12. Administrator and user: maintain or remove access

Renew Alice's certificate before the actual expiry shown in step 5. The user must then update the certificate stored in her kubeconfig using the `set-credentials` command from step 8.

To remove the two grants, the administrator runs these commands in the administrator context:

```bash
kubectl --context=YOUR-ADMIN-CONTEXT delete rolebinding alice-admin -n alice
kubectl --context=YOUR-ADMIN-CONTEXT delete rolebinding alice-admin -n default
```

This leaves the namespace and its workloads in place. Remove other grants or delegated access separately if any exist. Deleting the CSR does not revoke the issued certificate.

## Official references

- [Issue a client certificate using a CSR](https://kubernetes.io/docs/tasks/tls/certificate-issue-client-csr/)
- [RBAC and built-in roles](https://kubernetes.io/docs/reference/access-authn-authz/rbac/)
- [Configure access to a cluster](https://kubernetes.io/docs/tasks/access-application-cluster/configure-access-single-cluster/)
