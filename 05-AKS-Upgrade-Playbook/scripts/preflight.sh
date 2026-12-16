#!/usr/bin/env bash
# AKS upgrade preflight: read-only checks for the things that actually break
# upgrades in practice. Nothing is changed on the cluster or in Azure.
#
#   ./preflight.sh -g <resource-group> -n <cluster> [-t <target-version>] [--skip-context-check]
#
# Exit codes: 0 = no blockers (warnings possible), 1 = blockers found, 2 = usage/tooling error.
set -uo pipefail

RG="" CLUSTER="" TARGET="" SKIP_CTX=0
SYSTEM_NS_RE='^(kube-system|kube-public|kube-node-lease|gatekeeper-system|app-routing-system|aks-command|calico-system|tigera-operator|kaito-system|keda)$'

usage() { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    -g) RG="$2"; shift 2 ;;
    -n) CLUSTER="$2"; shift 2 ;;
    -t) TARGET="$2"; shift 2 ;;
    --skip-context-check) SKIP_CTX=1; shift ;;
    -h|--help) usage ;;
    *) echo "unknown arg: $1"; usage ;;
  esac
done
[[ -n "$RG" && -n "$CLUSTER" ]] || usage
for bin in az kubectl awk; do
  command -v "$bin" >/dev/null || { echo "missing dependency: $bin"; exit 2; }
done

if [[ -t 1 ]]; then R=$'\e[31m' Y=$'\e[33m' G=$'\e[32m' B=$'\e[1m' N=$'\e[0m'; else R="" Y="" G="" B="" N=""; fi
FAILS=0 WARNS=0
pass() { printf '  %sPASS%s %s\n' "$G" "$N" "$*"; }
warn() { printf '  %sWARN%s %s\n' "$Y" "$N" "$*"; WARNS=$((WARNS + 1)); }
fail() { printf '  %sFAIL%s %s\n' "$R" "$N" "$*"; FAILS=$((FAILS + 1)); }
section() { printf '\n%s== %s%s\n' "$B" "$*" "$N"; }
minor() { echo "$1" | awk -F. '{print $1"."$2}'; }
minor_num() { echo "$1" | awk -F. '{print $2+0}'; }

# ── 0. Make sure kubectl points at the cluster we're checking ───────────────
CTX="$(kubectl config current-context 2>/dev/null || true)"
if [[ $SKIP_CTX -eq 0 && "$CTX" != "$CLUSTER" && "$CTX" != "$CLUSTER-admin" ]]; then
  echo "kubectl context is '$CTX', expected '$CLUSTER'."
  echo "Run: az aks get-credentials -g $RG -n $CLUSTER   (or pass --skip-context-check)"
  exit 2
fi

# ── 1. Control plane, channels, support status ─────────────────────────────
section "Cluster ($CLUSTER)"
CLUSTER_INFO="$(az aks show -g "$RG" -n "$CLUSTER" --query \
  "[currentKubernetesVersion, provisioningState, sku.tier || '-', supportPlan || '-', autoUpgradeProfile.upgradeChannel || 'none', autoUpgradeProfile.nodeOsUpgradeChannel || 'Unmanaged', location]" \
  -o tsv)" || { echo "az aks show -g $RG -n $CLUSTER failed (logged in? right subscription?)"; exit 2; }
read -r CUR STATE TIER PLAN CHANNEL NODEOS LOC <<<"${CLUSTER_INFO//$'\t'/ }"
[[ -n "${LOC:-}" ]] || { echo "az aks show returned incomplete cluster information"; exit 2; }
echo "  version=$CUR state=$STATE tier=$TIER supportPlan=$PLAN channel=$CHANNEL nodeOS=$NODEOS"

if [[ "$STATE" == "Succeeded" ]]; then
  pass "cluster provisioningState=Succeeded"
else
  fail "cluster provisioningState=$STATE (fix or reconcile with 'az aks update' before upgrading)"
fi
[[ "$TIER" == "Free" ]] && warn "Free tier: no uptime SLA for the API server during upgrades"
[[ "$CHANNEL" == "none" ]] && warn "no auto-upgrade channel: you own every Kubernetes upgrade; this is required for the staged manual script"
[[ "$NODEOS" == "Unmanaged" || "$NODEOS" == "None" ]] && warn "node OS channel '$NODEOS': security patches depend on you"

