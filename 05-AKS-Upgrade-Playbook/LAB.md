# AKS upgrade playbook: keep upgrades on your schedule

> **Outcome:** A reference AKS cluster with separate automatic and staged-manual Kubernetes upgrade modes, node replacement controls, upgrade lifecycle events delivered to a queue, and a read-only `preflight.sh` for common upgrade blockers. Platform-initiated upgrades are not controlled by these settings and can still disrupt workloads.

**Time:** 40 minutes · **Code:** [`terraform/`](terraform/), [`scripts/`](scripts/), [`k8s/`](k8s/), [`tests/`](tests/)

## What changed for AKS upgrades

Two things changed the upgrade conversation on AKS:

1. Beginning June 1, 2027, AKS starts platform-initiated upgrades for clusters that remain unsupported through the initial transition. After that, each minor version's 60-day grace period starts the day after its end-of-life date; a cluster becomes eligible after the grace period, not on a guaranteed calendar date. Rollouts are paced by region, subscription, and source version. Platform-initiated upgrades ignore maintenance windows and deprecated-API checks, and can override a PDB that blocks a drain.
2. The knobs got good: maintenance windows with freeze dates, node soak time, drain timeouts, undrainable node behavior (cordon and quarantine instead of failing), `maxUnavailable` for quota-constrained pools, deprecated-API blocking, and Event Grid lifecycle events. Most clusters I review use none of them.

This lab assembles them into a playbook. I split it into four layers so each decision is explicit.

| Layer | Question | Setting |
|---|---|---|
| 1. What | Which versions/images get applied automatically? | `automatic_upgrade_channel`, `node_os_upgrade_channel` |
| 2. When | In which windows, and never during which freeze? | `maintenance_window_auto_upgrade`, `maintenance_window_node_os`, `not_allowed` |
| 3. How | How is each node replaced, and what if it can't drain? | `max_surge` / `max_unavailable`, `drain_timeout_in_minutes`, `node_soak_duration_in_minutes`, `undrainable_node_behavior` |
| 4. Know | Who finds out, and what checks run before a manual minor upgrade? | Event Grid system topic, `preflight.sh`, `upgrade.sh` |

## Layer 1: what gets upgraded

```hcl
automatic_upgrade_channel = "stable"     # recommended automatic minor cadence
node_os_upgrade_channel   = "NodeImage"  # weekly re-imaged nodes, VHD-tested by AKS
```

| Channel | Behaviour | Use when |
|---|---|---|
| `patch` | Latest patch within your current minor | You plan minors yourself, but want CVE patches. This doesn't move minors, so it won't save you from a platform-initiated upgrade. |
| `stable` | Latest patch on minor N-1 | Default for production. AKS Automatic uses this. |
| `rapid` | Latest patch on latest GA minor | Dev/test clusters that act as your canary |
| `none` | Nothing | Only with a disciplined manual process (and preflight!) |

For node OS, prefer `NodeImage` (whole tested image, weekly) over `SecurityPatch` unless you need faster CVE turnaround and can tolerate in-place package updates. Don't use the legacy `node-image` value on the cluster channel any more.

> **Architect's note:** this gives you a canary ring for free. Put dev clusters on `rapid` and prod on `stable`. Dev hits each new minor roughly one release earlier, so your workloads, Helm charts and policies are exercised on it before prod is.

### Choose one Kubernetes upgrade mode

The Terraform default is `stable`, which lets AKS manage Kubernetes upgrades during the configured maintenance window. The staged script uses `az aks upgrade --control-plane-only`; Microsoft does not support control-plane-only upgrades while a cluster auto-upgrade channel is enabled. These are separate modes, not two steps on the same configuration:

```bash
# Automatic mode (Terraform default): let the configured channel manage Kubernetes upgrades.
terraform -chdir=terraform apply

# Staged manual mode: disable the cluster Kubernetes channel before using upgrade.sh.
terraform -chdir=terraform apply -var="automatic_upgrade_channel=none"
./scripts/upgrade.sh -g "$RG" -n "$CLUSTER" -t "$TARGET"
```

In manual mode, AKS does not automatically upgrade Kubernetes versions. The independent `node_os_upgrade_channel` can remain `NodeImage`. `upgrade.sh` checks the cluster channel and exits before making changes if it is enabled.

## Layer 2: when it happens

