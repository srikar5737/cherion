# Technical Design Document: Multi-Tenant AI Healthcare Platform Evolution

**Author:** Srikar Malothu
**Date:** February 27, 2026
**Status:** Draft
**Scope:** Platform scalability, reliability, and cost optimization for a multi-tenant AI healthcare system on AWS EKS

---

## Executive Summary

This document proposes architectural changes to resolve critical production issues in our multi-tenant AI healthcare platform: CRUD latency spikes caused by workload contention, RDS PostgreSQL saturation at 95% CPU, streaming connection drops during deployments, and a 35% cost increase without proportional throughput gains. The root cause is a lack of workload isolation — the latency-sensitive CRUD API and compute-intensive AI Query Streaming Service compete for the same EKS node resources, share an unprotected database connection path, and are deployed with strategies that ignore long-lived connections. The proposed design introduces workload-aware node isolation, custom metric-driven autoscaling, database connection pooling with read replicas, zero-downtime deployment patterns, and SLO-based observability to achieve sub-200ms CRUD p99 latency, zero dropped streaming connections during deploys, RDS CPU below 60%, and a 25-30% infrastructure cost reduction.

---

## Assumptions Log

To scope this design within the 6-hour timebox, the following architectural assumptions were made:

- **Workload Ratio:** The CRUD API operates at an approximate 80/20 Read/Write ratio, making read-replica offloading highly effective.
- **Infrastructure:** The AWS EKS cluster has sufficient IP space in its VPC to support the transition to Karpenter and multi-node-group deployments.
- **Compliance:** All observability tools (Tempo, Loki, Prometheus) are hosted within the VPC to maintain HIPAA/healthcare data compliance, avoiding third-party SaaS egress for raw clinical logs.
- **Application Logic:** The AI Query service uses an external LLM/Vector provider or hosts its models inside the `g5.2xlarge` pods. The architecture assumes the bottleneck is connection/compute management, not the model weights themselves.

---

## 1. Workload-Aware Autoscaling Strategy

### 1.1 Problem Statement

The current single-node-group EKS architecture schedules CRUD API pods and AI Query pods onto the same nodes. This creates three compounding failures:

- **Resource contention:** AI Query pods consume bursts of CPU and memory during inference, starving co-located CRUD pods and causing latency spikes from a baseline of ~120ms to >1.5s.
- **Premature downscaling:** CPU-based HPA sees average utilization drop after an AI inference burst completes, triggering scale-down while other pods are still processing active streaming connections. Kubernetes terminates pods mid-stream.
- **Cost inefficiency:** Nodes are sized to accommodate AI burst capacity, meaning CRUD workloads run on over-provisioned (and expensive) compute even during off-peak hours. This is the primary driver of the 35% cost increase.

### 1.2 Node Group Isolation Architecture

We split the single EKS cluster into three dedicated Managed Node Groups, each optimized for its workload profile:

| Node Group | Instance Type | Scaling Range | Purpose |
|---|---|---|---|
| `crud-nodes` | `m6i.xlarge` (4 vCPU, 16 GiB) | 2–10 nodes | High-throughput, low-latency CRUD API serving |
| `ai-query-nodes` | `g5.2xlarge` (8 vCPU, 32 GiB, 1 GPU) | 1–8 nodes | GPU-accelerated AI inference with long-lived streams |
| `system-nodes` | `m6i.large` (2 vCPU, 8 GiB) | 2–3 nodes | Cluster services: ingress controllers, monitoring, PgBouncer |

**Workload pinning** is enforced through taints and tolerations, ensuring the Kubernetes scheduler never places AI pods on CRUD nodes or vice versa:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: crud-api
spec:
  template:
    spec:
      tolerations:
        - key: "workload-type"
          operator: "Equal"
          value: "crud"
          effect: "NoSchedule"
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: workload-type
                    operator: In
                    values:
                      - crud
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          whenUnsatisfiable: DoNotSchedule
          labelSelector:
            matchLabels:
              app: crud-api
```

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ai-query-service
spec:
  template:
    spec:
      tolerations:
        - key: "workload-type"
          operator: "Equal"
          value: "ai-query"
          effect: "NoSchedule"
        - key: "nvidia.com/gpu"
          operator: "Exists"
          effect: "NoSchedule"
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: workload-type
                    operator: In
                    values:
                      - ai-query
      containers:
        - name: ai-query
          resources:
            requests:
              cpu: "4"
              memory: 16Gi
              nvidia.com/gpu: 1
            limits:
              cpu: "8"
              memory: 32Gi
              nvidia.com/gpu: 1
```

Node-level taints are applied via the EKS Managed Node Group launch configuration:

```yaml
apiVersion: eksctl.io/v1alpha5
kind: ClusterConfig
metadata:
  name: healthcare-platform
  region: us-east-1
managedNodeGroups:
  - name: crud-nodes
    instanceType: m6i.xlarge
    minSize: 2
    maxSize: 10
    desiredCapacity: 3
    labels:
      workload-type: crud
    taints:
      - key: workload-type
        value: crud
        effect: NoSchedule
  - name: ai-query-nodes
    instanceType: g5.2xlarge
    minSize: 1
    maxSize: 8
    desiredCapacity: 2
    labels:
      workload-type: ai-query
    taints:
      - key: workload-type
        value: ai-query
        effect: NoSchedule
      - key: nvidia.com/gpu
        effect: NoSchedule
  - name: system-nodes
    instanceType: m6i.large
    minSize: 2
    maxSize: 3
    desiredCapacity: 2
    labels:
      workload-type: system
    taints:
      - key: workload-type
        value: system
        effect: NoSchedule
```

### 1.3 Custom Metric-Driven Autoscaling with KEDA

Standard CPU-based HPA is replaced with KEDA (Kubernetes Event-Driven Autoscaling) using workload-appropriate signals:

**CRUD API Scaling — HTTP Request Rate + P99 Latency:**

The CRUD service scales on requests-per-second per pod (throughput saturation) and p99 latency breaching the SLO threshold. This prevents latency degradation before CPU becomes the bottleneck.

```yaml
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata:
  name: crud-api-scaler
  namespace: healthcare
spec:
  scaleTargetRef:
    name: crud-api
  pollingInterval: 15
  cooldownPeriod: 120
  minReplicaCount: 3
  maxReplicaCount: 30
  triggers:
    - type: prometheus
      metadata:
        serverAddress: http://prometheus.monitoring:9090
        metricName: crud_rps_per_pod
        query: |
          sum(rate(http_requests_total{service="crud-api"}[1m]))
          /
          count(kube_pod_info{pod=~"crud-api.*",pod_status="Running"})
        threshold: "150"
    - type: prometheus
      metadata:
        serverAddress: http://prometheus.monitoring:9090
        metricName: crud_p99_latency
        query: |
          histogram_quantile(0.99, sum(rate(http_request_duration_seconds_bucket{service="crud-api"}[2m])) by (le))
        threshold: "0.2"
```

**AI Query Service Scaling — Active Streams + Queue Depth:**

The AI service scales on active concurrent streaming connections and pending query queue depth. Critically, it uses a `terminationGracePeriodSeconds` of 300s and a custom scale-down stabilization window to prevent killing active streams.

```yaml
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata:
  name: ai-query-scaler
  namespace: healthcare
spec:
  scaleTargetRef:
    name: ai-query-service
  pollingInterval: 10
  cooldownPeriod: 300
  minReplicaCount: 2
  maxReplicaCount: 20
  advanced:
    horizontalPodAutoscalerConfig:
      behavior:
        scaleDown:
          stabilizationWindowSeconds: 600
          policies:
            - type: Pods
              value: 1
              periodSeconds: 120
        scaleUp:
          stabilizationWindowSeconds: 0
          policies:
            - type: Percent
              value: 50
              periodSeconds: 30
  triggers:
    - type: prometheus
      metadata:
        serverAddress: http://prometheus.monitoring:9090
        metricName: ai_active_streams
        query: |
          sum(ai_query_active_streams{service="ai-query-service"})
          /
          count(kube_pod_info{pod=~"ai-query.*",pod_status="Running"})
        threshold: "4"
    - type: prometheus
      metadata:
        serverAddress: http://prometheus.monitoring:9090
        metricName: ai_query_queue_depth
        query: |
          sum(ai_query_pending_queue_length{service="ai-query-service"})
        threshold: "10"
```

**Pod Lifecycle Protection for AI Queries:**

A `preStop` hook and extended grace period ensure in-flight streams complete before pod termination:

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ai-query-service
spec:
  template:
    spec:
      terminationGracePeriodSeconds: 300
      containers:
        - name: ai-query
          lifecycle:
            preStop:
              exec:
                command:
                  - /bin/sh
                  - -c
                  - |
                    /app/drain-connections.sh
                    while [ $(curl -s localhost:8080/metrics/active-streams) -gt 0 ]; do
                      sleep 5
                    done
```

**Preventing Runaway Scaling Loops:** To prevent aggressive scale-up loops caused by brief traffic spikes, KEDA is configured with a `stabilizationWindowSeconds` of 600s for scale-down (preventing premature termination of pods running active queries) and 0s for scale-up (allowing instant response to genuine load spikes, throttled by a `periodSeconds: 30` policy that limits scale-up to 50% of current replicas per 30-second window). Hard limits (`maxReplicaCount: 30` for CRUD, `maxReplicaCount: 20` for AI Query) ensure a runaway queue cannot exhaust cluster compute limits or bankrupt the AWS account.

**Handling Burst Traffic:** The AI Query service exhibits burst traffic patterns — sudden spikes in concurrent queries that can 5–10× baseline load within seconds. The combination of KEDA's `stabilizationWindowSeconds: 0` for scale-up (instant pod creation on queue depth spike), Karpenter's sub-minute node provisioning (described below), and the dedicated `ai-query-nodes` node group ensures burst capacity is absorbed without starving CRUD workloads. For the CRUD service, burst absorption is handled at the ingress layer via per-tenant rate limiting (Section 2.5) before it reaches the application, and at the database layer via PgBouncer's connection queue (Section 2.2) which buffers connection demand without rejecting requests.

**Cluster Autoscaler → Karpenter Migration:**

We replace the Kubernetes Cluster Autoscaler with Karpenter for faster node provisioning (seconds vs. minutes) and cost-optimized instance selection:

```yaml
apiVersion: karpenter.sh/v1beta1
kind: NodePool
metadata:
  name: crud-pool
