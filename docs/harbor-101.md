# Harbor 101: What happens when you pull a container image?

Published: 2026-12-25

You run `docker pull` against Harbor. Who checks your permissions, where does the image live, and why might the layers arrive directly from Amazon S3?

I’ll trace that request through the components of the Harbor Helm chart. My lab runs on kind with N42 Ingress, cert-manager and a private S3 bucket. The diagrams also show where optional scanning and monitoring fit.

## 1. Complete Harbor architecture
<img width="3490" height="5880" alt="Harbor components and external dependencies" src="https://github.com/user-attachments/assets/107178ca-f43a-44df-8671-d6c4838f4a60" />


This is a logical architecture showing component dependencies, optional integrations and the direct S3 download path.

---

## 2. Components deployed by the Harbor Helm chart

| Component | Kubernetes resource | Responsibility | Lab status |
|---|---|---|---|
| Harbor Portal | Deployment | Web interface | Enabled |
| Harbor Core | Deployment | API, authentication, authorization, policies | Enabled |
| Registry | Deployment | OCI artifact storage and distribution | Enabled |
| Registry Controller | Sidecar container | Registry management operations | Enabled |
| Jobservice | Deployment | Asynchronous background tasks | Enabled |
| PostgreSQL | StatefulSet | Persistent application metadata | Enabled |
| Redis | StatefulSet | Caching and job queues | Enabled |
| Trivy | StatefulSet | Vulnerability scanning | Disabled |
| Harbor Exporter | Deployment | Harbor-specific metrics | Disabled |
| NGINX | Deployment | Reverse proxy for applicable exposure modes | Not deployed in this lab |
| Ingress | Ingress resource | External HTTP routing | Enabled |

### External dependencies

These are provisioned separately from the Harbor Helm chart.

| Component | Purpose |
|---|---|
| N42 Gateway | Ingress controller and TLS termination |
| cert-manager | Certificate issuance and renewal |
| Amazon S3 | Object storage |
| AWS IAM | S3 authentication and authorization |
| Prometheus | Metrics collection |
| Grafana | Visualization |
| Alertmanager | Alert routing |

---

## 3. Harbor Core — Central orchestration component

Harbor Core is responsible for most of Harbor's application logic.
<img width="1628" height="2552" alt="Harbor Core authentication and policy responsibilities" src="https://github.com/user-attachments/assets/0b64d4b9-0b23-449f-8698-9cac8146e289" />


### Responsibilities

- User authentication
- Project-level access control
- Robot accounts
- Token generation
- Repository management
- Artifact metadata
- Replication policies
- Retention policies
- Vulnerability management
- Storage quotas
- Webhook management

Core coordinates these operations with the other Harbor components.

---

## 4. Registry and Registry Controller

These two components run inside the **same Kubernetes pod**.
<img width="1194" height="1386" alt="Registry and registry controller interactions" src="https://github.com/user-attachments/assets/533762e6-9f1d-42a5-a310-bdcabde1e02c" />


| Feature | Registry | Registry Controller |
|---|---|---|
| Docker push | ✅ | |
| Docker pull | ✅ | |
| Blob storage | ✅ | |
| Manifest management | ✅ | |
| S3 storage driver | ✅ | Uses storage configuration |
| Garbage collection orchestration | | ✅ |
| Registry configuration management | | ✅ |
| Registry management API | | ✅ |

This explains why the registry pod typically displays:

```text
reg-harbor-registry-xxxxx    2/2    Running
```

Two containers are running within the same pod.

---

## 5. PostgreSQL vs Redis vs S3

These three storage systems serve different purposes.
<img width="6112" height="722" alt="Data stored in PostgreSQL, Redis and S3" src="https://github.com/user-attachments/assets/7b99c218-cab5-4d52-87fc-56045e064058" />


| Characteristic | PostgreSQL | Redis | Amazon S3 |
|---|---|---|---|
| Application metadata | Yes | Cached | No |
| User accounts | Yes | No | No |
| Image layers | No | No | Yes |
| Registry manifests | Metadata references | Cache | Yes |
| Job queue | Execution records | Yes | No |
| Vulnerability reports | Yes | Temporary scan state | No |
| Storage growth | Moderate | Workload-dependent | High |
| Backup importance | Critical | Workload-dependent | Critical |

**Backing up S3 alone is insufficient to fully recover Harbor.** PostgreSQL, configuration and cryptographic secrets must also be preserved.

---

## 6. Jobservice — Background processing

Jobservice executes long-running operations asynchronously.
<img width="3746" height="1024" alt="Background jobs handled by Jobservice" src="https://github.com/user-attachments/assets/36c4f1e6-cb50-428a-bc2f-41483d95ad81" />


The workers shown are logical job types, not separate Kubernetes deployments.

### Common background jobs

