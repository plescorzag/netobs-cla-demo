# NetObserv Demo

Proof-of-concept application for demonstrating the **Network Observability Operator** (NetObserv) on OpenShift Container Platform 4.16+.

The demo deploys a traffic generator built on Red Hat UBI9 images that deliberately produces six distinct network traffic patterns, each designed to exercise a different NetObserv capability.

---

## Traffic scenarios

| Scenario | Target | What NetObserv shows |
|---|---|---|
| External — normal latency | `httpbin.org` | Baseline RTT ~100–300 ms |
| External — high latency | `httpstat.us?sleep=3000` | RTT spike >3 s, triggers alert |
| External — DNS failure | `nonexistent.invalid` | NXDOMAIN, no TCP flow established |
| Internal — same namespace | `service-alpha.demo-app` | Intra-namespace flow in topology |
| Internal — cross-namespace | `service-beta.backend-ns` | Cross-NS flow, clearly visible in topology |
| Internal — blocked by NetPol | `service-blocked.demo-app` | `PacketDrop` with cause `POLICY_DENY` |

---

## Architecture

```
┌─────────────────────────── namespace: demo-app ──────────────────────────────┐
│                                                                                │
│   ┌─────────────────────┐          ┌──────────────┐    ┌───────────────────┐  │
│   │  traffic-generator  │ ──OK───▶ │ service-alpha│    │  service-blocked  │  │
│   │   UBI9 / Python 311 │ ──✗────▶ │ UBI9 / Nginx │    │  UBI9 / Nginx     │  │
│   └─────────┬───────────┘          └──────────────┘    │  [NetworkPolicy]  │  │
│             │                                           └───────────────────┘  │
└─────────────┼──────────────────────────────────────────────────────────────────┘
              │  cross-namespace
┌─────────────┼────────── namespace: backend-ns ──────────────────────────────────┐
│             ▼                                                                    │
│   ┌──────────────────┐                                                           │
│   │   service-beta   │                                                           │
│   │  UBI9 / Nginx    │                                                           │
│   └──────────────────┘                                                           │
└──────────────────────────────────────────────────────────────────────────────────┘

              │  external egress
              ▼
     ┌────────────────────────────────────────────┐
     │  httpbin.org         (normal RTT)          │
     │  httpstat.us/200?sleep=3000  (high RTT)    │
     │  nonexistent.invalid  (NXDOMAIN)           │
     └────────────────────────────────────────────┘
```

---

## Repository layout

```
netobs-demo/
├── manifests/
│   ├── 00-namespaces.yaml          # demo-app and backend-ns
│   ├── 01-service-alpha.yaml       # Nginx — same namespace
│   ├── 02-service-blocked.yaml     # Nginx + NetworkPolicy
│   ├── 03-service-beta.yaml        # Nginx — cross-namespace
│   ├── 04-traffic-generator.yaml   # Python traffic engine + ConfigMap
│   ├── 05-flowcollector.yaml       # NetObserv FlowCollector (no Loki)
│   └── 06-flowmetrics.yaml         # Custom Prometheus metrics (4 FlowMetrics)
├── monitoring/
│   ├── alertrule.yaml              # PrometheusRule — 4 alert rules
│   ├── grafana-dashboard.json      # Grafana dashboard (import manually or via CM)
│   └── grafana-dashboard-cm.yaml   # ConfigMap for auto-provisioning
└── scripts/
    └── deploy.sh                   # One-shot deploy / delete script
```

---

## Prerequisites

| Requirement | Version |
|---|---|
| OpenShift Container Platform | 4.16 or later |
| NetObserv Operator | 1.9 or later (installed from OperatorHub) |
| `oc` CLI | Matching your cluster version |
| Cluster role | `cluster-admin` or equivalent |

The demo runs **without Loki**. All observability is provided through Prometheus metrics exposed by the FlowCollector eBPF agent.

### Install NetObserv Operator (if not already installed)

In the OpenShift console: **Operators → OperatorHub → search "Network Observability"** → Install with default settings.

Or via CLI:

```bash
cat <<EOF | oc apply -f -
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: network-observability-operator
  namespace: openshift-operators
spec:
  channel: stable
  name: network-observability-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF
```

---

## Quick start

```bash
# Clone the repository
git clone https://github.com/your-org/netobs-demo.git
cd netobs-demo

# Deploy everything in one command
./scripts/deploy.sh
```

The script will:

1. Validate prerequisites (oc login, NetObserv CRD present)
2. Create namespaces `demo-app` and `backend-ns`
3. Deploy `service-alpha`, `service-blocked` (+ NetworkPolicy), and `service-beta`
4. Deploy the `traffic-generator` pod
5. Apply the `FlowCollector` with eBPF features `PacketDrop`, `FlowRTT`, and `PacketTranslation`
6. Apply 4 custom `FlowMetric` resources
7. Apply the `PrometheusRule` with 4 alert rules
8. Inject the Grafana dashboard ConfigMap

### Tear down

```bash
./scripts/deploy.sh --delete
```

---

## Observing the demo

### Traffic generator logs

```bash
oc logs -f deployment/traffic-generator -n demo-app
```

Expected output:

```
[OK     ]  external_normal               HTTP 200  RTT 210ms
[OK     ]  external_high_latency         HTTP 200  RTT 3045ms
[ERROR  ]  external_nxdomain             <urlopen error [Errno -2]...>  12ms
[OK     ]  internal_same_ns              HTTP 200  RTT 4ms
[OK     ]  internal_cross_ns             HTTP 200  RTT 6ms
[ERROR  ]  internal_blocked              <urlopen error timed out>  10002ms
```

