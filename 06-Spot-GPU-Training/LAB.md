# Lab: GPU training jobs on an AKS Spot node pool

> **Outcome:** Send a training request to Azure Service Bus, watch KEDA and the cluster autoscaler bring up a Spot GPU node, then inspect what happens when you simulate an eviction.

**Time:** Allow two to three hours, plus troubleshooting and cleanup. **Cost:** AKS system VMs, allocated GPU VMs, managed disks, networking and Service Bus are billable. A deallocated GPU node still has a billable disk. Spot prices vary; `--spot-max-price -1` is not a spending limit.

**Status:** The Azure resources, Kubernetes manifests, GPU execution and eviction procedure have not been tested on a live cluster.

## What you will build

![Queue-driven training on an AKS Spot GPU node](architecture.svg)

The KEDA add-on polls a Service Bus queue. A ScaledJob creates a pod that requests one GPU. Because the GPU pool starts at zero, the cluster autoscaler must obtain a Spot node before the scheduler can place the pod.

The worker receives one message using a renewable Service Bus lock and trains a small PyTorch model on synthetic data. It completes the message after training. If its node disappears, the lock can expire and the message can become available again. Training starts over because this lab has no checkpoint store. There is no exactly-once guarantee.

## Files and prerequisites

Run commands from this lab directory, `06-Spot-GPU-Training/`:

```text
app/
  worker.py                 GPU worker and message settlement
  send.py                   Sends a request using Azure CLI credentials
  requirements.txt          Python client versions
manifests/
  device-plugin-values.yaml NVIDIA Helm chart placement
  training.yaml             ServiceAccount, TriggerAuthentication, ScaledJob
tests/
  test_worker.py            Offline worker tests
```

Run the offline worker tests with `python3 -m unittest discover -s tests -v`. They do not require Azure credentials or a GPU.

You need:

- A new disposable resource group and cluster. The setup changes the KEDA operator's service account and restarts its deployment; don't run it on a shared cluster.
- Permission to create AKS, Service Bus, a managed identity, federated credentials and Azure role assignments, plus permission to simulate a VM scale-set eviction.
- Azure CLI 2.72.2 or later, `kubectl`, Helm 3, Python 3, `envsubst` and an Azure subscription with suitable regional quotas. `kubelogin` may be required for Entra-enabled Kubernetes access.
- Spot capacity for a supported GPU SKU. The example `Standard_NV18ads_A10_v5` requires 18 Spot vCPUs. Quota doesn't guarantee availability.
- Outbound access to Service Bus, the container registry and Python packages. The PyTorch image is large.