SUPPORTED_VERSIONS="$(az aks get-versions -l "$LOC" --query "values[?isPreview!=\`true\`].version" -o tsv)" \
  || { echo "az aks get-versions -l $LOC failed; support status is unknown"; exit 2; }
SUPPORTED="$(awk -F. 'NF >= 2 { print $1 "." $2 }' <<<"$SUPPORTED_VERSIONS" | sort -Vu)"
[[ -n "$SUPPORTED" ]] || { echo "az aks get-versions returned no supported versions for $LOC"; exit 2; }
CUR_MINOR="$(minor "$CUR")"
if [[ "$PLAN" == "AKSLongTermSupport" ]]; then
  pass "LTS support plan: extended support window applies"
elif ! grep -qx "$CUR_MINOR" <<<"$SUPPORTED"; then
  fail "$CUR_MINOR is outside the AKS support window. After the 60-day grace period AKS performs a platform-initiated upgrade that ignores maintenance windows and the deprecated-API check"
elif [[ "$CUR_MINOR" == "$(head -1 <<<"$SUPPORTED")" ]]; then
  warn "$CUR_MINOR is the oldest supported minor: it will leave support with the next AKS release"
else
  pass "$CUR_MINOR is supported (supported: $(tr '\n' ' ' <<<"$SUPPORTED"))"
fi

UPGRADE_VERSIONS="$(az aks get-upgrades -g "$RG" -n "$CLUSTER" --query \
  "controlPlaneProfile.upgrades[?isPreview!=\`true\`].kubernetesVersion" -o tsv)" \
  || { echo "az aks get-upgrades -g $RG -n $CLUSTER failed; allowed upgrade paths are unknown"; exit 2; }
UPGRADES="$(sort -V <<<"$UPGRADE_VERSIONS")"
if [[ -z "$UPGRADE_VERSIONS" ]]; then
  echo "az aks get-upgrades returned no eligible versions; investigate the cluster's upgrade path before proceeding"
  exit 2
fi
if [[ -z "$TARGET" ]]; then
  NEXT_MINOR="1.$(( $(minor_num "$CUR") + 1 ))"
  TARGET="$(grep "^${NEXT_MINOR}\." <<<"$UPGRADES" | tail -1)"
  [[ -z "$TARGET" ]] && TARGET="$(tail -1 <<<"$UPGRADES")"
fi
if grep -qx "$TARGET" <<<"$UPGRADES"; then
  pass "target $TARGET is an allowed upgrade from $CUR"
else
  fail "target $TARGET is not in the allowed upgrade list: $(tr '\n' ' ' <<<"$UPGRADES")"
fi
TARGET_MINOR_NUM="$(minor_num "$TARGET")"

# ── 2. Node pools: state, skew, surge settings, quota ──────────────────────
section "Node pools"
NEED_CORES=0
UNKNOWN_CORES=0
NODE_POOLS="$(az aks nodepool list -g "$RG" --cluster-name "$CLUSTER" --query \
  "[].[name, currentOrchestratorVersion, provisioningState, count, vmSize, upgradeSettings.maxSurge || '-', upgradeSettings.maxUnavailable || '-', upgradeSettings.undrainableNodeBehavior || '-']" \
  -o tsv)" || { echo "az aks nodepool list failed; node-pool readiness is unknown"; exit 2; }
[[ -n "$NODE_POOLS" ]] || { echo "az aks nodepool list returned no node pools"; exit 2; }
while read -r NAME VER PSTATE COUNT VM SURGE UNAVAIL UNDRAIN; do
  [[ -z "$NAME" ]] && continue
  [[ "$SURGE" == "-" ]] && SURGE=""
  [[ "$UNAVAIL" == "-" ]] && UNAVAIL=""
  CORES_PER_NODE="$(sed -E 's/^Standard_[A-Za-z]+([0-9]+).*/\1/' <<<"$VM")"
  if [[ ! "$CORES_PER_NODE" =~ ^[0-9]+$ ]]; then
    UNKNOWN_CORES=1
    CORES_PER_NODE=0
    warn "could not infer vCPU count for pool $NAME VM size '$VM'; regional surge estimate is incomplete"
  fi
  # Surge nodes needed: maxSurge as % (rounded up) or absolute; maxUnavailable-only pools need none.
  if [[ "$SURGE" =~ ^([0-9]+)%$ ]]; then
    S=$(( (COUNT * BASH_REMATCH[1] + 99) / 100 ))
  elif [[ "$SURGE" =~ ^[0-9]+$ ]]; then
    S=$SURGE
  else
    S=1  # AKS default is one surge node.
  fi
  [[ "$SURGE" == "0" && -n "$UNAVAIL" ]] && S=0
  NEED_CORES=$(( NEED_CORES + S * CORES_PER_NODE ))
  echo "  pool=$NAME version=$VER nodes=$COUNT vm=$VM maxSurge=${SURGE:-default} maxUnavailable=${UNAVAIL:-0} -> surge nodes=$S (~$((S * CORES_PER_NODE)) vCPU)"
  [[ "$PSTATE" == "Succeeded" ]] || fail "pool $NAME provisioningState=$PSTATE"
  [[ "$(minor "$VER")" == "$CUR_MINOR" ]] || warn "pool $NAME runs $VER while control plane runs $CUR (upgrade pools before the next control-plane hop)"
  [[ "$UNDRAIN" == "Cordon" ]] || warn "pool $NAME: undrainableNodeBehavior not 'Cordon'; a single blocking PDB can fail the whole upgrade"
done <<<"$NODE_POOLS"

USAGE="$(az vm list-usage -l "$LOC" --query "[?name.value=='cores'].[currentValue, limit]" -o tsv)" \
  || { echo "az vm list-usage -l $LOC failed; regional vCPU quota is unknown"; exit 2; }
read -r USED LIMIT <<<"${USAGE//$'\t'/ }"
if [[ -n "${LIMIT:-}" ]]; then
  FREE=$(( LIMIT - USED ))
  if (( NEED_CORES > FREE )); then
    fail "surge needs ~$NEED_CORES vCPU but only $FREE of $LIMIT regional vCPU are free (raise quota or use maxUnavailable)"
  else
    pass "estimated regional vCPU quota: ~$NEED_CORES needed for surge, $FREE free"
  fi
  [[ "$UNKNOWN_CORES" -eq 0 ]] || warn "regional vCPU estimate is incomplete because one or more VM sizes could not be mapped"
else
  warn "regional vCPU quota data was empty; surge quota was not validated"
fi
warn "quota check does not validate VM-family quota, regional SKU availability or subnet IP capacity; verify these separately"

# ── 3. Kubernetes-side blockers ─────────────────────────────────────────────
section "Deprecated / removed APIs (target $TARGET)"
METRICS="$(kubectl get --raw /metrics)" \
  || { echo "kubectl could not read /metrics; deprecated API status is unknown"; exit 2; }
DEPRECATED="$(grep '^apiserver_requested_deprecated_apis{' <<<"$METRICS" || true)"
if [[ -z "$DEPRECATED" ]]; then
  pass "no deprecated API metric lines are exposed by this API server instance"
else
  while read -r line; do
    GRP="$(sed -E 's/.*[{,]group="([^"]*)".*/\1/' <<<"$line")"
    VERS="$(sed -E 's/.*[{,]version="([^"]*)".*/\1/' <<<"$line")"
    RES="$(sed -E 's/.*[{,]resource="([^"]*)".*/\1/' <<<"$line")"
    REM="$(sed -E 's/.*[{,]removed_release="([^"]*)".*/\1/' <<<"$line")"
    GV="${GRP:+$GRP/}$VERS"
    if [[ -n "$REM" && "$(minor_num "$REM")" -le "$TARGET_MINOR_NUM" ]]; then
      fail "$RES.$GV is REMOVED in $REM: clients still use it (AKS will block the upgrade; see 'Deprecated APIs' in the article)"
    else
      warn "$RES.$GV is deprecated${REM:+ (removed in $REM)}"
    fi
  done <<<"$DEPRECATED"
fi

section "PodDisruptionBudgets"
PDBS="$(kubectl get pdb -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{.status.disruptionsAllowed}{"\t"}{.status.expectedPods}{"\n"}{end}')" \
  || { echo "kubectl could not list PodDisruptionBudgets; drain readiness is unknown"; exit 2; }
BLOCKING="$(awk -F'\t' '$3 == 0 && $4 > 0 {print $1 "/" $2 " (expectedPods=" $4 ")"}' <<<"$PDBS")"
if [[ -z "$BLOCKING" ]]; then
  pass "every PDB currently allows at least one disruption"
else
  while read -r p; do fail "PDB $p allows 0 disruptions: node drain will stall until drainTimeout, then the node is cordoned/quarantined"; done <<<"$BLOCKING"
fi

section "Workload resilience"
PODS="$(kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{.metadata.ownerReferences[0].kind}{"\n"}{end}')" \
  || { echo "kubectl could not list pods; workload resilience is unknown"; exit 2; }
BARE="$(awk -F'\t' -v re="$SYSTEM_NS_RE" '$3 == "" && $1 !~ re {print $1 "/" $2}' <<<"$PODS")"
if [[ -z "$BARE" ]]; then pass "no bare pods (every pod has a controller)"; else
  while read -r p; do warn "bare pod $p will be deleted on drain and NOT recreated"; done <<<"$BARE"; fi

WORKLOADS="$(kubectl get deploy,statefulset -A -o jsonpath='{range .items[*]}{.kind}{"\t"}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{.spec.replicas}{"\n"}{end}')" \
  || { echo "kubectl could not list Deployments and StatefulSets; replica readiness is unknown"; exit 2; }
SINGLE="$(awk -F'\t' -v re="$SYSTEM_NS_RE" '$4 == 1 && $2 !~ re {print $1 " " $2 "/" $3}' <<<"$WORKLOADS")"
if [[ -z "$SINGLE" ]]; then pass "no single-replica Deployments/StatefulSets in app namespaces"; else
  while read -r p; do warn "$p has 1 replica: expect a short outage while its node drains"; done <<<"$SINGLE"; fi

PENDING_PODS="$(kubectl get pods -A --field-selector=status.phase=Pending --no-headers)" \
  || { echo "kubectl could not list Pending pods; scheduling readiness is unknown"; exit 2; }
PENDING="$(awk 'NF { n++ } END { print n+0 }' <<<"$PENDING_PODS")"
if [[ "$PENDING" -eq 0 ]]; then
  pass "no Pending pods"
else
  warn "$PENDING Pending pods: cluster may lack headroom to reschedule during drain"
fi

section "Admission webhooks"
WH_BAD=0
for KIND in validatingwebhookconfiguration mutatingwebhookconfiguration; do
  WEBHOOKS="$(kubectl get "$KIND" -o jsonpath='{range .items[*].webhooks[*]}{.name}{" "}{.failurePolicy}{" "}{.clientConfig.service.namespace}{" "}{.clientConfig.service.name}{"\n"}{end}')" \
    || { echo "kubectl could not list $KIND; webhook readiness is unknown"; exit 2; }
  while read -r NAME POLICY NS SVC; do
    [[ "$POLICY" == "Fail" && -n "${SVC:-}" ]] || continue
    ENDPOINTS="$(kubectl get endpointslices -n "$NS" -l "kubernetes.io/service-name=$SVC" \
      -o jsonpath='{range .items[*].endpoints[?(@.conditions.ready==true)]}{.addresses[0]}{"\n"}{end}')" \
      || { echo "kubectl could not list ready endpoints for webhook service $NS/$SVC"; exit 2; }
    READY="$(grep -c . <<<"$ENDPOINTS" || true)"
    if [[ "$READY" -eq 0 ]]; then
      fail "$KIND webhook $NAME (failurePolicy=Fail) -> service $NS/$SVC has no ready endpoints: matching API requests will fail during the upgrade"
      WH_BAD=1
    elif [[ "$READY" -eq 1 ]]; then
      warn "$KIND webhook $NAME (failurePolicy=Fail) -> $NS/$SVC has a single ready endpoint: requests fail while its node drains"
      WH_BAD=1
    fi
  done <<<"$WEBHOOKS"
done
[[ $WH_BAD -eq 0 ]] && pass "fail-closed webhooks all have >1 ready endpoint"

section "Nodes"
QUAR="$(kubectl get nodes -l kubernetes.azure.com/upgrade-status=Quarantined -o name)" \
  || { echo "kubectl could not list nodes by upgrade status; quarantine status is unknown"; exit 2; }
if [[ -z "$QUAR" ]]; then
  pass "no nodes quarantined by a previous upgrade"
else
  fail "quarantined nodes from a previous upgrade: $(xargs <<<"$QUAR") (resolve, then remove the label)"
fi
NODES="$(kubectl get nodes --no-headers)" || { echo "kubectl could not list nodes; node readiness is unknown"; exit 2; }
NOTREADY="$(awk '$2 !~ /^Ready/ {print $1 "(" $2 ")"}' <<<"$NODES")"
if [[ -z "$NOTREADY" ]]; then
  pass "all nodes Ready"
else
  fail "nodes not Ready: $(xargs <<<"$NOTREADY")"
fi

# ── Summary ────────────────────────────────────────────────────────────────
section "Summary"
echo "  $FAILS blocker(s), $WARNS warning(s); target $TARGET"
if (( FAILS > 0 )); then
  echo "  ${R}Fix blockers before upgrading.${N}"
  exit 1
fi
echo "  ${G}No blockers detected; review warnings before upgrading.${N}"
echo "  Suggested next step: ./upgrade.sh -g $RG -n $CLUSTER -t $TARGET"
exit 0
