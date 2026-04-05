#!/usr/bin/env bash
# =============================================================================
#  NetObserv Demo — Deploy Script
#  Deploys the full demo environment on OpenShift with NetObserv Operator.
#
#  Prerequisites:
#    - oc CLI authenticated to an OpenShift 4.16+ cluster
#    - NetObserv Operator installed (network-observability-operator)
#    - cluster-admin or sufficient RBAC to create namespaces and CRDs
#
#  Usage:
#    ./scripts/deploy.sh          # Full deploy
#    ./scripts/deploy.sh --delete # Tear everything down
# =============================================================================

set -euo pipefail

# ── Colors ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

info()    { echo -e "${CYAN}[INFO]${RESET}  $*"; }
success() { echo -e "${GREEN}[OK]${RESET}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${RESET}  $*"; }
error()   { echo -e "${RED}[ERROR]${RESET} $*" >&2; exit 1; }
header()  { echo -e "\n${BOLD}── $* ──────────────────────────────────────────${RESET}"; }

# ── Config ───────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
MANIFESTS="${REPO_DIR}/manifests"
MONITORING="${REPO_DIR}/monitoring"

NETOBSERV_NS="netobserv"
DEMO_NS="demo-app"
BACKEND_NS="backend-ns"

# ── Helpers ──────────────────────────────────────────────────────────────────
check_prerequisites() {
  header "Checking prerequisites"

  command -v oc &>/dev/null || error "'oc' CLI not found. Install it and authenticate to your cluster."

  oc whoami &>/dev/null || error "Not authenticated to any OpenShift cluster. Run 'oc login'."
  info "Authenticated as: $(oc whoami) on $(oc whoami --show-server)"

  # Check NetObserv Operator CRD exists
  if ! oc get crd flowcollectors.flows.netobserv.io &>/dev/null; then
    error "FlowCollector CRD not found. Install the NetObserv Operator first:\n  oc apply -f https://operatorhub.io/install/netobserv-operator.yaml"
  fi
  success "NetObserv Operator CRD found"

  # Check netobserv namespace exists (created by the operator)
  if ! oc get namespace "${NETOBSERV_NS}" &>/dev/null; then
    warn "Namespace '${NETOBSERV_NS}' not found. Creating it..."
    oc create namespace "${NETOBSERV_NS}"
  fi
  success "Namespace '${NETOBSERV_NS}' ready"
}

wait_for_deployment() {
  local ns="$1" name="$2" timeout="${3:-120}"
  info "Waiting for deployment/${name} in ${ns} (timeout: ${timeout}s)..."
  if oc rollout status deployment/"${name}" -n "${ns}" --timeout="${timeout}s" &>/dev/null; then
    success "deployment/${name} is ready"
  else
    warn "deployment/${name} did not become ready within ${timeout}s — continuing anyway"
  fi
}

wait_for_flowcollector() {
  info "Waiting for FlowCollector 'cluster' to reach Ready status..."
  local retries=20
  for i in $(seq 1 ${retries}); do
    local status
    status=$(oc get flowcollector cluster -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "")
    if [[ "${status}" == "True" ]]; then
      success "FlowCollector is Ready"
      return 0
    fi
    echo -n "."
    sleep 10
  done
  echo ""
  warn "FlowCollector did not reach Ready within $((retries * 10))s — check 'oc describe flowcollector cluster'"
}

deploy_dashboard_configmap() {
  info "Injecting Grafana dashboard JSON into ConfigMap..."
  local json_file="${MONITORING}/grafana-dashboard.json"
  local cm_template="${MONITORING}/grafana-dashboard-cm.yaml"
  local tmp_cm
  tmp_cm=$(mktemp)

  # Indent the JSON by 4 spaces for the ConfigMap data block
  local indented_json
  indented_json=$(sed 's/^/    /' "${json_file}")

  # Replace the placeholder in the template
  sed "s|    DASHBOARD_JSON_PLACEHOLDER|${indented_json}|" "${cm_template}" > "${tmp_cm}"

  oc apply -f "${tmp_cm}"
  rm -f "${tmp_cm}"
  success "Grafana dashboard ConfigMap applied"
}

# ── Delete mode ──────────────────────────────────────────────────────────────
delete_all() {
  header "Deleting NetObserv Demo"
  warn "This will remove all demo resources. The FlowCollector 'cluster' will be deleted."
  read -rp "  Are you sure? [y/N]: " confirm
  [[ "${confirm}" =~ ^[Yy]$ ]] || { info "Aborted."; exit 0; }

  info "Deleting FlowCollector..."
  oc delete flowcollector cluster --ignore-not-found

  info "Deleting FlowMetrics..."
  oc delete flowmetric -n "${NETOBSERV_NS}" \
    demo-rtt-per-destination demo-bytes-per-workload \
    demo-packet-drops demo-flows-per-namespace --ignore-not-found

  info "Deleting PrometheusRule..."
  oc delete prometheusrule netobs-demo-alerts -n "${NETOBSERV_NS}" --ignore-not-found

  info "Deleting Grafana dashboard ConfigMap..."
  oc delete configmap netobs-demo-dashboard -n "${NETOBSERV_NS}" --ignore-not-found

  info "Deleting namespaces..."
  oc delete namespace "${DEMO_NS}" --ignore-not-found
  oc delete namespace "${BACKEND_NS}" --ignore-not-found

  success "Demo resources deleted"
  info "Note: The '${NETOBSERV_NS}' namespace and the operator itself were NOT removed."
}