spec:
  template:
    spec:
      requirements:
        - key: workload-type
          operator: In
          values: ["crud"]
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["on-demand", "spot"]
        - key: node.kubernetes.io/instance-type
          operator: In
          values: ["m6i.xlarge", "m6i.2xlarge", "m7i.xlarge"]
      taints:
        - key: workload-type
          value: crud
          effect: NoSchedule
  limits:
    cpu: "80"
    memory: 320Gi
  disruption:
    consolidationPolicy: WhenUnderutilized
    expireAfter: 720h
---
apiVersion: karpenter.sh/v1beta1
kind: NodePool
metadata:
  name: ai-query-pool
spec:
  template:
    spec:
      requirements:
        - key: workload-type
          operator: In
          values: ["ai-query"]
        - key: karpenter.sh/capacity-type
          operator: In
          values: ["on-demand"]
        - key: node.kubernetes.io/instance-type
          operator: In
          values: ["g5.2xlarge", "g5.4xlarge"]
      taints:
        - key: workload-type
          value: ai-query
          effect: NoSchedule
        - key: nvidia.com/gpu
          effect: NoSchedule
  limits:
    cpu: "64"
    memory: 256Gi
    nvidia.com/gpu: "8"
  disruption:
    consolidationPolicy: WhenEmpty
    expireAfter: 720h
```

### 1.4 EKS Node Group Architecture

```mermaid
flowchart LR
    ALB["ALB Ingress"]

    subgraph EKS ["EKS Cluster"]
        direction TB
        subgraph SYS ["System Nodes - m6i.large"]
            KEDA["KEDA"]
            PROM["Prometheus"]
            PGB["PgBouncer"]
        end
        subgraph CRUD ["CRUD Nodes - m6i.xlarge Spot"]
            C1["CRUD Pods x3-30"]
        end
        subgraph AIGRP ["AI Nodes - g5.2xlarge GPU"]
            A1["AI Pods x2-20"]
        end
    end

    KP["Karpenter"]
    RDS[("RDS Primary")]

    ALB -->|"/api"| C1
    ALB -->|"/query"| A1

    KEDA -.->|"RPS + latency"| CRUD
    KEDA -.->|"streams + queue"| AIGRP
    PROM -.->|"scrape"| C1
    PROM -.->|"scrape"| A1

    C1 --> PGB
    A1 --> PGB
    PGB --> RDS

    KP -.->|"Spot m6i"| CRUD
    KP -.->|"OD g5 GPU"| AIGRP
```

### 1.5 Cost Impact Analysis

| Change | Before | After | Savings |
|---|---|---|---|
| CRUD nodes on Spot instances (70% of fleet) | On-Demand m5.2xlarge | Spot m6i.xlarge via Karpenter | ~60% on CRUD compute |
| Right-sized AI nodes (GPU) | CPU-only over-provisioned | GPU-accelerated, fewer nodes needed | ~40% per inference query |
| Karpenter consolidation | Static node count, low utilization | Bin-packing + consolidation | ~20% cluster-wide |
| KEDA cooldown tuning | Aggressive HPA scale-down/up thrashing | Stabilization windows, queue-aware | Fewer wasted node-minutes |
| **Projected total** | **Baseline** | — | **25–30% reduction** |

---

## 2. Database Scalability & Protection

### 2.1 Problem Statement

RDS PostgreSQL CPU at 92–95% is the highest-severity production risk, driven by three compounding factors:

- **Connection storms:** ~4,500 short-lived connections/sec from CRUD pods. Each `fork()` costs ~10ms CPU — connection lifecycle overhead alone accounts for ~35–40% of observed CPU.
- **Read/write contention on a single writer:** All reads (estimated 80/20 read-write ratio) hit the primary alongside writes, amplifying lock contention and checkpoint I/O pressure.
- **Noisy tenant amplification:** A single tenant running a bulk export or unindexed query can saturate the primary, degrading all tenants. No per-tenant throttling exists.

### 2.2 Connection Pooling: PgBouncer over RDS Proxy

**Decision: PgBouncer deployed as a Kubernetes service on `system-nodes`, not AWS RDS Proxy.** The key tradeoffs:

| Criterion | PgBouncer (chosen) | RDS Proxy |
|---|---|---|
| Connection multiplexing | Transaction-mode pooling: hundreds of pod connections multiplex onto ~50 backend connections | Session-mode pinning: prepared statements and SET commands cause pin, defeating multiplexing |
| Latency overhead | <1ms (in-cluster, same VPC subnet) | 5–15ms added per query (proxy hop through AWS managed fleet) |
| Cost | Open-source, runs on existing `system-nodes` | $0.015/vCPU-hour of the associated RDS, ~$200–400/month for our instance class |
| Healthcare compliance | Connection stays entirely within our EKS VPC and security groups | Traffic routes through AWS-managed NAT to proxy fleet, requires additional VPC endpoint configuration |
| Visibility | Full Prometheus metrics via `pgbouncer_exporter` (pool utilization, wait times, server connections) | CloudWatch only, 60s granularity, no per-pool breakdown |
| Prepared statement support | Requires `transaction` mode with `DEALLOCATE ALL` at transaction boundary; application must use unnamed prepared statements | Transparent prepared statement support (but triggers session pinning) |

RDS Proxy's session-pinning on parameterized queries collapses multiplexing to 1:1 — defeating the purpose. PgBouncer in `transaction` mode releases connections at transaction end, maintaining high multiplexing ratios.

**Maintaining high availability:** RDS PostgreSQL runs Multi-AZ with automatic failover. PgBouncer runs as a 2-replica Deployment with cross-AZ `podAntiAffinity` and a PodDisruptionBudget (`minAvailable: 1`). ElastiCache Redis runs in cluster mode with Multi-AZ. No single point of failure exists in the data path.

```yaml
apiVersion: apps/v1
kind: Deployment
metadata:
  name: pgbouncer
  namespace: healthcare
spec:
  replicas: 2
  selector:
    matchLabels:
      app: pgbouncer
  template:
    metadata:
      labels:
        app: pgbouncer
      annotations:
        prometheus.io/scrape: "true"
        prometheus.io/port: "9127"
    spec:
      tolerations:
        - key: "workload-type"
          operator: "Equal"
          value: "system"
          effect: "NoSchedule"
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: workload-type
                    operator: In
                    values:
                      - system
        podAntiAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            - labelSelector:
                matchLabels:
                  app: pgbouncer
              topologyKey: topology.kubernetes.io/zone
      containers:
        - name: pgbouncer
          image: bitnami/pgbouncer:1.22
          ports:
            - containerPort: 6432
              name: pgbouncer
          env:
            - name: PGBOUNCER_DATABASE
              value: "healthcare_db"
            - name: PGBOUNCER_POOL_MODE
              value: "transaction"
            - name: PGBOUNCER_MAX_CLIENT_CONN
              value: "2000"
            - name: PGBOUNCER_DEFAULT_POOL_SIZE
              value: "25"
            - name: PGBOUNCER_RESERVE_POOL_SIZE
              value: "5"
            - name: PGBOUNCER_RESERVE_POOL_TIMEOUT
              value: "3"
            - name: PGBOUNCER_SERVER_IDLE_TIMEOUT
              value: "300"
            - name: PGBOUNCER_SERVER_LIFETIME
              value: "3600"
            - name: PGBOUNCER_QUERY_WAIT_TIMEOUT
              value: "30"
            - name: POSTGRESQL_HOST
              valueFrom:
                secretKeyRef:
                  name: rds-credentials
                  key: writer-endpoint
            - name: POSTGRESQL_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: rds-credentials
                  key: password
          resources:
            requests:
              cpu: 500m
              memory: 256Mi
            limits:
              cpu: "1"
              memory: 512Mi
          readinessProbe:
            tcpSocket:
              port: 6432
            initialDelaySeconds: 5
            periodSeconds: 10
          livenessProbe:
            tcpSocket:
              port: 6432
            initialDelaySeconds: 10
            periodSeconds: 30
        - name: pgbouncer-exporter
          image: prometheuscommunity/pgbouncer-exporter:0.7
          ports:
            - containerPort: 9127
              name: metrics
          env:
            - name: DATABASE_URL
              value: "postgres://stats:@localhost:6432/pgbouncer?sslmode=disable"
---
apiVersion: v1
kind: Service
metadata:
  name: pgbouncer
  namespace: healthcare
spec:
  type: ClusterIP
  selector:
    app: pgbouncer
  ports:
    - port: 5432
      targetPort: 6432
      name: postgres
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: pgbouncer-pdb
  namespace: healthcare
spec:
  minAvailable: 1
  selector:
    matchLabels:
      app: pgbouncer
