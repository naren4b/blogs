# From EC2 to HTTPS: Kubernetes Gateway API and cert-manager

Published: 2026-12-17

Learn how to set up a working Kubernetes lab on AWS EC2, install Gateway API and N42 Gateway, deploy an application, and expose it over HTTPS with a browser-trusted Let's Encrypt certificate. This end-to-end learning guide connects infrastructure provisioning, traffic routing, certificate issuance and client validation.

This is a single-node learning design. The examples are sanitized and should be validated in a disposable environment before use.

## Objective

Build a disposable kind cluster, deploy NGINX, configure Gateway and HTTPRoute, then issue and validate a Let's Encrypt certificate with cert-manager. Compare local CA, self-signed and ACME certificates so that you understand the complete trust path from the Gateway to your browser.

## What You Will Build

This extends the [local Kubernetes Gateway lab](n42-gateway-kind.md) from HTTP to HTTPS on EC2.

### 1. Infrastructure and traffic flow

```mermaid
flowchart LR
    TF["Terraform"] --> EC2
    C["Client"] -->|"DNS lookup"| DNS["Lab hostname"]
    DNS -->|"Public IP:443"| EC2
    subgraph EC2["AWS EC2"]
        subgraph KIND["Single-node kind cluster"]
            N42["N42 Gateway"]
            S["NGINX Service :80"]
            P["NGINX Pod"]
            N42 --> S --> P
            G["Gateway and HTTPRoute"]
            G -. configures .-> N42
        end
    end
```

### 2. Certificate lifecycle

```mermaid
flowchart TD
    C["Certificate"] --> CM["cert-manager"]
    CM --> CR["CertificateRequest"]
    CR --> I{"ClusterIssuer"}
    I --> SS["SelfSigned issuer"]
    I --> AC["ACME issuer"]
    SS --> T["TLS Secret"]
    AC --> T
    T -. HTTPS listener reference .-> G["N42 Gateway"]
    G --> B["Client verifies certificate"]
```

### 3. ACME HTTP-01 validation

```mermaid
sequenceDiagram
    participant CM as cert-manager
    participant LE as Let's Encrypt
    participant GW as N42 Gateway
    participant SP as Solver Pod
    CM->>LE: Create ACME order
    CM->>SP: Create solver resources
    CM->>GW: Create solver Ingress
    LE->>GW: HTTP challenge on port 80
    GW->>SP: Route challenge request
    SP-->>LE: Challenge response
    LE-->>CM: Issue certificate after validation
    CM->>CM: Store certificate and key in TLS Secret
```

The last diagram uses the Ingress-based solver. Gateway API also supports a separate HTTPRoute-based solver when configured for it.

## Prerequisites

- Approved AWS account, existing public subnet and routing, compatible Ubuntu AMI, key pair, Terraform and AWS CLI.
- Docker on the EC2 host, kind, kubectl and Helm.
- Gateway API Standard CRDs and a compatible N42 Gateway version. The lab design targets kind v0.33.0, Gateway API v1.7.0 and N42 chart 0.17.0. Review release status and compatibility before installing; this is not a tested production version matrix.
- A publicly resolvable hostname you are authorized to use for ACME. A temporary hostname can use an IP-based DNS service for a lab, but use a controlled DNS zone for production.
- SSH limited to your approved client IP; inbound TCP 80 for public HTTP-01 and TCP 443 for HTTPS.

## Implementation

### 1. Provision a temporary host

Use a reviewed Terraform EC2 configuration. The host needs one public IPv4 address, a suitable root volume and a security group. Do not create paid resources without approving cost and lifetime.

Example security rules: replace placeholders with your actual approved values.

| Port | Source | Purpose |
| --- | --- | --- |
| TCP 22 | Approved SSH client IPv4 /32 | Administration |
| TCP 80 | Public internet for HTTP-01 only | ACME challenge |
| TCP 443 | Intended clients | HTTPS |

Keep the Terraform state private, use an approved AWS profile, and review the plan before applying.

```bash
aws sts get-caller-identity
terraform init
terraform validate
terraform plan -out=lab.tfplan
# After explicit cost approval:
terraform apply lab.tfplan
```

Use the instance's public IP and your private key to SSH into the new host. The example below assumes Docker, kind, kubectl and Helm are installed.

### 2. Create a kind cluster

The host ports must reach the kind node that will run N42 Gateway.

