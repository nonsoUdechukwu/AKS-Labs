#!/usr/bin/env bash
# Staged AKS upgrade: preflight → control plane only → node pools one at a time
# (system first), stopping at the first failure or quarantined node.
#
#   ./upgrade.sh -g <resource-group> -n <cluster> -t <target-version> [--yes]
#
# Use only when the cluster auto-upgrade channel is unset ("none"). Cluster
# auto-upgrade and control-plane-only staged upgrades are mutually exclusive.
# The node OS upgrade channel is independent and can remain enabled.
set -euo pipefail

RG="" CLUSTER="" TARGET="" YES=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    -g) RG="$2"; shift 2 ;;
    -n) CLUSTER="$2"; shift 2 ;;
    -t) TARGET="$2"; shift 2 ;;
    --yes) YES=1; shift ;;
    *) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
  esac
done
[[ -n "$RG" && -n "$CLUSTER" && -n "$TARGET" ]] || { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
HERE="$(cd "$(dirname "$0")" && pwd)"

log() { printf '\n[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }

log "Preflight"
"$HERE/preflight.sh" -g "$RG" -n "$CLUSTER" -t "$TARGET" || {
  echo "Preflight reported blockers; aborting."; exit 1; }

CHANNEL="$(az aks show -g "$RG" -n "$CLUSTER" \
  --query "autoUpgradeProfile.upgradeChannel || 'none'" -o tsv)"
if [[ "$CHANNEL" != "none" && "$CHANNEL" != "None" ]]; then
  echo "Cluster auto-upgrade channel '$CHANNEL' is enabled; staged control-plane-only upgrades are not supported."
  echo "Check the channel, or reconfigure Terraform with -var=automatic_upgrade_channel=none."
  exit 1
fi

if [[ $YES -eq 0 ]]; then
  read -r -p "Upgrade $CLUSTER to $TARGET (control plane, then each node pool)? [y/N] " ok
  [[ "$ok" =~ ^[yY]$ ]] || exit 0
fi

log "Control plane → $TARGET"
az aks upgrade -g "$RG" -n "$CLUSTER" -k "$TARGET" --control-plane-only --yes -o none
az aks show -g "$RG" -n "$CLUSTER" --query "{controlPlane:currentKubernetesVersion, state:provisioningState}" -o table

# System pools first: they host CoreDNS, konnectivity, metrics-server, etc.
# (while-read instead of mapfile: macOS still ships bash 3.2)
POOLS=()
SYSTEM_POOLS="$(az aks nodepool list -g "$RG" --cluster-name "$CLUSTER" \
  --query "[?currentOrchestratorVersion!='$TARGET' && mode=='System'].name" -o tsv)" || {
  echo "Failed to list system pools. The control plane may already be upgraded; inspect the cluster before retrying." >&2
  exit 1
}
USER_POOLS="$(az aks nodepool list -g "$RG" --cluster-name "$CLUSTER" \
  --query "[?currentOrchestratorVersion!='$TARGET' && mode!='System'].name" -o tsv)" || {
  echo "Failed to list non-system pools. The control plane may already be upgraded; inspect the cluster before retrying." >&2
  exit 1
}
while read -r p; do [[ -n "$p" ]] && POOLS+=("$p"); done <<<"$SYSTEM_POOLS"
while read -r p; do [[ -n "$p" ]] && POOLS+=("$p"); done <<<"$USER_POOLS"

for POOL in ${POOLS[@]+"${POOLS[@]}"}; do
  QUAR=""
  log "Node pool $POOL → $TARGET"
  az aks nodepool upgrade -g "$RG" --cluster-name "$CLUSTER" -n "$POOL" -k "$TARGET" --no-wait --yes -o none

  while :; do
    sleep 30
    STATE="$(az aks nodepool show -g "$RG" --cluster-name "$CLUSTER" -n "$POOL" --query provisioningState -o tsv)"
    VERS="$(kubectl get nodes -l "kubernetes.azure.com/agentpool=$POOL" \
      -o jsonpath='{range .items[*]}{.status.nodeInfo.kubeletVersion}{"\n"}{end}' | sort | uniq -c | xargs)"
    QUAR="$(kubectl get nodes -l "kubernetes.azure.com/agentpool=$POOL,kubernetes.azure.com/upgrade-status=Quarantined" -o name | xargs)"
    printf '  %s state=%s kubelets=[%s]%s\n' "$(date +%H:%M:%S)" "$STATE" "$VERS" "${QUAR:+ QUARANTINED: $QUAR}"
    case "$STATE" in
      Succeeded) break ;;
      Failed|Canceled)
        echo "Pool $POOL ended in $STATE. Recent events:"
        kubectl get events -A --field-selector reason=Drain --sort-by=.lastTimestamp 2>/dev/null | tail -20 || true
        exit 1 ;;
    esac
  done

  if [[ -n "${QUAR:-}" ]]; then
    echo "Pool $POOL finished with quarantined nodes ($QUAR)."
    echo "Fix the blocking PDB/pod, then: kubectl label $QUAR kubernetes.azure.com/upgrade-status-"
    exit 1
  fi
done

log "Done"
az aks show -g "$RG" -n "$CLUSTER" --query "{controlPlane:currentKubernetesVersion, state:provisioningState}" -o table
az aks nodepool list -g "$RG" --cluster-name "$CLUSTER" --query "[].{pool:name, mode:mode, version:currentOrchestratorVersion, image:nodeImageVersion}" -o table