```

**Connection math before and after:**

| Metric | Before (direct) | After (PgBouncer) |
|---|---|---|
| Pod-to-DB connections at peak | ~4,500 concurrent | ~4,500 client-side (unchanged from pod perspective) |
| Actual PostgreSQL backend connections | ~4,500 | **50** (25 pool_size × 2 replicas) |
| Connection establishment CPU overhead | ~35–40% of RDS CPU | **<2%** (connections are long-lived and reused) |
| Estimated RDS CPU after pooling alone | 92–95% | **55–60%** |

### 2.3 Read Replica Offloading

With connection pooling reducing CPU from ~95% to ~60%, we introduce a read replica to push the primary below 40% and create headroom for tenant growth.

**Architecture:** A single `db.r6g.xlarge` RDS PostgreSQL read replica in a second AZ receives streaming replication from the primary. PgBouncer is configured with two logical databases — one routing to the writer endpoint, one routing to the reader endpoint:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: pgbouncer-config
  namespace: healthcare
data:
  pgbouncer.ini: |
    [databases]
    healthcare_write = host=healthcare-db.cluster-xxxx.us-east-1.rds.amazonaws.com port=5432 dbname=healthcare_db
    healthcare_read = host=healthcare-db.cluster-ro-xxxx.us-east-1.rds.amazonaws.com port=5432 dbname=healthcare_db
```

**Application-level routing** is handled by the CRUD API service using a lightweight read/write-aware data access layer. The service connects to two PgBouncer logical databases:

```python
DATABASES = {
    "writer": "postgresql://app_user:${DB_PASS}@pgbouncer.healthcare:5432/healthcare_write",
    "reader": "postgresql://app_user:${DB_PASS}@pgbouncer.healthcare:5432/healthcare_read",
}

class DatabaseRouter:
    def route(self, operation: str, tenant_id: str) -> str:
        if operation in ("INSERT", "UPDATE", "DELETE"):
            return "writer"
        if self._requires_strong_consistency(tenant_id):
            return "writer"
        return "reader"

    def _requires_strong_consistency(self, tenant_id: str) -> bool:
        last_write = cache.get(f"tenant:{tenant_id}:last_write_ts")
        if last_write and (time.time() - last_write) < 2.0:
            return True
        return False
```

The `_requires_strong_consistency` check routes reads to the primary within a 2-second replication lag window after a write, avoiding stale-read user experiences. After that window, reads safely go to the replica. **Result:** Primary RDS CPU drops from 55–60% (pooling only) to **30–35%** (pooling + replica), with the replica absorbing ~80% of reads at ~25–30% CPU.

### 2.4 Application-Level Caching

A Redis caching layer further reduces read replica load and delivers sub-millisecond responses for hot data:

| Cache Pattern | Key Structure | TTL | Use Case |
|---|---|---|---|
| Patient record by ID | `patient:{tenant}:{id}` | 60s | Repeated lookups during a clinical session |
| List/search results | `list:{tenant}:{hash(query)}` | 30s | Paginated record listings re-fetched on navigation |
| Tenant config/metadata | `config:{tenant}` | 300s | Rate-limit tiers, feature flags, tenant settings |

We deploy **Amazon ElastiCache for Redis** (cluster mode, Multi-AZ) for automatic failover and compliance-aligned uptime. **Cache-aside pattern:**

```python
async def get_patient(tenant_id: str, patient_id: str) -> dict:
    cache_key = f"patient:{tenant_id}:{patient_id}"
    cached = await redis.get(cache_key)
    if cached:
        return json.loads(cached)

    record = await db_reader.fetch_patient(patient_id)
    await redis.setex(cache_key, 60, json.dumps(record))
    return record

async def update_patient(tenant_id: str, patient_id: str, data: dict):
    await db_writer.update_patient(patient_id, data)
    await redis.delete(f"patient:{tenant_id}:{patient_id}")
    cache.set(f"tenant:{tenant_id}:last_write_ts", time.time(), ex=5)
```

Write operations invalidate the cache entry immediately. The `last_write_ts` update feeds the strong-consistency routing in Section 2.3. With a realistic 70–80% cache hit rate, the read replica receives only 20–30% of original read volume, providing substantial headroom for tenant growth.

### 2.5 Tenant-Based Rate Limiting

We implement rate limiting at two layers for defense-in-depth:

**Layer 1 — Ingress-Level Rate Limiting (NGINX):** Per-tenant rate limiting using `X-Tenant-ID` as the rate-limit key, rejecting excess requests before they consume application or database resources.

```yaml
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: healthcare-api-ingress
  namespace: healthcare
  annotations:
    nginx.ingress.kubernetes.io/limit-rps: "100"
    nginx.ingress.kubernetes.io/limit-burst-multiplier: "3"
    nginx.ingress.kubernetes.io/limit-key: "$http_x_tenant_id"
    nginx.ingress.kubernetes.io/limit-status-code: "429"
    nginx.ingress.kubernetes.io/limit-whitelist-cidrs: "10.0.0.0/8"
spec:
  ingressClassName: nginx
  rules:
    - host: api.healthcare-platform.com
      http:
        paths:
          - path: /api
            pathType: Prefix
            backend:
              service:
                name: crud-api
                port:
                  number: 8080
          - path: /query
            pathType: Prefix
            backend:
              service:
                name: ai-query-service
                port:
                  number: 8080
```

**Layer 2 — Application-Level Adaptive Rate Limiting:** Tightens limits dynamically when the system is under stress (RDS CPU > 70% or PgBouncer wait queue growing):

```python
class TenantRateLimiter:
    TIER_LIMITS = {
        "enterprise": {"rps": 200, "burst": 600, "concurrent_queries": 20},
        "standard":   {"rps": 50,  "burst": 150, "concurrent_queries": 5},
        "basic":      {"rps": 10,  "burst": 30,  "concurrent_queries": 2},
    }

    def __init__(self, redis_client, metrics_client):
        self.redis = redis_client
        self.metrics = metrics_client

    async def check_rate_limit(self, tenant_id: str, tier: str) -> bool:
        limits = self.TIER_LIMITS[tier]
        effective_rps = self._apply_backpressure(limits["rps"])

        key = f"ratelimit:{tenant_id}:{int(time.time())}"
        current = await self.redis.incr(key)
        await self.redis.expire(key, 2)

        if current > effective_rps:
            self.metrics.increment("tenant.rate_limited", tags=[f"tenant:{tenant_id}"])
            return False
        return True

    def _apply_backpressure(self, base_rps: int) -> int:
        rds_cpu = self.metrics.gauge("rds.cpu_utilization")
        pgb_wait = self.metrics.gauge("pgbouncer.client_wait_count")

        if rds_cpu > 80 or pgb_wait > 50:
            return int(base_rps * 0.5)
        if rds_cpu > 70 or pgb_wait > 20:
            return int(base_rps * 0.75)
        return base_rps
```

**Tenant rate-limit tiers** are stored in the database and cached in Redis with a 5-minute TTL. This enables the operations team to instantly throttle a misbehaving tenant by updating their tier to `basic` without a deployment.

### 2.6 Query Optimization & Bottleneck Identification

Continuous query optimization is required for long-term database health. We enable `pg_stat_statements` and `auto_explain` on the RDS instance:

| Extension | Configuration | Purpose |
|---|---|---|
| `pg_stat_statements` | `pg_stat_statements.track = all` | Aggregates execution statistics for every distinct query fingerprint |
| `auto_explain` | `auto_explain.log_min_duration = 200ms` | Automatically logs `EXPLAIN ANALYZE` output for any query exceeding 200ms |

Problematic queries are identified by monitoring for three specific anti-patterns:

- **Cache misses (missing indexes):** Queries where `shared_blks_read` is high relative to `shared_blks_hit` in `pg_stat_statements` indicate data being read from disk rather than shared buffers. This typically signals missing or unused indexes. The fix is targeted `CREATE INDEX CONCURRENTLY` on the filtered columns, validated by confirming the `shared_blks_hit` ratio improves above 99%.
- **N+1 query patterns:** Queries with an extremely high `calls` count but individually low `total_exec_time` reveal the classic N+1 pattern — the CRUD API issuing one query per related entity inside a loop instead of a batched `IN(...)` or `JOIN`. These are surfaced by sorting `pg_stat_statements` by `calls DESC` and correlating with application traces to find the offending code path.
- **Sequential scans on large tables:** `auto_explain` output showing `Seq Scan` on tables with >100k rows instead of `Index Scan` indicates missing indexes or queries with non-sargable predicates (e.g., `WHERE LOWER(name) = ...` instead of using a functional index). A weekly automated report flags any query plan containing `Seq Scan` on tables exceeding a configurable row threshold.

A Grafana dashboard sourced from `pg_stat_statements` will display the **top 20 queries by total time**, **top 20 by calls**, and **top 10 by blks_read**, refreshed every 60 seconds, giving the team continuous visibility into query regression.

**Why not partitioning or sharding at this stage:** With 10–20 tenants, the bottleneck is connection overhead and read contention — not data size. Sharding adds significant complexity (cross-shard queries, distributed transactions) premature for current scale. If tenant count exceeds ~100 or datasets exceed 500 GB, we would revisit with PostgreSQL declarative partitioning by `tenant_id` first, then Citus-based sharding. For now, pooling + replicas + caching delivers the required headroom.

### 2.7 Database Architecture Diagram

```mermaid
flowchart TD
    CLIENT(["Tenant Clients"])
    CLIENT --> ALB

    subgraph INGRESS ["Ingress - Rate Limited"]
        ALB["ALB + NGINX 100 RPS/tenant"]
    end

    ALB --> CRUD
    ALB --> AI

    subgraph EKS ["EKS Cluster"]
        subgraph APP ["Application Layer"]
            CRUD["CRUD API Pods"]
            AI["AI Query Pods"]
        end
        subgraph POOL ["Connection Pooling"]
            PGB_W["PgBouncer Writer pool=25"]
            PGB_R["PgBouncer Reader pool=25"]
            REDIS[("Redis Rate Limits")]
        end
    end

    CRUD -->|"writes"| PGB_W
    CRUD -->|"reads"| PGB_R
    AI -->|"reads"| PGB_R
    AI -->|"writes"| PGB_W
    CRUD -.->|"rate check"| REDIS

    subgraph RDS ["AWS RDS"]
        PRIMARY[("Primary Writer")]
        REPLICA[("Read Replica")]
    end

    PGB_W -->|"25 conns"| PRIMARY
    PGB_R -->|"25 conns"| REPLICA
    PRIMARY -.->|"replication"| REPLICA
```