Check the [Azure pricing calculator](https://azure.microsoft.com/pricing/calculator/) and set an approved budget before starting. A budget alert does not stop resources or charges.

## 1. Select the subscription and check quota

Sign in yourself if necessary. Selecting a subscription changes the Azure CLI's active subscription.

```bash
az login
az account set --subscription "<approved-subscription-id>"
az account show --query '{name:name,state:state}' -o table

export LOCATION="<approved-region>"
az vm list-usage --location "$LOCATION" \
  --query "[?name.value=='lowPriorityCores'].{quota:limit,used:currentValue}" \
  -o table
```

The example GPU size needs at least 18 unused Spot vCPUs. Check regular vCPU quota for the system node too. Stop if quota, available budget or regional pricing is unsuitable.

## 2. Create an isolated cluster

Choose a unique, new resource group and a globally unique Service Bus namespace. Do not reuse existing resources. The GPU SKU and VM size are examples; check their availability and your organization's approved SKUs.

```bash
export RG="<new-lab-resource-group>"
export CLUSTER="<new-aks-cluster>"
export SB_NAMESPACE="<globally-unique-service-bus-name>"
export SB_QUEUE="training"
export SB_HOST="${SB_NAMESPACE}.servicebus.windows.net"
export IDENTITY="gpu-lab-identity"
export GPU_SIZE="Standard_NV18ads_A10_v5"

az group exists --name "$RG"
```

The result must be `false`. If it is `true`, choose another name and check again. Confirm the selected subscription and all values before creating the group. The Service Bus namespace name must also be available globally.

```bash
az group create --name "$RG" --location "$LOCATION"
az aks create -g "$RG" -n "$CLUSTER" --location "$LOCATION" \
  --node-count 1 --node-vm-size "<approved-system-vm-size>" \
  --enable-managed-identity --enable-oidc-issuer \
  --enable-workload-identity --enable-keda --generate-ssh-keys
```

The single system node is for a disposable lab, not a production availability design. AKS creates a managed node resource group as well.

Use an isolated kubeconfig instead of changing your usual context:

```bash
LAB_DIR="$(mktemp -d)"
export KUBECONFIG="$LAB_DIR/kubeconfig"
az aks get-credentials -g "$RG" -n "$CLUSTER" -f "$KUBECONFIG"
kubectl config current-context
az aks show -g "$RG" -n "$CLUSTER" \
  --query '{state:provisioningState,keda:workloadAutoScalerProfile.keda.enabled,oidc:oidcIssuerProfile.enabled,workloadIdentity:securityProfile.workloadIdentity.enabled}' \
  -o yaml
```

## 3. Add a Spot GPU pool

```bash
az aks nodepool add -g "$RG" --cluster-name "$CLUSTER" -n gpupool \
  --mode User --node-vm-size "$GPU_SIZE" --os-sku AzureLinux3 \
  --node-osdisk-type Managed --gpu-driver Install \
  --priority Spot --eviction-policy Delete --spot-max-price -1 \
  --enable-cluster-autoscaler --node-count 0 --min-count 0 --max-count 1 \
  --scale-down-mode Deallocate \
  --labels workload=gpu --node-taints sku=gpu:NoSchedule

az aks nodepool show -g "$RG" --cluster-name "$CLUSTER" -n gpupool \
  --query '{count:count,min:minCount,max:maxCount,priority:scaleSetPriority,eviction:scaleSetEvictionPolicy,scaleDown:scaleDownMode,gpuProfile:gpuProfile}' \
  -o yaml
```

Confirm the pool has the intended Spot priority, zero minimum and one-node maximum. The GPU profile and installed Azure CLI version determine who manages the device plugin. This lab's next step installs the plugin separately. If the pool already has an AKS-managed device plugin, skip that installation and verify the managed stack instead; do not run two plugins.

For a driver-only GPU pool, install the NVIDIA device plugin chart using the included values. They target the GPU pool and tolerate its taints:

```bash
helm repo add nvdp https://nvidia.github.io/k8s-device-plugin
helm repo update
helm upgrade --install gpu-plugin nvdp/nvidia-device-plugin \
  --version 0.18.0 --namespace gpu-system --create-namespace \
  -f manifests/device-plugin-values.yaml
kubectl get daemonsets -n gpu-system
```

The device-plugin DaemonSet has no target until a GPU node exists. The chart also creates an MPS control DaemonSet; it requires an additional MPS-capable node label and is not used by this lab. Check the [current AKS GPU guidance](https://learn.microsoft.com/azure/aks/use-nvidia-gpu) and chart compatibility for the selected image and Kubernetes version.

## 4. Set up Service Bus and identity

Create a namespace with SAS authentication disabled, a queue and a user-assigned managed identity:

```bash
az servicebus namespace create -g "$RG" -n "$SB_NAMESPACE" -l "$LOCATION" \
  --sku Standard --disable-local-auth true
az servicebus queue create -g "$RG" --namespace-name "$SB_NAMESPACE" -n "$SB_QUEUE"
az identity create -g "$RG" -n "$IDENTITY"

export IDENTITY_CLIENT_ID="$(az identity show -g "$RG" -n "$IDENTITY" --query clientId -o tsv)"
IDENTITY_OBJECT_ID="$(az identity show -g "$RG" -n "$IDENTITY" --query principalId -o tsv)"
SB_ID="$(az servicebus namespace show -g "$RG" -n "$SB_NAMESPACE" --query id -o tsv)"
OIDC_ISSUER="$(az aks show -g "$RG" -n "$CLUSTER" --query oidcIssuerProfile.issuerUrl -o tsv)"
```

Stop if any returned value is empty. The lab uses one identity for KEDA and the worker and grants it Data Owner on the new Service Bus namespace. This is intentionally broader than a production worker should receive.

```bash
az role assignment create --assignee-object-id "$IDENTITY_OBJECT_ID" \
  --assignee-principal-type ServicePrincipal \
  --role "Azure Service Bus Data Owner" --scope "$SB_ID"

az identity federated-credential create -g "$RG" --identity-name "$IDENTITY" \
  -n keda-operator --issuer "$OIDC_ISSUER" \
  --subject system:serviceaccount:kube-system:keda-operator \
  --audiences api://AzureADTokenExchange
az identity federated-credential create -g "$RG" --identity-name "$IDENTITY" \
  -n gpu-worker --issuer "$OIDC_ISSUER" \
  --subject system:serviceaccount:gpu-training:gpu-worker \
  --audiences api://AzureADTokenExchange

kubectl annotate serviceaccount keda-operator -n kube-system \
  "azure.workload.identity/client-id=$IDENTITY_CLIENT_ID" --overwrite
kubectl rollout restart deployment/keda-operator -n kube-system
kubectl rollout status deployment/keda-operator -n kube-system --timeout=300s
```

The sender uses your signed-in Azure CLI identity, not the workload identity. Grant that identity `Azure Service Bus Data Sender` on this lab namespace; an administrator may need to perform the assignment:

```bash
SENDER_OBJECT_ID="$(az ad signed-in-user show --query id -o tsv)"
az role assignment create --assignee-object-id "$SENDER_OBJECT_ID" \
  --assignee-principal-type User \
  --role "Azure Service Bus Data Sender" --scope "$SB_ID"
```

If you're signed in as a service principal, use its object ID and the correct principal type instead. Role assignments and federation can take time to propagate. For production, separate the scaler and worker identities and restrict their roles and scope.

## 5. Deploy and submit a request

```bash
kubectl create namespace gpu-training
kubectl create configmap gpu-training-code -n gpu-training \
  --from-file=app/worker.py --from-file=app/requirements.txt
envsubst '${IDENTITY_CLIENT_ID} ${SB_NAMESPACE} ${SB_HOST} ${SB_QUEUE}' \
  < manifests/training.yaml | kubectl apply -f -
kubectl wait --for=condition=Ready scaledjob/gpu-training \
  -n gpu-training --timeout=300s
kubectl get scaledjob -n gpu-training
```

The KEDA add-on version depends on the AKS Kubernetes version. Check the supported component versions and review any scaler errors before proceeding. The pod installs the pinned Python dependencies into `/tmp` at startup. This keeps the example self-contained but adds startup time and a package-repository dependency. For production, build and scan a versioned image with dependencies included.

Create a Python environment for the sender. This writes a `.venv` directory in the lab folder:

```bash
python3 -m venv .venv
.venv/bin/pip install -r app/requirements.txt
.venv/bin/python app/send.py --seconds 60
```

In another terminal, set `KUBECONFIG` to the same lab path printed by `printf '%s\n' "$KUBECONFIG"` in the first terminal. Watch the pods:

```bash
kubectl get pods -n gpu-training -o wide -w
```

The GPU node can take several minutes to allocate and pull the image. When the Job is running, replace the placeholders below with its actual pod and node names:

```bash
kubectl get jobs,pods -n gpu-training -o wide
kubectl get nodes -l workload=gpu -o wide
kubectl describe node <gpu-node-name>
kubectl logs -n gpu-training <training-pod-name> --follow
```

Look for `nvidia.com/gpu` under the node's allocatable resources, then `CUDA available: True` and `message completed` in the worker log. The worker fails rather than silently training on CPU when CUDA is unavailable.

## 6. Simulate an eviction

If the approved budget and time allow, send a longer request:

```bash
.venv/bin/python app/send.py --seconds 300
kubectl get pods -n gpu-training -o wide
```

Wait until its log shows training progress. In the following commands, replace `<running-training-pod-name>` with that pod. Inspect the resolved node resource group, VM scale set and instance ID before simulating eviction. Do not proceed if they don't belong to the new lab cluster and its Spot pool.

```bash
POD="<running-training-pod-name>"
NODE="$(kubectl get pod "$POD" -n gpu-training -o jsonpath='{.spec.nodeName}')"
PROVIDER_ID="$(kubectl get node "$NODE" -o jsonpath='{.spec.providerID}')"
INSTANCE_ID="${PROVIDER_ID##*/}"
VMSS_PATH="${PROVIDER_ID%/virtualMachines/*}"
VMSS_NAME="${VMSS_PATH##*/}"
NODE_RG="$(az aks show -g "$RG" -n "$CLUSTER" --query nodeResourceGroup -o tsv)"
printf 'node=%s resource-group=%s scale-set=%s instance=%s\n' "$NODE" "$NODE_RG" "$VMSS_NAME" "$INSTANCE_ID"

# Run only after verifying the values above belong to this lab:
az vmss simulate-eviction -g "$NODE_RG" -n "$VMSS_NAME" --instance-id "$INSTANCE_ID"
```

Watch the Job and queue after the eviction:

```bash
kubectl get jobs,pods -n gpu-training -o wide
kubectl get events -n gpu-training --sort-by=.lastTimestamp
```

The original lock can expire before another worker receives the request. A replacement pod may initially find no unlocked message and fail; KEDA and the Job controller operate independently, and replacement Spot capacity is not guaranteed. Inspect the logs of the later pod and confirm the request was received and completed. A successful Job alone does not establish that the original request completed. This example restarts the training from scratch and does not persist model state.

## 7. Clean up

Deleting a resource group deletes **everything** in it, including anything added during the experiment. Confirm the active subscription and that the group is the new disposable lab group:

```bash
az account show --query '{name:name,state:state}' -o table
printf 'Resource group: %s\n' "$RG"
az resource list -g "$RG" -o table
# Only after reviewing the subscription and every resource:
az group delete --name "$RG"
```

Wait for deletion and verify that the AKS-managed node resource group and billable disks are gone. Review any retained role assignments and costs. Keep or remove the isolated kubeconfig and `.venv` through your normal local cleanup process.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| ScaledJob isn't ready | `kubectl describe scaledjob gpu-training -n gpu-training`; KEDA operator logs, federation and Service Bus role propagation. |
| Pod remains Pending | Pod events, pool limits, Spot quota and capacity, taints and node selector. |
| No allocatable GPU | GPU profile, device-plugin logs and driver status. Don't run duplicate device plugins. |
| Pod cannot install packages | Registry and Python package egress; image pull and DNS events. |
| Replacement doesn't complete | Lock expiry, Job failures, dead-letter queue and Spot capacity. Stop when the approved limit is reached. |

Record only actual observations, and redact subscription IDs, tokens, identity identifiers and connection strings. Include the AKS version, region and SKU when recording results.

## References

- [AKS Spot node pools](https://learn.microsoft.com/azure/aks/spot-node-pool)
- [GPU workloads on AKS](https://learn.microsoft.com/azure/aks/use-nvidia-gpu)
- [AKS scale-down mode](https://learn.microsoft.com/azure/aks/scale-down-mode)
- [Simulate a Spot eviction](https://learn.microsoft.com/azure/virtual-machine-scale-sets/use-spot#simulate-an-eviction)
- [KEDA and Workload Identity on AKS](https://learn.microsoft.com/azure/aks/keda-workload-identity)
- [Service Bus message locks](https://learn.microsoft.com/azure/service-bus-messaging/message-transfers-locks-settlement)