```hcl
maintenance_window_auto_upgrade {     # Kubernetes versions
  frequency   = "Weekly"
  interval    = 2
  day_of_week = "Sunday"
  start_time  = "01:00"
  utc_offset  = var.utc_offset
  duration    = 6
  dynamic "not_allowed" { ... }       # e.g. year-end change freeze
}

maintenance_window_node_os {          # node images
  frequency   = "Weekly"
  interval    = 1
  day_of_week = "Tuesday"
  start_time  = "01:00"
  utc_offset  = var.utc_offset
  duration    = 4                     # AKS minimum for auto-upgrade windows
}
```

Design notes:

- Use separate windows for Kubernetes and node OS. Node images ship weekly, and you want them applied weekly. Minors are rarer and riskier, so give them a longer, less frequent window.
- Freeze dates (`not_allowed`) are a list variable, so Black Friday or year-end freezes are a one-line PR.
- A Tuesday window for node OS gives your team the rest of the week to react, and it doesn't collide with the Sunday Kubernetes window.
- AKS reserves the right to run urgent/critical maintenance outside your windows, and platform-initiated upgrades ignore them, so treat a window as a strong preference that AKS can override.

## Layer 3: how nodes are replaced

This is where upgrades actually fail. AKS surges a node (or takes one offline), cordons it, drains it while respecting PDBs, re-images or replaces it, and lets it soak before starting the next batch.

```hcl
# System pool: conservative
upgrade_settings {
  max_surge                     = "33%"
  drain_timeout_in_minutes      = 30
  node_soak_duration_in_minutes = 5
  undrainable_node_behavior     = "Cordon"
}

# App pool: faster batches, longer soak so SLO alerts can fire between batches
upgrade_settings {
  max_surge                     = "50%"
  drain_timeout_in_minutes      = 15
  node_soak_duration_in_minutes = 10
  undrainable_node_behavior     = "Cordon"
}
```

| Setting | What it buys you | Gotcha |
|---|---|---|
| `max_surge` | Extra nodes created per batch, so capacity never drops | AKS defaults to one node; Microsoft recommends 33% for production pools. Check quota and subnet headroom. |
| `max_unavailable` | Upgrade in place without surge nodes | Capacity drops during the batch. Use it for GPU or quota-constrained pools (set `max_surge = "0"`). |
| `drain_timeout_in_minutes` | How long to wait for PDB-respecting evictions | Too long and a single bad PDB eats your whole window |
| `node_soak_duration_in_minutes` | Pause after each batch | Lets readiness, synthetic probes and SLO burn alerts catch regressions before the next batch |
| `undrainable_node_behavior = "Cordon"` | If a node can't drain within the timeout, AKS cordons it, labels it `kubernetes.azure.com/upgrade-status=Quarantined`, and continues | You must clean up quarantined nodes afterwards. Preflight flags leftovers. |

For manual and auto-upgrade operations, the drain settings determine what happens when PDBs prevent eviction. Platform-initiated upgrades are different: they can override a blocking PDB, which is one reason to keep clusters supported rather than rely on those upgrades.

> **Warning:** `--enable-force-upgrade` bypasses PDBs entirely and takes precedence over undrainable-node behavior. Keep it for emergencies.

### Make workloads drain-friendly

The settings above only help if workloads cooperate. See [`k8s/pdb-patterns.yaml`](k8s/pdb-patterns.yaml):

```yaml
# ❌ blocks every drain
spec:
  maxUnavailable: 0

# ✅ upgrade-friendly
spec:
  maxUnavailable: 1
  unhealthyPodEvictionPolicy: AlwaysAllow   # a crash-looping pod must never block a drain
```

Pair it with at least 3 replicas, `topologySpreadConstraints` across zones and hostnames, a `readinessProbe`, and a `preStop` sleep (the native `sleep` action is enabled by default from Kubernetes 1.30). The sleep gives endpoints time to drop the pod before SIGTERM arrives.

## Layer 4: know what's coming

### Event Grid lifecycle events

AKS publishes upgrade lifecycle events. The Terraform wires a system topic to a Storage Queue, authenticated with the topic's managed identity and with no shared keys on the storage account:

```hcl
included_event_types = [
  "Microsoft.ContainerService.NewKubernetesVersionAvailable",
  "Microsoft.ContainerService.ClusterSupportEnding",
  "Microsoft.ContainerService.ClusterSupportEnded",
  "Microsoft.ContainerService.NodePoolRollingStarted",
  "Microsoft.ContainerService.NodePoolRollingSucceeded",
  "Microsoft.ContainerService.NodePoolRollingFailed",
]
```