---

## 3. Zero-Downtime Deployment Model

### 3.1 Problem Statement

Enterprise healthcare customers cannot tolerate downtime during business hours. The current rolling deployment strategy causes three failure modes:

- **Dropped streaming connections:** AI Query streams last 30–120s. Default `terminationGracePeriodSeconds` of 30s kills pods mid-stream, forcing clients to re-submit and wasting GPU compute.
- **Schema-deployment coupling:** Pre-deploy migrations can break old pods during canary/rollback, causing 500 errors across all tenants.
- **Manual rollback (5–15 min):** No automated mechanism to detect a bad deployment and revert before it reaches all pods.

### 3.2 Deployment Strategy: Canary with Connection Draining

We adopt a **Canary deployment model** managed by **Argo Rollouts** with **AWS ALB traffic shifting** for the CRUD API and **Istio weighted routing** for the AI Query Streaming Service. The key tradeoffs driving this choice:

- **Canary over Blue/Green:** Blue/Green requires double the running infrastructure during every deployment. Given that AI Query nodes run `g5.2xlarge` GPU instances at ~$1.21/hr each, maintaining an idle blue environment is cost-prohibitive. Canary progressively shifts traffic, keeping the additional cost to a single extra pod during the rollout window.
- **ALB for CRUD, Istio for AI Query:** The CRUD API uses standard HTTP request/response — ALB weighted target groups handle this natively. The AI Query service uses long-lived gRPC/WebSocket streams that require connection-level affinity and graceful drain — Istio's `VirtualService` with `drainDuration` is purpose-built for this.
- **Integration with existing CI/CD pipeline:** ArgoCD and Argo Rollouts operate as the deployment and progressive delivery layer, not a replacement for the existing CI/CD pipeline. The existing pipeline continues to handle build, test, container image creation, and ECR push. ArgoCD watches the Git repository for manifest changes (GitOps model) and triggers the Rollout, making the handoff seamless with no migration of build infrastructure required.

**CRUD API — Argo Rollouts with ALB Canary:**

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Rollout
metadata:
  name: crud-api
  namespace: healthcare
spec:
  replicas: 6
  revisionHistoryLimit: 3
  selector:
    matchLabels:
      app: crud-api
  strategy:
    canary:
      canaryService: crud-api-canary
      stableService: crud-api-stable
      trafficRouting:
        alb:
          ingress: healthcare-api-ingress
          servicePort: 8080
          rootService: crud-api-root
      steps:
        - setWeight: 5
        - pause:
            duration: 2m
        - analysis:
            templates:
              - templateName: crud-canary-analysis
        - setWeight: 25
        - pause:
            duration: 3m
        - analysis:
            templates:
              - templateName: crud-canary-analysis
        - setWeight: 50
        - pause:
            duration: 5m
        - analysis:
            templates:
              - templateName: crud-canary-analysis
        - setWeight: 100
      analysis:
        successfulRunHistoryLimit: 3
        unsuccessfulRunHistoryLimit: 3
      autoPromotionEnabled: false
  template:
    spec:
      tolerations:
        - key: "workload-type"
          operator: "Equal"
          value: "crud"
          effect: "NoSchedule"
      affinity:
        nodeAffinity:
          requiredDuringSchedulingIgnoredDuringExecution:
            nodeSelectorTerms:
              - matchExpressions:
                  - key: workload-type
                    operator: In
                    values:
                      - crud
      containers:
        - name: crud-api
          image: ecr.aws/healthcare/crud-api:v2.4.0
          ports:
            - containerPort: 8080
          readinessProbe:
            httpGet:
              path: /healthz
              port: 8080
            initialDelaySeconds: 5
            periodSeconds: 5
          lifecycle:
            preStop:
              exec:
                command:
                  - /bin/sh
                  - -c
                  - sleep 10
      terminationGracePeriodSeconds: 30
```

**Canary Analysis — Automated SLO Gate:**

Each canary step runs an `AnalysisTemplate` that queries Prometheus. If the canary's error rate or latency exceeds thresholds, Argo Rollouts automatically aborts and rolls back:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: AnalysisTemplate
metadata:
  name: crud-canary-analysis
  namespace: healthcare
spec:
  metrics:
    - name: error-rate
      provider:
        prometheus:
          address: http://prometheus.monitoring:9090
          query: |
            sum(rate(http_requests_total{service="crud-api",rollout_type="canary",status=~"5.."}[2m]))
            /
            sum(rate(http_requests_total{service="crud-api",rollout_type="canary"}[2m]))
      successCondition: result[0] < 0.01
      interval: 30s
      count: 3
      failureLimit: 1
    - name: p99-latency
      provider:
        prometheus:
          address: http://prometheus.monitoring:9090
          query: |
            histogram_quantile(0.99,
              sum(rate(http_request_duration_seconds_bucket{service="crud-api",rollout_type="canary"}[2m])) by (le)
            )
      successCondition: result[0] < 0.25
      interval: 30s
      count: 3
      failureLimit: 1
```

**AI Query Service — Argo Rollouts with Istio and Connection Draining:**

The AI Query service uses Istio weighted routing at the connection level for stream-aware canary deployment:

```yaml
apiVersion: argoproj.io/v1alpha1
kind: Rollout
metadata:
  name: ai-query-service
  namespace: healthcare
spec:
  replicas: 4
  revisionHistoryLimit: 3
  selector:
    matchLabels:
      app: ai-query-service
  strategy:
    canary:
      canaryService: ai-query-canary
      stableService: ai-query-stable
      trafficRouting:
        istio:
          virtualServices:
            - name: ai-query-vsvc
              routes:
                - primary
          destinationRule:
            name: ai-query-destrule
            canarySubsetName: canary
            stableSubsetName: stable
      steps:
        - setWeight: 10
        - pause:
            duration: 5m
        - analysis:
            templates:
              - templateName: ai-query-canary-analysis
        - setWeight: 30
        - pause:
            duration: 5m
        - analysis:
            templates:
              - templateName: ai-query-canary-analysis
        - setWeight: 60
        - pause:
            duration: 10m
        - analysis:
            templates:
              - templateName: ai-query-canary-analysis
        - setWeight: 100
      autoPromotionEnabled: false
  template:
    spec:
      tolerations:
        - key: "workload-type"
          operator: "Equal"
          value: "ai-query"
          effect: "NoSchedule"
        - key: "nvidia.com/gpu"
          operator: "Exists"
          effect: "NoSchedule"
      containers:
        - name: ai-query
          image: ecr.aws/healthcare/ai-query:v3.1.0
          ports:
            - containerPort: 8080
          readinessProbe:
            httpGet:
              path: /healthz
              port: 8080
            initialDelaySeconds: 10
            periodSeconds: 10
          lifecycle:
            preStop:
              exec:
                command:
                  - /bin/sh
                  - -c
                  - |
                    /app/drain-connections.sh
                    while [ $(curl -s localhost:8080/metrics/active-streams) -gt 0 ]; do
                      sleep 5
                    done
      terminationGracePeriodSeconds: 300
```

```yaml
apiVersion: networking.istio.io/v1beta1
kind: VirtualService
metadata:
  name: ai-query-vsvc
  namespace: healthcare
spec:
  hosts:
    - ai-query-service
  http:
    - name: primary
      route:
        - destination:
            host: ai-query-service
            subset: stable
          weight: 100
        - destination:
            host: ai-query-service
            subset: canary
          weight: 0
---
apiVersion: networking.istio.io/v1beta1
kind: DestinationRule
metadata:
  name: ai-query-destrule
  namespace: healthcare
spec:
  host: ai-query-service
  trafficPolicy:
    connectionPool:
      http:
        h2UpgradePolicy: UPGRADE
        maxRequestsPerConnection: 0
    outlierDetection:
      consecutive5xxErrors: 3
      interval: 30s
      baseEjectionTime: 60s
  subsets:
    - name: stable
      labels:
        rollout-type: stable
    - name: canary
      labels:
        rollout-type: canary
```

### 3.3 Safe Schema Migrations: Expand-and-Contract Pattern

During a canary rollout, both old and new application versions run against the same database. The **expand-and-contract** pattern splits every schema change into three independently deployed phases:

| Phase | What happens | Who is running | Database state |
|---|---|---|---|
| **Expand** | Add new columns/tables. Do NOT remove or rename anything. Add triggers or backfill jobs to dual-write. | Old app version (v1) only | Schema has both old and new structures |
| **Migrate app** | Deploy new app version (v2) via canary. v2 writes to new columns. v1 still writes to old columns. Triggers keep both in sync. | v1 (stable) + v2 (canary) simultaneously | Both old and new structures populated |
| **Contract** | After v2 is fully promoted and v1 is gone, drop old columns/triggers in a cleanup migration. | New app version (v2) only | Schema is clean, only new structures remain |

**Concrete Example — Renaming `patient_name` to `patient_full_name`:**

**Step 1: Expand migration (deployed days before the application change):**