### NetObserv console

Navigate to **Observe → Network Traffic** in the OpenShift console.

- **Overview tab**: Traffic volume, RTT gauges, and packet drop counters per workload
- **Topology tab**: Visual graph of flows — cross-namespace arrows clearly show `demo-app → backend-ns`
- **Traffic Flows tab** (requires Loki): Raw flow table with per-connection RTT and drop cause

Use the built-in quick filters (applied by `05-flowcollector.yaml`):

| Filter | Shows |
|---|---|
| Traffic Generator (all) | All flows originating from the generator |
| Cross-namespace only | Flows from `demo-app` → `backend-ns` |
| Packet drops (NetPol) | Flows destined to `service-blocked` |
| External egress | Flows leaving the cluster |

### NetObserv CLI (real-time)

Requires the `oc-netobserv` plugin. Install it from the [NetObserv releases page](https://github.com/netobserv/network-observability-cli/releases).

```bash
# Live flow table filtered to demo-app
oc netobserv flows --namespace demo-app

# Packet drops only
oc netobserv flows --namespace demo-app --filter "PktDropLatestDropCause=POLICY_DENY"

# RTT metrics in terminal
oc netobserv metrics --namespace demo-app
```

---

## Grafana dashboard

The dashboard (`monitoring/grafana-dashboard.json`) contains four panels:

| Panel | Type | What it shows |
|---|---|---|
| Bytes/s by workload pair | Time series | Traffic volume per src→dst pair |
| Flows by destination namespace | Pie chart | Distribution of flows per namespace |
| RTT p50/p95 per destination | Time series | Latency over time — high-latency target is clearly visible |
| Current p95 RTT — external | Gauge | Real-time RTT gauge with red threshold at 2 s |
| Packet drops/s by cause | Time series | `POLICY_DENY` drops spike every cycle |
| Total drops by NetworkPolicy | Stat | Cumulative drop count (last 5 min) |
| Flow rate — namespace topology | Time series | Cross-namespace flows over time |

### Importing the dashboard

**Option A — manual import** (works with any Grafana):

1. Open Grafana → **Dashboards → Import**
2. Upload `monitoring/grafana-dashboard.json`
3. Select your Prometheus datasource

**Option B — auto-provisioning** (requires Grafana Operator with sidecar):

The deploy script automatically applies `monitoring/grafana-dashboard-cm.yaml` (ConfigMap with label `grafana_dashboard: "1"`). The Grafana sidecar picks it up within ~30 seconds.

---

## Alert rules

Four `PrometheusRule` alerts are deployed to the `netobserv` namespace:

| Alert | Severity | Condition |
|---|---|---|
| `NetObsDemoHighExternalRTT` | warning | p95 RTT to any external target > 2 s for 1 min |
| `NetObsDemoNetPolDrops` | info | Any `POLICY_DENY` drops to `service-blocked` in 5 min |
| `NetObsDemoCrossNamespaceFlow` | info | Any flows from `demo-app` → `backend-ns` detected |
| `NetObsDemoGeneratorSilent` | warning | No bytes from `traffic-generator` for 3 min |

View active alerts:

```bash
oc get prometheusrule netobs-demo-alerts -n netobserv -o yaml
```

In the console: **Observe → Alerting → Alerting rules** and filter by label `demo=netobs`.

---

## FlowCollector configuration notes

The `FlowCollector` in this demo runs with `loki.enable: false` (Prometheus-only mode) and three eBPF features:

- **`PacketDrop`** — exposes kernel-level packet drop events with the drop cause. The `NetworkPolicy` on `service-blocked` produces `POLICY_DENY` drops visible within seconds.
- **`FlowRTT`** — measures TCP round-trip time at the kernel level. The `httpstat.us` target introduces a 3-second delay that stands out immediately on the RTT panel.
- **`PacketTranslation`** — resolves `ClusterIP` addresses to the actual backend pod IP, giving full visibility into which pod served each request.

Sampling is set to `1` (every packet) which is appropriate for demos and small clusters. For production, raise it to `50`–`100`.

> **Known issue (OCP 4.20 / NetObserv 1.11):** DNS graphs in the Overview tab are unavailable when Loki is disabled. To see DNS tracking, set `spec.loki.enable: true` and configure Loki storage.

---

## Images used

All workloads use official Red Hat Universal Base Images from the Red Hat Container Catalog — no third-party registries required.

| Workload | Image |
|---|---|
| `traffic-generator` | `registry.access.redhat.com/ubi9/python-311:latest` |
| `service-alpha` | `registry.access.redhat.com/ubi9/nginx-122:latest` |
| `service-blocked` | `registry.access.redhat.com/ubi9/nginx-122:latest` |
| `service-beta` | `registry.access.redhat.com/ubi9/nginx-122:latest` |

---

## Troubleshooting

**FlowCollector not reaching Ready:**

```bash
oc describe flowcollector cluster
oc get pods -n netobserv
oc get pods -n netobserv-privileged  # eBPF agent daemonset
```

**Metrics not appearing in Prometheus:**

```bash
# Check FlowMetrics were accepted
oc get flowmetric -n netobserv

# Verify the processor is running
oc logs -n netobserv -l app=flowlogs-pipeline --tail=50
```

**Traffic generator not producing flows:**

```bash
oc describe pod -l app=traffic-generator -n demo-app
oc logs deployment/traffic-generator -n demo-app
```

**Drops not visible (PacketDrop):**

Ensure `privileged: true` is set in the FlowCollector eBPF spec. Without it, the kernel drop hooks are not available.

---

## License

Apache 2.0 — see [LICENSE](LICENSE).