`ClusterSupportEnding` is the one that saves you from a platform-initiated upgrade. Route it to a ticket as well as a chat channel. A queue is the simplest durable sink; swap it for a Logic App, Teams webhook or Azure Function in your environment.

```bash
az storage message peek --auth-mode login \
  --account-name "$(terraform output -json upgrade_events_queue | jq -r .account)" \
  -q aks-upgrade-events --num-messages 10
```

### Preflight: catch the blockers before AKS does

[`scripts/preflight.sh`](scripts/preflight.sh) is read-only and refuses to run if your kubectl context doesn't match the cluster you named. That guard exists because "I ran it against the wrong cluster" is a real incident class.

```bash
az aks get-credentials -g "$RG" -n "$CLUSTER"
./scripts/preflight.sh -g "$RG" -n "$CLUSTER"            # target = latest patch of next minor
./scripts/preflight.sh -g "$RG" -n "$CLUSTER" -t 1.33.1  # explicit target
```

What it checks:

| Check | Why it breaks upgrades |
|---|---|
| Cluster/pool `provisioningState` | Upgrades on a `Failed` cluster fail immediately |
| Support window / LTS | Outside the window, you risk a platform-initiated upgrade |
| Allowed upgrade path | You can't skip minors |
| Node pool version skew | Pools lagging the control plane must catch up before the next control-plane hop |
| `undrainableNodeBehavior` | Anything other than `Cordon` lets one PDB fail the whole operation |
| Estimated surge vCPU vs regional quota | A coarse estimate; it does not validate VM-family quota, regional SKU availability, or subnet IP capacity |
| `apiserver_requested_deprecated_apis` vs target | AKS blocks the minor upgrade on removed APIs (or your app breaks if forced) |
| PDBs with `disruptionsAllowed == 0` | Drain stalls until timeout and the node ends up quarantined |
| Bare pods, single-replica workloads, Pending pods | Downtime or nowhere to reschedule |
| Fail-closed webhooks with 0-1 ready endpoints | The one most people miss: if a `failurePolicy: Fail` webhook's only pod is on the draining node, pod creation fails cluster-wide |
| Quarantined / NotReady nodes | Leftovers from the last upgrade |

The offline test harness in [`tests/test_preflight.py`](tests/test_preflight.py) stubs Azure CLI, kubectl, and sleep. It checks version-list normalization, a blocking PDB, unavailable metrics and Azure queries, the one-node default surge, and the staged-upgrade channel guard without contacting Azure or changing resources. The following is representative output from a preflight run:

```text
== Deprecated / removed APIs (target 1.32.6)
  FAIL flowschemas.flowcontrol.apiserver.k8s.io/v1beta3 is REMOVED in 1.32: clients still use it
== PodDisruptionBudgets
  FAIL PDB apps/strict (expectedPods=1) allows 0 disruptions: node drain will stall until drainTimeout, ...
== Workload resilience
  WARN bare pod apps/bare will be deleted on drain and NOT recreated
  WARN Deployment apps/single has 1 replica: expect a short outage while its node drains
== Admission webhooks
  FAIL validatingwebhookconfiguration webhook dead.example.com (failurePolicy=Fail) -> service apps/dead-svc has no ready endpoints ...
  WARN mutatingwebhookconfiguration webhook single.example.com (failurePolicy=Fail) -> apps/one-svc has a single ready endpoint ...
== Nodes
  FAIL quarantined nodes from a previous upgrade: node/aks-apps-0 (resolve, then remove the label)
  FAIL nodes not Ready: aks-apps-1(NotReady)
== Summary
  5 blocker(s), 7 warning(s); target 1.32.6
```

Exit code `1` on detected blockers and `2` when required checks cannot run, so a pipeline can gate on either nonzero result. The vCPU calculation is an estimate based on the VM-size name and the regional core quota; the script warns that VM-family quota, current SKU availability and subnet IP capacity need separate checks. An unrecognized VM size is never counted as zero without a warning.

Run the local checks without contacting Azure or changing resources:

```bash
python3 -m unittest discover -s tests -v
shellcheck scripts/*.sh
terraform -chdir=terraform fmt -check -recursive
terraform -chdir=terraform init -backend=false -input=false
terraform -chdir=terraform validate
```

