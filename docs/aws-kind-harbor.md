# Build a private Harbor registry on Kubernetes with Amazon S3, and control where the image bytes flow

Published: 2026-12-25

When you pull a private image, does Harbor stream every layer or does Amazon S3 deliver it directly? Build a registry on one EC2 instance and test both paths from a second Docker host.

<img width="1375" height="890" alt="ec2-kubernetes-harbor-s3" src="https://github.com/user-attachments/assets/6cefab48-1b87-4254-bbf9-21eb0455dfb8" />

## 1. Provision the infrastructure

I used one Ubuntu EC2 instance in Mumbai (`ap-south-1`). A single host keeps the lab easy to rebuild. Losing the host can take down Harbor and its database, even if every image layer survives in S3.

Use a disposable AWS environment. You’ll need Terraform and the AWS CLI on your workstation, a domain you control, and a second Docker host for the final test. AWS charges apply for compute, disks, public IPv4, S3 requests, storage and applicable transfer.

| Terraform resource | Lab configuration |
|---|---|
| EC2 and EBS | Ubuntu, Docker and space for kind, PostgreSQL and the local image cache. Allow 8 GiB RAM for headroom if available. |
| Security group | Limit SSH to your IP. Allow public TCP 80 for HTTP-01 and TCP 443 from your test clients. |
| S3 | Dedicated empty bucket in the same region, Block Public Access enabled, encryption enabled. Limit cleanup rules to abandoned multipart uploads. Expiring live blobs can break pulls. |
| IAM policy | Scope bucket and object permissions to this bucket. Keep the policy ARN for step 3. |

Save [harbor-lab.tf](harbor-lab.tf) in an empty directory. This example uses a t3.large, a 40 GiB disk, a default VPC with public default subnets and an existing EC2 key pair in Mumbai. At the plan prompts, supply the key pair name, your public SSH IP and the trusted client CIDR covering the Docker hosts. Review the plan before applying it.

```bash
aws sts get-caller-identity
terraform init
terraform plan -out=lab.plan
terraform apply lab.plan
terraform output
```

Point a DNS A record such as `registry.example.com` at the instance’s public IPv4 address. Substitute your own hostname throughout. Check that DNS resolves from outside the instance before requesting a certificate.

## 2. Install the Kubernetes platform