```sql
ALTER TABLE patients ADD COLUMN patient_full_name VARCHAR(255);

UPDATE patients SET patient_full_name = patient_name WHERE patient_full_name IS NULL;

CREATE OR REPLACE FUNCTION sync_patient_name() RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'INSERT' OR TG_OP = 'UPDATE' THEN
        IF NEW.patient_full_name IS NULL AND NEW.patient_name IS NOT NULL THEN
            NEW.patient_full_name := NEW.patient_name;
        ELSIF NEW.patient_name IS NULL AND NEW.patient_full_name IS NOT NULL THEN
            NEW.patient_name := NEW.patient_full_name;
        END IF;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_sync_patient_name
    BEFORE INSERT OR UPDATE ON patients
    FOR EACH ROW EXECUTE FUNCTION sync_patient_name();
```

**Step 2: Application canary (v2 reads/writes `patient_full_name`, v1 still reads/writes `patient_name`):**

Both columns are kept in sync by the trigger. The canary (v2) is validated at 5% → 25% → 50% → 100% traffic. At no point does either version encounter a missing column.

**Step 3: Contract migration (deployed after v1 is fully decommissioned):**

```sql
DROP TRIGGER trg_sync_patient_name ON patients;
DROP FUNCTION sync_patient_name();
ALTER TABLE patients DROP COLUMN patient_name;
```

**Migration tooling:** ArgoCD `PreSync` hook ensures the expand Job completes before any application pod is updated:

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: db-migrate-expand
  namespace: healthcare
  annotations:
    argocd.argoproj.io/hook: PreSync
    argocd.argoproj.io/hook-delete-policy: BeforeHookCreation
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      tolerations:
        - key: "workload-type"
          operator: "Equal"
          value: "system"
          effect: "NoSchedule"
      containers:
        - name: migrate
          image: ecr.aws/healthcare/db-migrate:v2.4.0
          command: ["flyway", "migrate"]
          env:
            - name: FLYWAY_URL
              value: "jdbc:postgresql://pgbouncer.healthcare:5432/healthcare_write"
            - name: FLYWAY_USER
              valueFrom:
                secretKeyRef:
                  name: rds-credentials
                  key: migration-user
            - name: FLYWAY_PASSWORD
              valueFrom:
                secretKeyRef:
                  name: rds-credentials
                  key: migration-password
            - name: FLYWAY_BASELINE_ON_MIGRATE
              value: "false"
            - name: FLYWAY_OUT_OF_ORDER
              value: "false"
```

**Contract migrations** use an identical Job structure with `argocd.argoproj.io/hook: PostDelete` annotation and a `flyway migrate -target=contract` command, running only after the Rollout has fully promoted and all old-revision pods are terminated.

### 3.3.1 Service-to-Service API Compatibility

During a staggered canary rollout, stable pods of one service communicate with canary pods of the other. We enforce three rules:

- **Strict API versioning:** All inter-service endpoints use `/api/v1/`, `/api/v2/`. Old versions remain functional for at least one full deployment cycle.
- **Additive-only payload changes:** New fields may be added; existing fields are never removed or renamed in the same release.
- **Consumer-Driven Contract Testing:** [Pact](https://pact.io/)-based contract tests run in CI before any image is pushed to ECR. A contract failure blocks the build, preventing incompatible images from reaching the canary.

### 3.4 Automated Rollback & Blast Radius Containment

**Automated regression detection and rollback:** Argo Rollouts detects regressions automatically via continuous `AnalysisTemplate` queries running at every canary step. If any metric breaches its threshold — indicating a performance or correctness regression in the new version — the rollout is aborted and rolled back without human intervention. For our services, rollback is triggered by:

| Signal | CRUD API threshold | AI Query threshold | Action |
|---|---|---|---|
| Error rate (5xx) | >1% over 2 min | >2% over 2 min | Immediate abort, revert to stable |
| p99 latency | >250ms | >5s | Immediate abort, revert to stable |
| Active stream failures | N/A | >3 stream errors in 1 min | Immediate abort, revert to stable |
| Migration job failure | `PreSync` Job exit code ≠ 0 | Same | ArgoCD blocks sync, no pods updated |

**Rollback mechanics:** Argo Rollouts sets canary weight to 0% and scales canary pods to zero. The stable ReplicaSet remains untouched — rollback is sub-second. Progressive exposure limits blast radius: CRUD starts at 5% (~2-3 tenants), AI Query at 10%, with bake times increasing at each step.

**Schema rollback safety:** The expand-and-contract pattern never removes columns during the canary phase, so an application rollback requires no database rollback — old columns remain and stay in sync via the trigger.

### 3.5 Deployment Flow Diagram

```mermaid
sequenceDiagram
    actor Dev as Developer
    participant Argo as ArgoCD
    participant DB as RDS PostgreSQL
    participant Rollout as Argo Rollouts
    participant Prom as Prometheus
    participant v1 as Stable Pods v1
    participant v2 as Canary Pods v2

    Dev->>Argo: Merge PR triggers sync

    rect rgba(255, 224, 178, 0.3)
        Note over Argo,DB: 1 - Schema Expand
        Argo->>DB: ADD COLUMN + CREATE TRIGGER
        DB-->>Argo: Migration success
    end

    rect rgba(187, 222, 251, 0.3)
        Note over Rollout,v2: 2 - Canary Rollout
        Argo->>Rollout: Begin canary
        Rollout->>v2: Scale up 1 replica
        Rollout->>Rollout: Set traffic to 5 percent
        loop Each canary step
            Prom->>Rollout: Query error rate and p99
            alt Metrics healthy
                Rollout->>Rollout: Advance weight
            else Metrics breached
                Rollout->>v2: Scale to 0
                Rollout->>v1: Restore 100 percent
            end
        end
        Rollout->>v1: Drain via preStop hook
        Rollout->>v2: Promote to 100 percent
    end

    rect rgba(200, 230, 201, 0.3)
        Note over Argo,DB: 3 - Schema Contract
        Dev->>Argo: Trigger contract migration
        Argo->>DB: DROP TRIGGER and DROP COLUMN
    end
```

---

## 4. Observability & Operational Maturity

### 4.1 Problem Statement

The platform lacks instrumentation to detect, diagnose, and resolve incidents before they become tenant-facing. Specific gaps:

- **No distributed tracing:** Engineers correlate timestamps across CloudWatch log groups manually (15–30 min per incident).
- **CPU-only alerting:** A static `RDS CPU > 80%` alarm fires too late and too often, creating alert fatigue.
- **No tenant-level visibility:** All tenants are aggregated; no way to identify a noisy tenant without querying logs.
- **No cost attribution:** The 35% cost increase cannot be attributed to specific workloads or tenants.

### 4.2 Observability Stack Architecture

Unified observability stack on `system-nodes`, built on open-source components with AWS-native integrations:

| Layer | Tool | Purpose |
|---|---|---|
| **Metrics** | Prometheus (via `kube-prometheus-stack` Helm chart) + Grafana | Time-series metrics collection, dashboarding, and alerting |
| **Distributed Tracing** | OpenTelemetry Collector → AWS X-Ray + Grafana Tempo | End-to-end request tracing across CRUD API → PgBouncer → RDS and AI Query → model inference |
| **Logs** | Promtail → Grafana Loki | Structured log aggregation with label-based querying, correlated with traces via `trace_id` |
| **Alerting** | Prometheus Alertmanager with Grafana SLO plugin | SLO-based burn-rate alerts routed to PagerDuty / Slack |
| **Cost** | Kubecost | Per-namespace, per-workload, per-tenant cost attribution and forecasting |

**OpenTelemetry Collector** (DaemonSet) exports traces to both X-Ray (RDS/ALB integration) and Tempo (Grafana correlation):

```yaml
apiVersion: opentelemetry.io/v1beta1
kind: OpenTelemetryCollector
metadata:
  name: otel-collector
  namespace: monitoring
spec:
  mode: daemonset
  config:
    receivers:
      otlp:
        protocols:
          grpc:
            endpoint: 0.0.0.0:4317
          http:
            endpoint: 0.0.0.0:4318
    processors:
      batch:
        timeout: 5s
        send_batch_size: 1024
      attributes:
        actions:
          - key: tenant_id
            from_context: metadata.tenant_id
            action: upsert
          - key: service.name
            action: upsert
      memory_limiter:
        check_interval: 5s
        limit_mib: 512
        spike_limit_mib: 128
    exporters:
      awsxray:
        region: us-east-1
        index_all_attributes: true
      otlp/tempo:
        endpoint: tempo.monitoring:4317
        tls:
          insecure: true
    service:
      pipelines:
        traces:
          receivers: [otlp]
          processors: [memory_limiter, attributes, batch]
          exporters: [awsxray, otlp/tempo]
```

**Application instrumentation** (OpenTelemetry SDK) injects `tenant_id` as a span attribute:

```python
from opentelemetry import trace
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.exporter.otlp.proto.grpc.trace_exporter import OTLPSpanExporter
from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
from opentelemetry.instrumentation.psycopg2 import Psycopg2Instrumentor

provider = TracerProvider()
provider.add_span_processor(
    BatchSpanProcessor(OTLPSpanExporter(endpoint="otel-collector.monitoring:4317"))
)
trace.set_tracer_provider(provider)

FastAPIInstrumentor.instrument_app(app)
Psycopg2Instrumentor().instrument()

tracer = trace.get_tracer(__name__)

@app.middleware("http")
async def tenant_context(request, call_next):
    tenant_id = request.headers.get("X-Tenant-ID", "unknown")
    span = trace.get_current_span()
    span.set_attribute("tenant.id", tenant_id)
    span.set_attribute("tenant.tier", get_tenant_tier(tenant_id))
    response = await call_next(request)
    return response