- Artifact replication
- Garbage collection
- Tag retention
- Vulnerability scanning
- Webhook delivery
- Scheduled maintenance

Jobservice can be scaled independently by adjusting replicas and worker concurrency.

---

## 7. Trivy — Vulnerability scanning

I disabled Trivy to keep memory use down in this lab. Here’s how scanning fits into a larger deployment.
<img width="3552" height="2066" alt="Trivy vulnerability scanning workflow" src="https://github.com/user-attachments/assets/9c48a188-069a-422e-bc17-d42bc6d69b9c" />


### Enable Trivy

```yaml
trivy:
  enabled: true

  replicas: 1

  resources:
    requests:
      cpu: 200m
      memory: 512Mi
    limits:
      cpu: "1"
      memory: 2Gi
```

These are illustrative starting values. Actual requirements depend on image sizes, database size and scan concurrency.

Trivy also needs access to vulnerability database sources unless configured for offline operation.

---

## 8. Monitoring — Prometheus and Grafana

Harbor provides native Prometheus-compatible metrics across several components.

<img width="1702" height="1838" alt="Harbor metrics collection and visualization" src="https://github.com/user-attachments/assets/8561c6c6-5067-40fc-a0c1-d5c567572908" />


### Enable Harbor metrics

```yaml
metrics:
  enabled: true

  serviceMonitor:
    enabled: true
```

Enabling `serviceMonitor` requires the corresponding Prometheus Operator CRDs.

Prometheus, Grafana and Alertmanager need to be installed separately.

### Recommended monitoring metrics

| Component | What to monitor |
|---|---|
| Harbor Core | API latency, request rate, authentication errors |
| Registry | Blob requests, response latency, HTTP errors |
| Jobservice | Queue depth, failed jobs, running workers |
| Harbor Exporter | Projects, artifacts, quotas and repository statistics |
| PostgreSQL | Connections, storage, query performance |
| Redis | Memory usage, evictions, connected clients |
| Trivy | Scan duration, failures, vulnerability database freshness |
| S3 | GET and PUT requests, transferred bytes, errors |
| N42 Gateway | Request rate, latency, bandwidth, HTTP errors |
| Kubernetes | CPU, memory, restarts, PVC utilization |

Some of these require additional exporters, Kubernetes monitoring or AWS CloudWatch metrics.

### Important monitoring consideration for S3 downloads

When `disableredirect: false`, image layer data bypasses Harbor after the redirect.

Therefore, Harbor and Ingress network metrics alone will not represent total image distribution bandwidth. You should correlate them with S3 request and transfer metrics.

---

## 9. End-to-end image pull sequence

Harbor Core checks project permissions and issues a scoped token. The registry validates the token and serves the manifest. For a layer request, the registry can return a temporary redirect to a presigned S3 URL or stream the bytes through Harbor. Only the first path requires the client to reach S3.

<img width="3356" height="3518" alt="Image pull through Harbor or directly from S3" src="https://github.com/user-attachments/assets/7ffd5ccf-f32a-41ed-8361-8a724b609273" />


---

## 10. Component scaling strategy

For a production Harbor deployment, each component has a different scaling characteristic.

| Component | Primary scaling constraint | Scaling approach |
|---|---|---|
| Portal | UI requests | Horizontal |
| Core | Authentication and API throughput | Horizontal |
| Registry | Concurrent push/pull and bandwidth | Horizontal |
| Registryctl | Registry management | Scales with registry pod |
| Jobservice | Queue depth and background jobs | Horizontal and worker tuning |
| Trivy | CPU, memory and scan concurrency | Additional replicas and resources |
| PostgreSQL | Transactions, connections and IOPS | External HA database |
| Redis | Memory, latency and queue workload | External HA Redis |
| S3 | Request throughput and transfer volume | AWS-managed scaling |
| Exporter | Metrics collection | Usually limited replicas |
| Ingress | Connections, TLS and throughput | Horizontal or multiple nodes |

---

## 11. Harbor architecture by responsibility

<img width="1822" height="2198" alt="Harbor services grouped by responsibility" src="https://github.com/user-attachments/assets/7834c40b-525c-4049-8b59-7e640a30f69f" />


This last diagram is a conceptual grouping. Authentication, token issuance and policy management are functions within Harbor Core.

**The key architectural distinction is that Harbor Core manages access and application logic, Registry manages artifact distribution, Jobservice executes asynchronous operations, and S3 provides scalable artifact persistence.**

### References

- [Harbor Helm Chart](https://github.com/goharbor/harbor-helm)
- [Harbor Helm configuration values](https://github.com/goharbor/harbor-helm/blob/main/values.yaml)
- [Harbor architecture](https://github.com/goharbor/harbor/wiki/Architecture-Overview-of-Harbor)
- [Distribution S3 storage driver](https://distribution.github.io/distribution/storage-drivers/s3/)