On the Ubuntu host, install [Docker Engine](https://docs.docker.com/engine/install/ubuntu/), [kind](https://kind.sigs.k8s.io/docs/user/quick-start/), [kubectl](https://kubernetes.io/docs/tasks/tools/) and [Helm](https://helm.sh/docs/intro/install/). Confirm that `docker info` works. Run the following in Bash on that host.

```bash
export REGISTRY=registry.example.com
export BUCKET=replace-with-your-lab-bucket
export REGION=ap-south-1
export EMAIL=you@example.com

kind create cluster --name harbor-lab --config=- <<'YAML'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
  labels:
    ingress-controller: n42-gateway
  extraPortMappings:
  - containerPort: 80
    hostPort: 80
  - containerPort: 443
    hostPort: 443
YAML
kubectl config current-context
kubectl get nodes
kubectl get storageclass
```

Check for `kind-harbor-lab`, a Ready node and a default StorageClass. The port mappings take traffic from EC2 into the kind node. N42 listens on the node ports using hostPort. This lab exposes Harbor through Kubernetes Ingress.

```bash
kubectl apply --server-side -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml
helm repo add n42 https://n42-gateway.github.io/charts
helm repo add jetstack https://charts.jetstack.io
helm repo add harbor https://helm.goharbor.io
helm repo update

helm upgrade --install n42 n42/n42-gateway --version 0.17.0 \
  -n n42-gateway-system --create-namespace --wait -f - <<'YAML'
controller:
  gatewayClassResource:
    enabled: false
  ingressClassResource:
    enabled: true
  kind: DaemonSet
  daemonset:
    useHostPort: true
  nodeSelector:
    ingress-controller: n42-gateway
  service:
    type: ClusterIP
YAML
kubectl get ingressclass n42
helm upgrade --install cert-manager jetstack/cert-manager \
  -n cert-manager --create-namespace --set crds.enabled=true --wait

kubectl apply -f - <<YAML
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-prod
spec:
  acme:
    email: ${EMAIL}
    server: https://acme-v02.api.letsencrypt.org/directory
    privateKeySecretRef:
      name: letsencrypt-prod-account
    solvers:
    - http01:
        ingress:
          ingressClassName: n42
YAML
kubectl wait --for=condition=Ready clusterissuer/letsencrypt-prod --timeout=120s
```

## 3. Connect IAM and S3

Two identities matter here. **Harbor uses IAM to access S3. Developers use Harbor accounts to access projects.** Keep those credentials separate.

For this lab, create a dedicated IAM user on the AWS side and attach the bucket policy from step 1. Allow bucket location, listing and multipart upload listing on the bucket ARN. Allow object reads, writes, deletes, multipart part listing and aborts on the bucket’s `/*` ARN. Use SSE-S3 for this example. A customer-managed KMS key introduces additional permissions.

Create a temporary lab access key for the user and revoke it after the exercise. With an AWS CLI profile configured for that user on the workstation, check access.

```bash
export BUCKET=replace-with-your-lab-bucket
aws --profile harbor-lab s3api get-bucket-location --bucket "$BUCKET"
aws --profile harbor-lab s3 ls "s3://$BUCKET/" --recursive --summarize
```

Record the starting count. Back on the EC2 host, enter the credentials interactively. Keep shell tracing off. Kubernetes Secrets need restricted access, and base64 encoding alone provides no encryption.

```bash
kubectl create namespace harbor
read -rp 'Lab access key ID: ' KEY_ID
read -rsp 'Lab secret access key: ' KEY_SECRET
echo
printf 'REGISTRY_STORAGE_S3_ACCESSKEY=%s\\nREGISTRY_STORAGE_S3_SECRETKEY=%s\\n' \
  "$KEY_ID" "$KEY_SECRET" | kubectl -n harbor create secret generic harbor-s3 --from-env-file=/dev/stdin
unset KEY_ID KEY_SECRET
read -rsp 'Choose a strong Harbor admin password: ' ADMIN_PASSWORD
echo
printf %s "$ADMIN_PASSWORD" | kubectl -n harbor create secret generic harbor-admin \
  --from-file=HARBOR_ADMIN_PASSWORD=/dev/stdin
unset ADMIN_PASSWORD
```

## 4. Install Harbor with Helm

The [Harbor 101 component guide](harbor-101.md) explains the architecture. For this first exercise, focus on three places where state lives.

- **PostgreSQL** holds Harbor metadata such as projects and memberships.
- **Redis** supports caching and background jobs.
- **S3** holds registry content, including image blobs and repository references.

The first two use local persistent volumes here. Trivy and the metrics exporter stay off for this lab.

```bash
cat > harbor-values.yaml <<YAML
externalURL: https://${REGISTRY}
existingSecretAdminPassword: harbor-admin
existingSecretAdminPasswordKey: HARBOR_ADMIN_PASSWORD
expose:
  type: ingress
  tls:
    enabled: true
    certSource: secret
    secret:
      secretName: harbor-tls
  ingress:
    className: n42
    hosts:
      core: ${REGISTRY}
    annotations:
      cert-manager.io/cluster-issuer: letsencrypt-prod
persistence:
  enabled: true
  imageChartStorage:
    type: s3
    disableredirect: false
    s3:
      region: ${REGION}
      bucket: ${BUCKET}
      existingSecret: harbor-s3
      secure: true
      v4auth: true
trivy:
  enabled: false
metrics:
  enabled: false
YAML

helm search repo harbor/harbor --versions | head
helm upgrade --install harbor harbor/harbor -n harbor \
  -f harbor-values.yaml --wait --timeout 15m
helm list -n harbor
kubectl -n harbor get pods,pvc,ingress
kubectl -n harbor wait --for=condition=Ready certificate/harbor-tls --timeout=5m
curl -sS -D - -o /dev/null "https://$REGISTRY/v2/"
```

Record the installed chart version for repeat runs. A **401 Unauthorized** with a Bearer challenge is a useful result here. The client reached the registry over trusted HTTPS and the registry asked for authentication. A certificate error or a 404 points to an earlier problem. Check DNS, the Ingress class and `kubectl -n harbor get challenges` before debugging S3.

Open the HTTPS address and sign in as `admin`. Create a **private** project called `lab`. Create a project robot account with pull and push permissions for the publisher and a second one with pull permission only for the reader. Save their generated names and secrets securely. Use the full robot username when Docker prompts for it.

## 5. Push one image and find it in S3

On the publishing machine, enter the publisher robot credentials when prompted.

```bash
export REGISTRY=registry.example.com
export IMAGE="$REGISTRY/lab/nginx"
docker login "$REGISTRY"
docker pull nginx:alpine
docker tag nginx:alpine "$IMAGE:alpine"
docker push "$IMAGE:alpine"
```

Copy the complete `sha256:…` digest printed by the push. Docker checks which blobs already exist, uploads missing content and publishes the manifest. Harbor shows the artifact under **Projects → lab → nginx**.

From the workstation, inspect the bucket using the lab AWS profile.

```bash
aws --profile harbor-lab s3 ls "s3://$BUCKET/" --recursive --human-readable --summarize
```

My run showed **20 objects and 27.5 MiB**. Your count can change with the upstream tag, architecture, existing blobs and registry version. Here’s how to read the keys.

| Key fragment | What it tells you |
|---|---|
| `blobs/sha256/…/data` | The content stored under a digest. This can be a layer, configuration or manifest. |
| `_manifests/tags/alpine/current/link` | Which manifest the tag currently selects. |
| `_manifests/revisions/…/link` | A manifest revision associated with this repository. |
| `_layers/…/link` | A reference connecting repository content to a blob. |

Find the tag reference and read it without changing the bucket.

```bash
LINK=$(aws --profile harbor-lab s3api list-objects-v2 --bucket "$BUCKET" \
  --query "Contents[?ends_with(Key, '/repositories/lab/nginx/_manifests/tags/alpine/current/link')].Key | [0]" \
  --output text)
if [[ "$LINK" != None && -n "$LINK" ]]; then
  aws --profile harbor-lab s3 cp "s3://$BUCKET/$LINK" -
  echo
fi
```

Compare the value with the push digest before anyone moves the tag. That tiny object answers the opening question. The tag points to a manifest, and the manifest tells Docker which content to fetch. Treat these paths as implementation details. Manage images through Harbor.

### Prove the private pull works

Use a second Docker host with no cached layers, saved Harbor login or AWS credentials. Start with an empty Docker configuration on that machine.

```bash
export REGISTRY=registry.example.com
export IMAGE="$REGISTRY/lab/nginx"
export DIGEST='sha256:replace-with-the-push-digest'
export DOCKER_CONFIG=$(mktemp -d)
docker pull "$IMAGE@$DIGEST"
```

Expect an authorization failure. If it succeeds, check project visibility and credentials before continuing. Now use the read-only robot account.

```bash
docker login "$REGISTRY"
docker pull "$IMAGE@$DIGEST"
docker image inspect "$IMAGE@$DIGEST" --format '{{json .RepoDigests}}'
docker logout "$REGISTRY"
```

The digest should match the published artifact. Pulling by digest removes ambiguity if a tag changes. Using a fresh worker also forces the layer transfer that a warm Docker cache can hide.

## 6. Decide who serves the layers

With `disableredirect: false`, Harbor authorizes the request and the registry can return an HTTP 307 redirect for a blob. Docker follows a short-lived presigned HTTPS URL to S3. The bucket stays private. Anyone holding that URL can use it while valid, so keep it out of screenshots and logs.

With `disableredirect: true`, the registry reads the blob from S3 and streams it to Docker. This works for clients that can reach Harbor but have no route to S3. The registry host now carries the layer traffic.

**A useful troubleshooting clue** is a successful login followed by a stalled layer download. Check the worker’s DNS, firewall and HTTPS access to the regional S3 endpoint. To compare, change only `disableredirect` in the values file, repeat the Helm upgrade with the same chart version and pull from another clean worker. Compare registry access logs for blob GETs, typically 307 versus 200 or 206. A successful Docker pull alone doesn’t establish which path delivered the bytes.

## 7. Clean up the infrastructure

Revoke the robot accounts and log out on the publisher. If you need the lab later, preserve the database, configuration and secrets along with registry storage before teardown.

On the EC2 host, confirm the Kubernetes context is `kind-harbor-lab` before removing it.

```bash
kubectl config current-context
helm uninstall harbor -n harbor
kind delete cluster --name harbor-lab
```

On the AWS side, deactivate and delete the dedicated access key, detach the policy and delete the manually created IAM user. Remove the local lab profile. Use your infrastructure administrator identity to empty **only the disposable lab bucket** after checking its contents. Include old versions and delete markers if versioning was enabled.

```bash
aws sts get-caller-identity
terraform state list
terraform plan -destroy -out=teardown.plan
terraform show teardown.plan
# Apply only after reviewing the account and every planned deletion.
terraform apply teardown.plan
```

Remove any manual DNS record. Verify that the EC2 instance, EBS volumes, allocated public IPs, bucket, policy and lab IAM user are gone. Terraform tracks only resources in its state.

## 8. What did we prove?

| Stage | Evidence |
|---|---|
| Provision and install | A Ready node, bound volumes and a trusted HTTPS endpoint |
| Publish | A push digest and a matching tag reference in the private bucket |
| Authorize | An anonymous pull fails and a read-only robot succeeds |
| Distribute | A clean worker retrieves the artifact by digest without AWS credentials |
| Decommission | AWS inventory confirms removal of both Terraform-managed and manual resources |

The check I’d keep in every registry build is the clean-worker pull. It exercises the same network path a new Kubernetes node needs on its first deployment.

In the next lab, I’ll add Microsoft Entra ID with OIDC, Trivy scanning and monitoring. We’ll use this same image to check who can access it, what vulnerabilities it contains and what operators can observe.