# ── Main deploy ──────────────────────────────────────────────────────────────
deploy_all() {
  echo -e "${BOLD}"
  echo "╔══════════════════════════════════════════════════════════╗"
  echo "║        NetObserv Demo — Deployment                       ║"
  echo "║        OpenShift Network Observability PoC               ║"
  echo "╚══════════════════════════════════════════════════════════╝"
  echo -e "${RESET}"

  check_prerequisites

  # ── 1. Namespaces ──────────────────────────────────────────────────────────
  header "1/6  Namespaces"
  oc apply -f "${MANIFESTS}/00-namespaces.yaml"
  success "Namespaces demo-app and backend-ns created"

  # ── 2. Application services ────────────────────────────────────────────────
  header "2/6  Application services"
  oc apply -f "${MANIFESTS}/01-service-alpha.yaml"
  success "service-alpha deployed (same namespace)"

  oc apply -f "${MANIFESTS}/02-service-blocked.yaml"
  success "service-blocked deployed + NetworkPolicy applied"

  oc apply -f "${MANIFESTS}/03-service-beta.yaml"
  success "service-beta deployed (backend-ns)"

  # ── 3. Traffic generator ───────────────────────────────────────────────────
  header "3/6  Traffic generator"
  oc apply -f "${MANIFESTS}/04-traffic-generator.yaml"
  wait_for_deployment "${DEMO_NS}" "traffic-generator" 90
  success "traffic-generator running"

  # ── 4. FlowCollector ──────────────────────────────────────────────────────
  header "4/6  FlowCollector"
  # Check if a FlowCollector already exists and warn
  if oc get flowcollector cluster &>/dev/null; then
    warn "FlowCollector 'cluster' already exists — applying changes (may restart eBPF agents)"
  fi
  oc apply -f "${MANIFESTS}/05-flowcollector.yaml"
  wait_for_flowcollector

  # ── 5. FlowMetrics ────────────────────────────────────────────────────────
  header "5/6  FlowMetrics (custom Prometheus metrics)"
  oc apply -f "${MANIFESTS}/06-flowmetrics.yaml"
  success "FlowMetrics applied — metrics will appear in Prometheus within ~2 minutes"

  # ── 6. Monitoring (alerts + dashboard) ────────────────────────────────────
  header "6/6  Monitoring — Alerts and Grafana dashboard"
  oc apply -f "${MONITORING}/alertrule.yaml"
  success "PrometheusRule applied (4 alert rules)"

  deploy_dashboard_configmap

  # ── Summary ───────────────────────────────────────────────────────────────
  echo ""
  echo -e "${BOLD}╔══════════════════════════════════════════════════════════╗${RESET}"
  echo -e "${BOLD}║  Deploy complete — Demo is running                       ║${RESET}"
  echo -e "${BOLD}╚══════════════════════════════════════════════════════════╝${RESET}"
  echo ""
  echo -e "  ${CYAN}Traffic generator logs:${RESET}"
  echo "    oc logs -f deployment/traffic-generator -n demo-app"
  echo ""
  echo -e "  ${CYAN}NetObserv console:${RESET}"
  local console_url
  console_url=$(oc whoami --show-console 2>/dev/null || echo "<cluster-console>")
  echo "    ${console_url}/observe/network-traffic"
  echo ""
  echo -e "  ${CYAN}Live flows via CLI (requires oc-netobserv plugin):${RESET}"
  echo "    oc netobserv flows --namespace demo-app"
  echo ""
  echo -e "  ${CYAN}Check active alerts:${RESET}"
  echo "    oc get prometheusrule netobs-demo-alerts -n netobserv"
  echo ""
  echo -e "  ${CYAN}Tear down:${RESET}"
  echo "    ./scripts/deploy.sh --delete"
  echo ""

  # Show traffic-generator output for 10s so the user can see it working
  info "Tailing traffic-generator logs for 10 seconds..."
  timeout 10 oc logs -f deployment/traffic-generator -n demo-app 2>/dev/null || true
  echo ""
}

# ── Entry point ───────────────────────────────────────────────────────────────
case "${1:-}" in
  --delete|-d) delete_all ;;
  --help|-h)
    echo "Usage: $0 [--delete]"
    echo "  (no args)  Deploy the full NetObserv demo"
    echo "  --delete   Tear down all demo resources"
    ;;
  *) deploy_all ;;
esac