```yaml
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 80
        hostPort: 80
        protocol: TCP
      - containerPort: 443
        hostPort: 443
        protocol: TCP
```

Save the example as kind.yaml, then create the cluster:

```bash
kind create cluster --name tls-lab --config kind.yaml
kubectl config current-context
kubectl get nodes
kubectl label node tls-lab-control-plane ingress-controller=n42-gateway
```

### 3. Install Gateway API and N42 Gateway

```bash
kubectl apply --server-side \
  -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml
helm repo add n42 https://n42-gateway.github.io/charts
helm repo update
```

Save this as n42-values.yaml. The selector ensures that HAProxy runs on the node with mapped ports.

```yaml
controller:
  ingressClassResource:
    enabled: true
  gatewayClassResource:
    enabled: false
  kind: DaemonSet
  daemonset:
    useHostPort: true
  nodeSelector:
    ingress-controller: n42-gateway
  tolerations:
    - key: node-role.kubernetes.io/control-plane
      operator: Exists
      effect: NoSchedule
  service:
    type: ClusterIP
```

```bash
helm upgrade --install n42 n42/n42-gateway \
  --namespace n42-gateway-system --create-namespace \
  --version 0.17.0 --devel -f n42-values.yaml
kubectl -n n42-gateway-system get pods -o wide
kubectl get ingressclass
```

Verify the chart and controller version's documented GatewayClass controller name and the installed IngressClass. The remaining examples use the N42 v0.17 naming convention.

### 4. Deploy NGINX

```bash
kubectl create namespace tls-demo
kubectl -n tls-demo create deployment demo --image=nginx:stable
kubectl -n tls-demo expose deployment demo --port=80
kubectl -n tls-demo rollout status deployment/demo
```

### 5. Install cert-manager and issue a self-signed certificate

Install Gateway API CRDs before starting cert-manager. Pin a reviewed chart version for reproducibility.

```bash
helm upgrade --install cert-manager \
  oci://quay.io/jetstack/charts/cert-manager \
  --namespace cert-manager --create-namespace \
  --set crds.enabled=true \
  --set config.gatewayAPI.enabled=true --wait
```

Replace tls.example.com with your lab hostname before applying this illustrative manifest.

```yaml
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: lab-selfsigned
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: demo-selfsigned
  namespace: tls-demo
spec:
  secretName: demo-selfsigned-tls
  dnsNames:
    - tls.example.com
  issuerRef:
    kind: ClusterIssuer
    name: lab-selfsigned
    group: cert-manager.io
```

A self-signed certificate can encrypt a connection but is not automatically trusted by a browser. For a local CA comparison, mkcert can generate a certificate trusted by clients that install its public root certificate. Protect the CA private key.

### 6. Configure the HTTPS Gateway

Save and apply a manifest using the same hostname as the Certificate. The example keeps the Gateway, route, service and Secret in the same namespace.

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: GatewayClass
metadata:
  name: n42
spec:
  controllerName: n42-gateway.github.io/controller
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: demo-gw
  namespace: tls-demo
spec:
  gatewayClassName: n42
  listeners:
    - name: http
      protocol: HTTP
      port: 80
      allowedRoutes:
        namespaces:
          from: Same
    - name: https
      protocol: HTTPS
      port: 443
      hostname: tls.example.com
      tls:
        mode: Terminate
        certificateRefs:
          - name: demo-selfsigned-tls
      allowedRoutes:
        namespaces:
          from: Same
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: demo-route
  namespace: tls-demo
spec:
  parentRefs:
    - name: demo-gw
      sectionName: https
  hostnames:
    - tls.example.com
  rules:
    - backendRefs:
        - name: demo
          port: 80
```

### 7. Try Let's Encrypt with ACME HTTP-01

Start with the staging issuer. Replace the example email, hostname and IngressClass with your own approved values. Port 80 must permit validation from the public internet and the solver Ingress must route to its solver Pod.

```yaml
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: lab-acme-staging
spec:
  acme:
    server: https://acme-staging-v02.api.letsencrypt.org/directory
    email: operator@example.com
    privateKeySecretRef:
      name: lab-acme-staging-account
    solvers:
      - http01:
          ingress:
            ingressClassName: n42
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: demo-acme-staging
  namespace: tls-demo
spec:
  secretName: demo-acme-staging-tls
  dnsNames:
    - tls.example.com
  issuerRef:
    kind: ClusterIssuer
    name: lab-acme-staging
    group: cert-manager.io