```

### 4.3 Golden Signals by Service

Each service has distinct failure signatures. We define the four Golden Signals with per-service PromQL queries and thresholds:

#### CRUD API Golden Signals

| Signal | Metric | PromQL | Healthy Threshold |
|---|---|---|---|
| **Latency** | `http_request_duration_seconds` | `histogram_quantile(0.99, sum(rate(http_request_duration_seconds_bucket{service="crud-api"}[5m])) by (le))` | p99 < 200ms |
| **Traffic** | `http_requests_total` | `sum(rate(http_requests_total{service="crud-api"}[1m]))` | Baseline: 2,000–5,000 RPS |
| **Errors** | `http_requests_total{status=~"5.."}` | `sum(rate(http_requests_total{service="crud-api",status=~"5.."}[5m])) / sum(rate(http_requests_total{service="crud-api"}[5m]))` | Error rate < 0.1% |
| **Saturation** | PgBouncer client wait time | `pgbouncer_show_pools_cl_waiting{database="healthcare_write"}` | Wait queue < 10 |

#### AI Query Service Golden Signals

| Signal | Metric | PromQL | Healthy Threshold |
|---|---|---|---|
| **Latency** | `ai_query_duration_seconds` | `histogram_quantile(0.95, sum(rate(ai_query_duration_seconds_bucket{service="ai-query"}[5m])) by (le))` | p95 < 30s |
| **Traffic** | `ai_query_active_streams` | `sum(ai_query_active_streams{service="ai-query"})` | Baseline: 20–80 concurrent |
| **Errors** | `ai_query_stream_errors_total` | `sum(rate(ai_query_stream_errors_total{service="ai-query"}[5m])) / sum(rate(ai_query_streams_started_total{service="ai-query"}[5m]))` | Stream failure rate < 1% |
| **Saturation** | GPU utilization + queue depth | `avg(DCGM_FI_DEV_GPU_UTIL{pod=~"ai-query.*"})` | GPU util < 85%, queue < 10 |

#### Database Golden Signals

| Signal | Metric | Source | Healthy Threshold |
|---|---|---|---|
| **Latency** | Query execution time | `pg_stat_statements` via `postgres_exporter` | p99 < 50ms |
| **Traffic** | Transactions per second | `rate(pg_stat_database_xact_commit[1m])` | Baseline tracked per week |
| **Errors** | Deadlocks + rollbacks | `pg_stat_database_deadlocks` + `pg_stat_database_xact_rollback` | Deadlocks = 0, rollback rate < 0.1% |
| **Saturation** | Connection pool utilization | `pgbouncer_show_pools_sv_active / pgbouncer_show_pools_sv_total` | Pool utilization < 80% |

### 4.4 Tenant-Level Visibility

Every metric, log line, and trace span carries the `tenant_id` label, injected at the application middleware layer (Section 4.2). This enables three critical capabilities:

**Per-tenant Grafana dashboards** use a `$tenant_id` template variable (populated via `label_values(http_requests_total, tenant_id)`) to filter all panels to a single tenant. Each dashboard includes four key panels:

| Panel | PromQL |
|---|---|
| Request Rate | `sum(rate(http_requests_total{tenant_id="$tenant_id"}[5m])) by (service)` |
| P99 Latency | `histogram_quantile(0.99, sum(rate(http_request_duration_seconds_bucket{tenant_id="$tenant_id"}[5m])) by (le, service))` |
| Error Rate | `sum(rate(http_requests_total{tenant_id="$tenant_id", status=~"5.."}[5m])) / sum(rate(http_requests_total{tenant_id="$tenant_id"}[5m]))` |
| DB Query Time | `histogram_quantile(0.99, sum(rate(db_query_duration_seconds_bucket{tenant_id="$tenant_id"}[5m])) by (le))` |

**Noisy tenant detection** — a recording rule ranks tenants by traffic share, alerting when any tenant exceeds 30%:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: tenant-anomaly-rules
  namespace: monitoring
spec:
  groups:
    - name: tenant-anomaly
      interval: 30s
      rules:
        - record: tenant:request_share:ratio
          expr: |
            sum(rate(http_requests_total[5m])) by (tenant_id)
            /
            ignoring(tenant_id) group_left()
            sum(rate(http_requests_total[5m]))
        - alert: NoisyTenantDetected
          expr: tenant:request_share:ratio > 0.30
          for: 2m
          labels:
            severity: warning
            team: platform
          annotations:
            summary: "Tenant {{ $labels.tenant_id }} consuming {{ $value | humanizePercentage }} of total traffic"
            runbook: "https://wiki.internal/runbooks/noisy-tenant"
        - record: tenant:error_rate:ratio
          expr: |
            sum(rate(http_requests_total{status=~"5.."}[5m])) by (tenant_id)
            /
            sum(rate(http_requests_total[5m])) by (tenant_id)
        - alert: TenantElevatedErrorRate
          expr: tenant:error_rate:ratio > 0.05
          for: 3m
          labels:
            severity: warning
            team: platform
          annotations:
            summary: "Tenant {{ $labels.tenant_id }} error rate at {{ $value | humanizePercentage }}"
```

### 4.5 SLO-Based Alerting & Error Budgets

We replace static threshold alerts with **SLO-based burn-rate alerts** using the multi-window, multi-burn-rate method from the Google SRE Workbook:

| Service | SLI | SLO Target | Error Budget (30-day) |
|---|---|---|---|
| CRUD API | Proportion of requests with latency < 200ms and status ≠ 5xx | 99.9% | 43.2 minutes of downtime equivalent |
| AI Query | Proportion of streams completed without error | 99.5% | 3.6 hours of stream failure equivalent |
| Database | Proportion of queries completing in < 50ms | 99.9% | 43.2 minutes of slow queries |

Burn-rate alerts fire only when error budget consumption threatens the monthly SLO:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: slo-burn-rate-alerts
  namespace: monitoring
spec:
  groups:
    - name: crud-api-slo
      rules:
        - record: crud_api:sli_good:rate5m
          expr: |
            sum(rate(http_requests_total{service="crud-api",status!~"5.."}[5m]))
            /
            sum(rate(http_requests_total{service="crud-api"}[5m]))
        - record: crud_api:sli_good:rate1h
          expr: |
            sum(rate(http_requests_total{service="crud-api",status!~"5.."}[1h]))
            /
            sum(rate(http_requests_total{service="crud-api"}[1h]))
        - record: crud_api:sli_good:rate6h
          expr: |
            sum(rate(http_requests_total{service="crud-api",status!~"5.."}[6h]))
            /
            sum(rate(http_requests_total{service="crud-api"}[6h]))
        - alert: CrudApiSLOFastBurn
          expr: |
            (1 - crud_api:sli_good:rate5m) > (14.4 * 0.001)
            and
            (1 - crud_api:sli_good:rate1h) > (14.4 * 0.001)
          for: 2m
          labels:
            severity: critical
            slo: crud-api-availability
          annotations:
            summary: "CRUD API burning error budget at 14.4x rate — SLO breach in <2 hours"
            dashboard: "https://grafana.internal/d/slo-crud"
        - alert: CrudApiSLOSlowBurn
          expr: |
            (1 - crud_api:sli_good:rate1h) > (3 * 0.001)
            and
            (1 - crud_api:sli_good:rate6h) > (3 * 0.001)
          for: 15m
          labels:
            severity: warning
            slo: crud-api-availability
          annotations:
            summary: "CRUD API burning error budget at 3x rate — SLO breach in <10 hours"
            dashboard: "https://grafana.internal/d/slo-crud"
    - name: ai-query-slo
      rules:
        - record: ai_query:sli_good:rate5m
          expr: |
            1 - (
              sum(rate(ai_query_stream_errors_total{service="ai-query"}[5m]))
              /
              sum(rate(ai_query_streams_started_total{service="ai-query"}[5m]))
            )
        - record: ai_query:sli_good:rate1h
          expr: |
            1 - (
              sum(rate(ai_query_stream_errors_total{service="ai-query"}[1h]))
              /
              sum(rate(ai_query_streams_started_total{service="ai-query"}[1h]))
            )
        - alert: AIQuerySLOFastBurn
          expr: |
            (1 - ai_query:sli_good:rate5m) > (14.4 * 0.005)
            and
            (1 - ai_query:sli_good:rate1h) > (14.4 * 0.005)
          for: 2m
          labels:
            severity: critical
            slo: ai-query-availability
          annotations:
            summary: "AI Query burning error budget at 14.4x rate — SLO breach in <2 hours"
            dashboard: "https://grafana.internal/d/slo-aiquery"
```

**Alert fatigue mitigation:** A 2-minute CPU spike that self-resolves consumes <0.01% of the error budget and is invisible to burn-rate alerts. Only sustained degradation that threatens the monthly SLO produces a page — fewer, higher-signal alerts that the on-call trusts.

### 4.6 Capacity Forecasting & Cost Visibility

**Kubecost** provides real-time cost attribution, directly addressing the 35% cost increase:

| Capability | Implementation | Outcome |
|---|---|---|
| **Per-workload cost** | Kubecost tracks CPU, memory, GPU, and storage cost per Deployment/StatefulSet | Attribute cost to `crud-api`, `ai-query-service`, `pgbouncer`, and `monitoring` individually |
| **Per-tenant cost** | Kubecost `allocation` API filtered by the `tenant_id` pod annotation (propagated from the request header) | Bill-back or show-back per tenant for enterprise contract negotiations |
| **Spot savings tracking** | Kubecost compares actual Spot pricing against on-demand baseline | Validate the projected 60% CRUD compute savings from Phase 1 |
| **Capacity forecasting** | Prometheus `predict_linear()` on key saturation metrics | Predict when node groups or RDS need scaling before capacity is exhausted |

Key forecasting recording rules:

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PrometheusRule
metadata:
  name: capacity-forecasting
  namespace: monitoring
spec:
  groups:
    - name: capacity-forecast
      interval: 5m
      rules:
        - record: forecast:rds_storage_full_days
          expr: |
            (rds_free_storage_space_bytes)
            /
            (-1 * deriv(rds_free_storage_space_bytes[7d]))
            / 86400
        - record: forecast:crud_node_saturation_days
          expr: |
            (1 - avg(node_cpu_seconds_total{mode="idle",workload_type="crud"}))
            and
            predict_linear(avg(node_cpu_seconds_total{mode="idle",workload_type="crud"})[7d:1h], 30 * 86400) < 0.15
        - alert: RDSStorageExhaustionForecast
          expr: forecast:rds_storage_full_days < 30
          for: 1h
          labels:
            severity: warning
          annotations:
            summary: "RDS storage projected to be full in {{ $value | humanizeDuration }} days"
        - alert: CrudNodeCapacityForecast
          expr: forecast:crud_node_saturation_days > 0
          for: 6h
          labels:
            severity: warning
          annotations:
            summary: "CRUD node group projected to exceed 85% CPU within 30 days"
```