The recorded local tool versions are Azure CLI 2.86.0 (command-help checks), Terraform 1.15.4, and AzureRM provider 4.81.0 (Terraform validation). These are tested versions, not minimum-version claims. No `terraform apply` or Azure resource operation is part of these checks.

> **Architect's note:** the deprecated-API metric is per API server instance and resets on restart. AKS's own check uses usage in the 12 hours before the upgrade (write verbs only; get/list/watch are excluded). Treat preflight as an early warning and AKS's block as the backstop. For history, query the `kube-audit` logs.

### When AKS blocks an upgrade on deprecated APIs

When AKS detects recent use of an API that is removed in the target minor, it blocks the upgrade with `UpgradeBlockedOnDeprecatedAPIUsage`. Your options, in order of preference:

1. Fix the clients (Helm chart versions, operators, CI scripts) and wait 12 hours for usage to age out.
2. If you've verified the remaining usage is harmless, bypass it for a bounded window:

```bash
az aks update -g "$RG" -n "$CLUSTER" \
  --enable-force-upgrade \
  --upgrade-override-until "$(date -u -v+1d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '+1 day' +%Y-%m-%dT%H:%M:%SZ)"
```

`--enable-force-upgrade` also bypasses PDBs during that window, so turn it off when you're done.

### Staged manual minor upgrades

For the minors you want to drive yourself, first configure `automatic_upgrade_channel=none` as described above. Then [`scripts/upgrade.sh`](scripts/upgrade.sh) runs preflight, upgrades the control plane only, then each node pool one at a time, system pools first. It prints kubelet versions and quarantined nodes every 30 seconds and stops at the first failure:

```bash
./scripts/upgrade.sh -g "$RG" -n "$CLUSTER" -t 1.33.1
```

```text
# illustrative output
[14:02:11] Control plane → 1.33.1
[14:09:40] Node pool system → 1.33.1
  14:10:12 state=Upgrading kubelets=[3 v1.32.6]
  14:14:44 state=Upgrading kubelets=[1 v1.32.6 3 v1.33.1]
  14:19:15 state=Succeeded kubelets=[3 v1.33.1]
[14:19:16] Node pool apps → 1.33.1
  ...
```

I upgrade the control plane first on purpose. That step is cheap and fast, you can recover from it by waiting, and it lets you watch the API server on the new minor (admission policies, CRDs, controllers) before touching a single workload node.

## Deploy the reference cluster

```bash
cd terraform
terraform init
terraform apply -var="utc_offset=+01:00" -var="automatic_upgrade_channel=none"
az aks get-credentials -g "$(terraform output -raw resource_group)" -n "$(terraform output -raw cluster_name)"
cd ..
```

Verify each layer:

```bash
RG=$(terraform -chdir=terraform output -raw resource_group); CLUSTER=$(terraform -chdir=terraform output -raw cluster_name)

# Layer 1
az aks show -g $RG -n $CLUSTER --query autoUpgradeProfile -o json
# Layer 2
az aks maintenanceconfiguration list -g $RG --cluster-name $CLUSTER -o table
# Layer 3
az aks nodepool list -g $RG --cluster-name $CLUSTER \
  --query "[].{pool:name, surge:upgradeSettings.maxSurge, drain:upgradeSettings.drainTimeoutInMinutes, soak:upgradeSettings.nodeSoakDurationInMinutes, undrainable:upgradeSettings.undrainableNodeBehavior}" -o table
# Layer 4
scripts/preflight.sh -g "$RG" -n "$CLUSTER"
```

For automatic mode, omit the `automatic_upgrade_channel=none` override. Keep `lifecycle.ignore_changes` on `kubernetes_version` / `orchestrator_version` so Terraform doesn't try to revert AKS-managed version changes.

## Upgrade-day checklist