```

Staging certificates are not publicly trusted. Once staging is successful, create a separate production issuer referencing the Let's Encrypt production directory, a separate account Secret and a production Certificate with its own TLS Secret.

After the selected Certificate is ready, update the HTTPS listener's certificateRefs to the selected Secret. Simply creating the Certificate does not switch the Gateway.

## Validation

```bash
kubectl get gatewayclass,ingressclass,clusterissuer
kubectl -n tls-demo get gateway,httproute,certificate
kubectl -n tls-demo get certificaterequest,order,challenge
kubectl -n tls-demo describe gateway demo-gw
kubectl -n tls-demo describe httproute demo-route
```

Check the Certificate Ready condition and Gateway/HTTPRoute status where the controller reports it. Inspect the certificate actually presented to clients.

```bash
DNS_URI=tls.example.com # replace
openssl s_client -connect "$DNS_URI:443" -servername "$DNS_URI" </dev/null 2>/dev/null |
  openssl x509 -noout -subject -issuer -dates -ext subjectAltName
curl -I "https://$DNS_URI"
```

For mkcert or the self-signed test, pass the appropriate public trust certificate with curl --cacert on a controlled client. Do not use curl -k as proof of trust. A production ACME certificate should pass ordinary client chain and hostname validation.

## Security and Production Considerations

| Decision | Lab | Production |
| --- | --- | --- |
| Reliability | Single EC2 host | Redundant gateways, nodes and workloads |
| DNS | Temporary hostname | Managed, controlled DNS |
| TLS trust | Local, self-signed or ACME staging | Approved trusted issuer, protected keys |
| Access | Restricted SSH and selected public ports | Least privilege, reviewed network boundaries |
| Operations | Manual readiness checks | Renewal monitoring, expiry alerts and recovery drills |
| Cost | Disposable host | Capacity and lifecycle planning |

Pin versions, verify controller compatibility, restrict access to TLS Secrets, and keep TLS configuration changes reviewable. These choices support the AWS Well-Architected security, reliability, cost optimization and operational excellence pillars.

## Troubleshooting

| Symptom | Check first |
| --- | --- |
| Controller Pod pending | Node label, taints, port conflicts |
| Host connection refused | Security group, public route, kind mappings, controller readiness |
| HTTP-01 pending | DNS, port 80, installed IngressClass, Order and Challenge events |
| Certificate Ready but old certificate served | Gateway listener certificateRefs and SNI hostname |
| Browser trust warning | Certificate chain, hostname, expiry and local/staging issuer |
| Route rejected | GatewayClass, listener name, namespace and backend references |

## Cleanup

Save redacted observations, then delete the disposable cluster once the correct context is confirmed.

```bash
kind delete cluster --name tls-lab
```

On the control terminal, use the same Terraform directory and state. Review the destruction plan, obtain approval, and clean up:

```bash
terraform plan -destroy
terraform destroy
```

Verify instance termination and root volume cleanup in AWS. Do not assume closing SSH or deleting kind stops EC2 charges.

## Key Takeaways

- Terraform provides the infrastructure. N42 Gateway terminates TLS and routes traffic.
- cert-manager issues and renews Certificates, storing the results in Secrets.
- The Gateway's HTTPS listener chooses the Secret to serve.
- ACME HTTP-01 validates domain control over HTTP before public certificate issuance.
- Verify the actual TLS connection, not only Kubernetes Certificate readiness.

The examples are a reproducible learning plan based on inspected configuration. Live certificate issuance, deployment and endpoint verification are not claimed.

## References

- [kind configuration](https://kind.sigs.k8s.io/docs/user/configuration/)
- [N42 Gateway v0.17](https://n42-gateway.github.io/v0.17/docs/getting-started/)
- [N42 Gateway API](https://n42-gateway.github.io/v0.17/docs/configuration/gateway-api/)
- [cert-manager installation](https://cert-manager.io/docs/installation/helm/)
- [cert-manager Gateway API integration](https://cert-manager.io/docs/usage/gateway/)
- [cert-manager HTTP-01 solver](https://cert-manager.io/docs/configuration/acme/http01/)
- [Let's Encrypt challenge types](https://letsencrypt.org/docs/challenge-types/)
- [EC2 pricing](https://aws.amazon.com/ec2/pricing/)