### 4.6.1 Tying Observability to Platform Operations

This stack directly underpins every operational capability in this document:

- **Scaling:** Prometheus metrics feed KEDA's ScaledObject triggers (Phase 1) — without them, custom autoscaling is impossible.
- **Deployment Safety:** The same metrics feed Argo Rollouts' AnalysisTemplate gates (Phase 3) to auto-abort canary deployments on regression.
- **Incident Response:** Distributed tracing (Tempo/X-Ray) and trace-to-log correlation (Loki) reduce MTTR from 15–30 min to seconds.

### 4.7 Observability Architecture Diagram

```mermaid
flowchart TD
    subgraph APPS ["Application Pods"]
        CRUD["CRUD API"]
        AI["AI Query"]
    end

    subgraph COLLECT ["Collection"]
        OTEL["OTel Collector"]
        PROM["Prometheus"]
    end

    subgraph STORE ["Storage"]
        TEMPO["Tempo Traces"]
        LOKI["Loki Logs"]
        XRAY["AWS X-Ray"]
    end

    subgraph VIZ ["Visualization"]
        GRAFANA["Grafana SLO Dashboards"]
        KUBECOST["Kubecost"]
    end

    subgraph ALERT ["Alerting"]
        AM["Alertmanager"]
        PD["PagerDuty Critical"]
        SLACK["Slack Warning"]
    end

    CRUD -->|"traces"| OTEL
    AI -->|"traces"| OTEL
    CRUD -->|"logs"| LOKI
    AI -->|"logs"| LOKI
    PROM -->|"scrape"| CRUD
    PROM -->|"scrape"| AI

    OTEL --> TEMPO
    OTEL --> XRAY

    GRAFANA --> PROM
    GRAFANA --> LOKI
    GRAFANA --> TEMPO
    KUBECOST --> PROM

    PROM -->|"burn-rate alerts"| AM
    AM --> PD
    AM --> SLACK
```

---

## 5. Security Hardening for Healthcare Compliance

Security is a cross-cutting concern embedded into every architectural decision above. This section consolidates the HIPAA/SOC 2 security posture.

### 5.1 Encryption

| Layer | Mechanism | Configuration |
|---|---|---|
| Data at rest (RDS) | AWS KMS with customer-managed key (CMK) | `StorageEncrypted: true`, annual key rotation |
| Data at rest (ElastiCache) | AWS KMS encryption | `AtRestEncryptionEnabled: true` |
| Data in transit (pod ↔ RDS) | TLS 1.3 enforced via RDS `require_ssl` parameter | `rds.force_ssl = 1` in parameter group |
| Data in transit (pod ↔ pod) | Istio mTLS (STRICT mode) | All inter-service communication encrypted by default |
| Data in transit (client ↔ ALB) | TLS 1.2+ termination at ALB | ACM-managed certificate, HTTP→HTTPS redirect |
| Secrets | AWS Secrets Manager synced to Kubernetes via External Secrets Operator | No plaintext secrets in manifests, ConfigMaps, or environment variables |

### 5.2 Identity & Access Control

**Pod-level IAM** uses IAM Roles for Service Accounts (IRSA) — CRUD pods get RDS/ElastiCache only, AI Query pods get vector DB/inference access, system pods get monitoring permissions. No shared node-level IAM role.

```yaml
apiVersion: v1
kind: ServiceAccount
metadata:
  name: crud-api
  namespace: healthcare
  annotations:
    eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/crud-api-role
```

**Kubernetes RBAC** restricts namespace access: the `healthcare` namespace is accessible only by the platform team, and tenant-specific service accounts cannot cross namespace boundaries.

### 5.3 Network Segmentation

Kubernetes NetworkPolicies enforce micro-segmentation. No workload can reach RDS directly — all traffic flows through PgBouncer:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: crud-api-egress
  namespace: healthcare
spec:
  podSelector:
    matchLabels:
      app: crud-api
  policyTypes:
    - Egress
  egress:
    - to:
        - podSelector:
            matchLabels:
              app: pgbouncer
      ports:
        - port: 5432
    - to:
        - podSelector:
            matchLabels:
              app: redis
      ports:
        - port: 6379
    - to:
        - namespaceSelector:
            matchLabels:
              name: monitoring
      ports:
        - port: 4317
```

### 5.4 Tenant Data Isolation

Tenant isolation via PostgreSQL Row-Level Security (RLS):

```sql
ALTER TABLE patients ENABLE ROW LEVEL SECURITY;

CREATE POLICY tenant_isolation ON patients
    USING (tenant_id = current_setting('app.current_tenant')::uuid);
```

PgBouncer's `connect_query` sets `app.current_tenant` per transaction — PostgreSQL itself enforces the boundary, preventing data leakage even from application bugs.

### 5.5 Audit Logging

All API access is logged (tenant ID, user ID, action, resource, timestamp) to CloudWatch Logs with 7-year retention (HIPAA minimum). Immutable — application IAM roles lack `logs:DeleteLogGroup` permissions.

---

## 6. Incident Scenario Response

### 6.1 Incident Summary

**Date/Time:** 10:30 AM (business hours, peak traffic period)

**Observed Symptoms:**

| Signal | Normal Baseline | Incident Value | Severity |
|---|---|---|---|
| CRUD API p99 latency | ~80ms | **1.8s** (22.5× degradation) | Critical — SLO breached |
| RDS Primary CPU | 30–35% | **92%** | Critical — approaching hard limit |
| AI Query pod count | 4–6 pods | **Scaling rapidly** (KEDA triggered) | Warning — resource contention risk |
| AI Query streams | Completing in 15–30s | **Timing out** | Critical — user-facing failures |
| Tenant traffic | Evenly distributed | **One tenant showing abnormal spike** | Root cause indicator |

### 6.2 First 10 Minutes: Detection, Diagnosis, and Containment

#### Minute 0:00 — Alert Fires

PagerDuty pages the on-call engineer with two simultaneous alerts:

- `CrudApiSLOFastBurn` — CRUD API error budget burning at >14.4× rate (Section 4.5).
- `NoisyTenantDetected` — Tenant `T-4821` consuming 47% of total platform traffic (Section 4.4).

The on-call engineer acknowledges the page and opens the Grafana SLO dashboard.

#### Minute 0:00–2:00 — Signal Triage (Observe)

The engineer checks four dashboards in sequence:

| Dashboard | Key Signals |
|---|---|
| **Tenant Traffic** | `T-4821` generating ~2,400 RPS (48× their ~50 RPS baseline). Pattern is automated — consistent with a bulk export script. |
| **CRUD Golden Signals** | p99 latency 80ms → 1.8s at 10:28. Error rate 4.2%. Spike correlates exactly with `T-4821` traffic ramp. |
| **Database (PgBouncer + RDS)** | `cl_waiting`: **87** (normal <5). Writer pool 25/25 saturated. RDS CPU 92%. 8 long-running sequential scans from `T-4821` on `clinical_records`. |
| **AI Query** | KEDA scaling 4 → 12 pods — not from AI traffic increase, but because DB lookups are blocked behind `T-4821` in the PgBouncer wait queue. Streams timing out before inference begins. |

#### Minute 2:00–3:00 — Hypothesis Formed (Orient)

**Root Cause Hypothesis:** Classic **noisy neighbor** amplified by a shared connection pool. `T-4821`'s bulk export (2,400 RPS) saturates the PgBouncer writer pool (25/25), causing all other tenants' requests to queue (latency 80ms → 1.8s), which triggers secondary KEDA scale-up of AI pods — adding more DB connection demand in a positive feedback loop.

#### Minute 3:00–5:00 — Immediate Containment (Act)

Three containment actions executed in parallel:

**Action 1: Throttle `T-4821`** — downgrade tier to `basic` (10 RPS) via Redis, effective in <1 second:

```bash
redis-cli -h redis.healthcare SET "tenant:T-4821:tier_override" "basic" EX 3600
```

**Action 2: Kill long-running queries** from `T-4821` on the RDS primary:

```sql
SELECT pg_terminate_backend(pid)
FROM pg_stat_activity
WHERE usename = 'app_user'
  AND query LIKE '%clinical_records%'
  AND state = 'active'
  AND now() - query_start > interval '5 seconds'
  AND client_addr IN (
    SELECT DISTINCT client_addr FROM pg_stat_activity
    WHERE application_name LIKE '%T-4821%'
  );