1. ☐ `preflight.sh` exits 0 on the dev/rapid cluster that already runs the target minor.
2. ☐ Admission policy tests pass for the target minor (`K8S_VERSION=<target>` in the VAP test suite from the *ValidatingAdmissionPolicy vs Azure Policy* post).
3. ☐ Helm charts / operators checked against the [Kubernetes deprecation guide](https://kubernetes.io/docs/reference/using-api/deprecation-guide/).
4. ☐ `preflight.sh` exits 0 on prod, with blockers fixed rather than overridden.
5. ☐ Control plane upgraded; smoke tests green.
6. ☐ Node pools upgraded system-first; no quarantined nodes left.
7. ☐ `ClusterSupportEnding` events routed to a ticket queue for the next cycle.

## Summary

- AKS starts platform-initiated upgrades for the initial unsupported cohort on June 1, 2027; later upgrades follow each minor's 60-day grace period and paced rollout month, not an exact date.
- Use either the `stable` auto-upgrade channel or the staged script with channel `none`; the script cannot run with an enabled Kubernetes auto-upgrade channel.
- Separate windows for Kubernetes vs node OS; keep freeze dates in a variable.
- `undrainable_node_behavior = "Cordon"` turns "upgrade failed at 3 a.m." into "one quarantined node to fix on Monday".
- Preflight catches common workload and API blockers and estimates regional surge-core needs; separately verify VM-family quotas, SKU availability and subnet IP headroom.

## References and further reading

**Microsoft Learn**
- [AKS upgrade options and recommendations](https://learn.microsoft.com/azure/aks/upgrade-cluster): the decision guide for every upgrade path
- [Upgrading AKS clusters and components](https://learn.microsoft.com/azure/aks/upgrade-cluster-components): what upgrades what across the control plane, nodes and add-ons
- [Upgrade the control plane](https://learn.microsoft.com/azure/aks/upgrade-aks-cluster): the manual procedure and its flags
- [Auto-upgrade channels](https://learn.microsoft.com/azure/aks/auto-upgrade-cluster): patch, stable, rapid and node-image
- [Node OS auto-upgrade](https://learn.microsoft.com/azure/aks/auto-upgrade-node-os-image): NodeImage and SecurityPatch channels
- [Upgrade node images](https://learn.microsoft.com/azure/aks/node-image-upgrade): on-demand node image upgrades
- [Configure rolling node pool upgrades](https://learn.microsoft.com/azure/aks/upgrade-aks-node-pools-rolling): `maxSurge` defaults to one node; Microsoft recommends 33% for production pools
- [Upgrade capacity and cost planning](https://learn.microsoft.com/azure/aks/upgrade-capacity-cost-planning): surge nodes, quota, SKU and subnet capacity
- [Planned maintenance](https://learn.microsoft.com/azure/aks/planned-maintenance): the maintenance windows this playbook relies on
- [Stop upgrades on API breaking changes](https://learn.microsoft.com/azure/aks/stop-cluster-upgrade-api-breaking-changes): the built-in deprecated-API guard
- [Supported Kubernetes versions](https://learn.microsoft.com/azure/aks/supported-kubernetes-versions): the support calendar and platform-initiated upgrades
- [Platform-initiated upgrades](https://learn.microsoft.com/azure/aks/platform-initiated-upgrades): initial rollout, grace period, and workload risks
- [Long-term support](https://learn.microsoft.com/azure/aks/long-term-support): when the two-year LTS track is worth paying for
- [AKS release tracker](https://learn.microsoft.com/azure/aks/release-tracker): see when a release reaches your region
- [AKS as an Event Grid source](https://learn.microsoft.com/azure/event-grid/event-schema-aks): upgrade events for automation
- [AKS day-2 patch and upgrade guidance](https://learn.microsoft.com/azure/architecture/operator-guides/aks/aks-upgrade-practices): the Architecture Center's operating model
- [AzureRM 4.81.0 AKS cluster resource](https://registry.terraform.io/providers/hashicorp/azurerm/4.81.0/docs/resources/kubernetes_cluster): cluster channels, maintenance windows, and default-pool upgrade settings
- [AzureRM 4.81.0 AKS node pool resource](https://registry.terraform.io/providers/hashicorp/azurerm/4.81.0/docs/resources/kubernetes_cluster_node_pool): user-pool upgrade settings

**Upstream and community**
- [AKS release notes](https://github.com/Azure/AKS/releases): weekly release notes, deprecations and behaviour changes
- [Kubernetes version skew policy](https://kubernetes.io/releases/version-skew-policy/): why you upgrade one minor at a time
- [Deprecated API migration guide](https://kubernetes.io/docs/reference/using-api/deprecation-guide/): what each release removes
- [Specifying a PodDisruptionBudget](https://kubernetes.io/docs/tasks/run-application/configure-pdb/): the PDB patterns used during drain

**Related labs in this repository**
- [Deployment Safeguards](../03-Deployment-Safeguards-Lab/LAB.md): apply admission safeguards to protect workloads during routine operations
- [Application Routing with Gateway API](../04-App-Routing-Gateway-API/LAB.md): deploy and verify an AKS application-routing setup