```

**Action 3: Temporarily scale PgBouncer pool** from 25 to 40 connections to absorb the backlog:

```bash
kubectl set env deployment/pgbouncer -n healthcare PGBOUNCER_DEFAULT_POOL_SIZE=40
```

#### Minute 5:00–8:00 — Verification

| Signal | Minute 5 | Minute 8 | Target |
|---|---|---|---|
| `T-4821` RPS | 2,400 → 10 (throttled) | 10 (holding) | < 50 |
| PgBouncer `cl_waiting` | 87 → 34 | 34 → 3 | < 10 |
| RDS Primary CPU | 92% → 71% | 71% → 38% | < 50% |
| CRUD API p99 latency | 1.8s → 620ms | 620ms → 95ms | < 200ms |
| AI Query stream timeouts | Failing | Recovering | 0 failures |
| AI Query pod count | 12 (KEDA scaling down paused by 600s stabilization window) | 12 → 8 (beginning gradual scale-down) | 4–6 |

#### Minute 8:00–10:00 — Stakeholder Communication

The on-call engineer posts an incident update to the `#incidents` Slack channel and updates the status page:

> **[SEV-1] CRUD API Latency Degradation — 10:30 AM**
>
> **Impact:** All tenants experienced elevated CRUD API latency (p99: 1.8s vs 80ms baseline) and AI Query stream timeouts for approximately 8 minutes. No data loss occurred.
>
> **Root Cause:** Tenant T-4821 initiated an automated bulk export generating 48× their normal traffic volume, saturating the database connection pool and causing cascading latency for all tenants.
>
> **Containment:** Tenant T-4821 has been rate-limited. Long-running queries have been terminated. All platform metrics are returning to baseline.
>
> **Status:** Monitoring. Full RCA to follow within 24 hours.

The tenant success team contacts `T-4821` proactively — the export may be legitimate and should be rescheduled to off-peak hours with a dedicated read replica connection.

### 6.3 Post-Incident: Long-Term Corrective Actions

| # | Corrective Action | Maps to Phase | Timeline |
|---|---|---|---|
| 1 | **Per-tenant PgBouncer connection limits.** No single tenant can occupy >30% of pool via `max_db_connections` in `userlist.txt`. | Section 2.2 | Week 1 |
| 2 | **`statement_timeout` per tenant tier.** Standard: 5s, Enterprise: 30s — prevents sequential scans from monopolizing connections. | Section 2.6 | Week 1 |
| 3 | **Add missing index on `clinical_records`.** Run `CREATE INDEX CONCURRENTLY` on columns used by `T-4821`'s export query. | Section 2.6 | Week 1 |
| 4 | **Route bulk exports to read replica.** Dedicated `/api/v1/export/` endpoint routes to `healthcare_read` pool. | Section 2.3 | Week 2 |
| 5 | **Separate PgBouncer pools for CRUD and AI Query.** Independent `default_pool_size` limits prevent cascade. | Section 2.2 | Week 2 |
| 6 | **Lower noisy-tenant alert threshold.** 30% → 20% traffic share, `for` 2m → 1m for earlier warning. | Section 4.4 | Week 1 |
| 7 | **PgBouncer wait queue as KEDA input.** `cl_waiting > 20` prevents adding AI pods when pool is saturated. | Section 1.3 | Week 2 |
| 8 | **Publish RCA and update runbook** with Redis CLI throttle command and query termination SQL. | Operations | Week 1 |

### 6.4 Incident Response Timeline

```mermaid
gantt
    title Incident Response - 10:30 AM Noisy Tenant
    dateFormat HH:mm
    axisFormat %H:%M

    section Diagnosis
    Check tenant dashboard   :active, d1, 10:30, 1min
    Check CRUD signals       :active, d2, after d1, 1min
    Check DB and PgBouncer   :active, d3, after d2, 1min

    section Containment
    Throttle T-4821          :crit, c1, 10:33, 1min
    Kill long queries        :crit, c2, 10:33, 1min
    Scale PgBouncer pool     :crit, c3, 10:34, 1min

    section Recovery
    PgBouncer drains         :done, r1, 10:35, 3min
    RDS CPU normalizes       :done, r2, 10:35, 3min
    CRUD latency restored    :done, r3, 10:36, 2min
    AI streams resume        :done, r4, 10:36, 2min

    section Communication
    Slack update             :comm1, 10:38, 1min
    Status page update       :comm2, 10:39, 1min
    Notify tenant team       :comm3, 10:39, 1min
```

---

## 7. Unified Implementation Roadmap

A single sequenced plan respecting dependencies: observability before KEDA, PgBouncer before read replicas, Argo Rollouts validation before canary go-live.

### Phase A — Foundation (Weeks 1–2): Observability + Connection Pooling

These have zero dependencies on each other and are deployed in parallel. They are prerequisites for everything that follows.

| Week | Workstream | Actions | Success Criteria |
|---|---|---|---|
| 1 | Observability | Deploy `kube-prometheus-stack`, `postgres_exporter`, `pgbouncer_exporter`. Disable legacy CloudWatch CPU alarms. | All Golden Signal metrics scraped and visible in Grafana |
| 1 | Database | Deploy PgBouncer on `system-nodes`. Redirect CRUD and AI Query pods to PgBouncer. | RDS backend connections drop from ~4,500 to ~50. CPU drops to ~55–60% |
| 2 | Observability | Deploy OTel Collector, Tempo, Loki. Instrument both services with `tenant_id` tracing. | End-to-end traces visible in Grafana with tenant filtering |
| 2 | Database | Provision RDS read replica. Deploy ElastiCache Redis. Enable `DatabaseRouter` and cache-aside at 10% read traffic. | Replica lag <100ms. Cache hit rate >50% |

### Phase B — Workload Isolation (Weeks 3–4): Node Groups + Autoscaling

Depends on Phase A: KEDA requires Prometheus metrics to be flowing, and Karpenter node pools need PgBouncer already handling connections.

| Week | Workstream | Actions | Success Criteria |
|---|---|---|---|
| 3 | Compute | Deploy Karpenter. Create `crud-pool`, `ai-query-pool`, `system-nodes` NodePools with taints. Deploy KEDA ScaledObjects in dry-run mode. | Karpenter provisions nodes in <60s. KEDA metrics queries return valid data |
| 3 | Database | Ramp read replica traffic to 50%. Deploy ingress-level rate limiting (shadow mode). | Primary CPU drops to ~35%. No rate-limit false positives in shadow logs |
| 4 | Compute | Cordon old node group. Migrate CRUD pods to `crud-nodes`, AI pods to `ai-query-nodes`. Enable KEDA actuation. Remove legacy HPA and Cluster Autoscaler. | Zero pod scheduling on wrong node group. KEDA scales correctly on RPS/streams |
| 4 | Database | Ramp read replica to 80%. Switch rate limiter to enforcement mode. Enable cache-aside for all CRUD reads. | Primary CPU stable at 30–35%. Cache hit rate >70% |

### Phase C — Deployment Safety (Weeks 5–6): Canary + Schema Migrations

Depends on Phase B: Argo Rollouts' AnalysisTemplates query Prometheus metrics that must be stable, and Istio traffic routing requires workloads on their dedicated node groups.

| Week | Workstream | Actions | Success Criteria |
|---|---|---|---|
| 5 | Deployment | Install Argo Rollouts + Istio. Convert CRUD Deployment to Rollout (single step at 100%). Add AnalysisTemplates. | Rollout resource swap validated. Analysis queries return data |
| 5 | Security | Deploy NetworkPolicies, IRSA service accounts, External Secrets Operator. Enable Istio mTLS STRICT mode. | No cross-workload network access. Secrets synced from Secrets Manager |
| 6 | Deployment | Enable progressive canary for CRUD (5%→25%→50%→100%). Convert AI Query to Rollout with Istio routing. Validate preStop drain with no-op deploy. | Zero stream drops during test deployment. Automatic rollback fires on injected error spike |
| 6 | Deployment | Implement Flyway expand-and-contract workflow with ArgoCD hooks. Run rehearsal schema migration in staging. | PreSync job completes before pod update. Contract job runs only after full promotion |

### Phase D — Hardening (Weeks 7–8): SLOs + Cost + Audit

Depends on Phase C: SLO burn-rate alerts need stable metric baselines established over Phases A–C, and Kubecost needs workloads on their final node groups for accurate attribution.

| Week | Workstream | Actions | Success Criteria |
|---|---|---|---|
| 7 | Observability | Deploy SLO recording rules and burn-rate alerts in shadow mode. Deploy Kubecost. Build per-tenant dashboards. | Shadow alerts fire to `#slo-shadow` Slack. Kubecost shows per-workload cost |
| 7 | Security | Enable PostgreSQL RLS. Configure audit logging with 7-year retention. Deploy Pact contract tests in CI. | Tenant isolation verified. Audit trail immutable |
| 8 | Observability | Promote burn-rate alerts to PagerDuty. Decommission all static threshold alerts. Tune noisy-tenant detection thresholds. | Alert volume drops >80%. On-call trusts alerts |
| 8 | Operations | Publish runbooks for noisy-tenant throttling, query termination, PgBouncer scaling. Conduct tabletop incident drill using Section 6 scenario. | Team completes drill within 10 minutes. All runbook commands validated |

### Projected Outcomes After Week 8

| Metric | Before | After | Improvement |
|---|---|---|---|
| CRUD API p99 latency | 80ms baseline, 1.8s spikes | <200ms sustained (SLO: 99.9%) | Spikes eliminated |
| RDS Primary CPU | 85–95% | 30–35% | ~60% reduction |
| Streaming drops during deploy | Frequent | Zero | Connection draining + canary |
| Infrastructure cost | Baseline + 35% spike | 25–30% below original baseline | Spot + GPU right-sizing + Karpenter |
| Mean Time to Detection | 15–30 min (manual log correlation) | <2 min (SLO burn-rate alert) | 10x faster |
| Mean Time to Resolution | 30–60 min (manual rollback) | <10 min (automated containment) | 5x faster |
| Deployment rollback | Manual, 5–15 min | Automated, sub-second | Argo Rollouts canary abort |
| Tenant isolation | None | Rate limiting + RLS + NetworkPolicy | Defense-in-depth |

---
